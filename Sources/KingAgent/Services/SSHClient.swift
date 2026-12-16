import Foundation
import Darwin

/// `Pipe` is not `Sendable`. Draining off the SSH actor keeps a full stdout buffer from
/// stalling the remote command, and leaves the actor free to probe the ControlMaster.
private final class PipeDrain: @unchecked Sendable {
    private let pipe: Pipe
    private let lock = NSLock()
    private var data = Data()

    init(_ pipe: Pipe) { self.pipe = pipe }

    func readToEnd() {
        let chunk = pipe.fileHandleForReading.readDataToEndOfFile()
        lock.lock()
        data = chunk
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

enum SSHError: Error, LocalizedError {
    case notConnected(String)
    case commandFailed(exit: Int32, stderr: String)
    case processFailed(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConnected(let target):
            return "SSH 未连接到 \(target)"
        case .commandFailed(let exit, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "远程命令失败 (exit \(exit))" : trimmed
        case .processFailed(let message):
            return message
        case .timeout:
            return "SSH 命令超时"
        }
    }
}

/// Wraps system `ssh` with ControlMaster multiplexing so later commands reuse one TCP/auth session.
actor SSHClient {
    let profile: HostProfile
    let controlPath: String
    private var masterProcess: Process?
    private(set) var isConnected = false
    private(set) var shellKind: RemoteShellKind = .unix
    /// Remote platform, probed alongside the shell on connect. Nil when the probe failed.
    private(set) var osKind: RemoteOSKind?
    /// 本次连接只清理一次上次退出留下的运行目录，避免误伤本进程刚启动的 Agent。
    private var didReapStaleRuns = false
    /// Wall clock, not a monotonic clock: laptop sleep does not move a monotonic clock,
    /// so a session that looked fresh before the lid closed would skip the wake probe.
    private var lastAliveAt: Date?
    /// The ControlMaster is known dead. The next `connect` must retire it; `ControlMaster=auto`
    /// would otherwise attach to the wedged socket and report success.
    private var needsNewMaster = false
    private var reestablishTask: Task<Void, Error>?
    private(set) var disconnectReason: String?
    /// Test seam. Production stays `/usr/bin/ssh`.
    var sshExecutable = "/usr/bin/ssh"
    /// Project browsing uses another socket on the same host id. Only the long-lived
    /// client may change the sidebar; the short-lived one dies with its sheet.
    private let reportsLinkState: Bool

    /// `controlPathSuffix` gives a short-lived client its own ControlMaster socket.
    /// `deinit` unlinks whatever socket it owns, so a client that is thrown away after
    /// one screen must not share the socket the host's long-lived clients multiplex over.
    init(profile: HostProfile, controlPathSuffix: String = "") {
        self.profile = profile
        let suffix = controlPathSuffix.isEmpty ? "" : "-\(controlPathSuffix)"
        self.controlPath = NSTemporaryDirectory() + "kingagent-\(profile.id.uuidString.prefix(8))\(suffix).sock"
        self.reportsLinkState = controlPathSuffix.isEmpty
    }

    func setSSHExecutable(_ path: String) {
        sshExecutable = path
    }

    deinit {
        if let p = masterProcess, p.isRunning {
            p.interrupt()
        }
        try? FileManager.default.removeItem(atPath: controlPath)
    }

    private func baseSSHArgs(extra: [String] = []) -> [String] {
        var args: [String] = [
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(controlPath)",
            "-o", "ControlPersist=300",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
        ]
        // An alias carries its own port and keys, so passing them here would
        // override whatever ~/.ssh/config resolved.
        if !profile.usesSSHConfigAlias {
            args += ["-p", "\(profile.port)"]
            if !profile.identityFile.isEmpty {
                args += ["-i", NSString(string: profile.identityFile).expandingTildeInPath]
            }
        }
        args += extra
        return args
    }

    /// Establish multiplexed master connection, then detect remote shell and platform.
    ///
    /// Returns immediately when `isConnected` is still set. That flag is cleared by
    /// `confirmAlive()` and by a transport failure, not by sleep — call `confirmAlive()`
    /// before trusting it. Probing inside every `connect` would put a multi-second timeout
    /// on git status and file listings, and on the actor the agent session also uses.
    func connect(timeout: TimeInterval = 20) async throws {
        if isConnected { return }
        if needsNewMaster {
            await retireStaleMaster()
            needsNewMaster = false
        }
        try await startMaster(timeout: timeout)
        isConnected = true
        disconnectReason = nil
        shellKind = try await detectShellKind()
        osKind = await detectOSKind()
        lastAliveAt = Date()
    }

    /// True when a successful probe happened recently. `Date` moves during sleep, so this
    /// is false after the lid opens even if the clock used for animation did not advance.
    func wasRecentlyAlive(within seconds: TimeInterval = 3) -> Bool {
        guard isConnected, let lastAliveAt else { return false }
        return Date().timeIntervalSince(lastAliveAt) < seconds
    }

    /// `ssh -O check` plus a trivial command. Does not send `-O exit` and does not signal
    /// other multiplexed sessions — a live agent keeps its channel.
    /// A failed probe only clears the cached flag; `reestablish()` is what replaces the master.
    func confirmAlive(timeout: TimeInterval = 8) async -> Bool {
        guard isConnected || FileManager.default.fileExists(atPath: controlPath) else {
            isConnected = false
            needsNewMaster = true
            if disconnectReason == nil { disconnectReason = "连接已断开" }
            return false
        }
        let check = await launchSSH(extra: ["-O", "check"], remoteCommand: nil, timeout: min(3, timeout))
        if check.timedOut || check.exit != 0 {
            let reason = check.stderr.isEmpty ? "ControlMaster 已断开" : check.stderr
            noteDead(reason, notify: false)
            return false
        }
        let ping = await launchSSH(extra: [], remoteCommand: livenessCommand(), timeout: timeout)
        if ping.timedOut {
            noteDead("主机无响应", notify: false)
            return false
        }
        let message = ping.stderr.isEmpty ? ping.stdout : ping.stderr
        if ping.exit == 0 {
            markAlive()
            return true
        }
        // Exit 255 is ssh itself. Any other non-zero exit means the host ran the command,
        // so the session is up — tearing it down would kill a live agent over a shell typo.
        if ping.exit == 255 || SSHTransportFailure.matches(exit: ping.exit, stderr: message) {
            noteDead(message.isEmpty ? "连接已断开" : message, notify: false)
            return false
        }
        markAlive()
        return true
    }

    /// Drop a dead ControlMaster and open a new one. No-op when `connect` finds the flag
    /// already cleared and the new master comes up. Concurrent callers share one attempt.
    func reestablish(timeout: TimeInterval = 20) async throws {
        if let reestablishTask {
            try await reestablishTask.value
            return
        }
        let task = Task { try await self.performReestablish(timeout: timeout) }
        reestablishTask = task
        defer { reestablishTask = nil }
        try await task.value
    }

    private func performReestablish(timeout: TimeInterval) async throws {
        isConnected = false
        needsNewMaster = true
        lastAliveAt = nil
        try await connect(timeout: timeout)
    }

    private func waitForReestablish() async throws {
        if let reestablishTask {
            try await reestablishTask.value
        }
    }

    private func markAlive() {
        isConnected = true
        needsNewMaster = false
        disconnectReason = nil
        lastAliveAt = Date()
    }

    private func livenessCommand() -> String {
        shellKind == .powershell ? "Write-Output 'KA_OK'" : "printf 'KA_OK'"
    }

    private func noteDead(_ reason: String, notify: Bool) {
        let brief = SSHTransportFailure.summary(reason)
        isConnected = false
        needsNewMaster = true
        lastAliveAt = nil
        disconnectReason = brief
        guard notify, reportsLinkState else { return }
        NotificationCenter.default.post(
            name: SSHLinkNotification.name,
            object: nil,
            userInfo: [
                SSHLinkNotification.hostID: profile.id.uuidString,
                SSHLinkNotification.reason: brief,
            ]
        )
    }

    /// Ask the local master to exit, then delete a socket it left behind so the next
    /// `ssh -N -f` cannot attach to it. Only call this after a probe said the link is dead.
    private func retireStaleMaster() async {
        if FileManager.default.fileExists(atPath: controlPath) {
            _ = await launchSSH(extra: ["-O", "exit"], remoteCommand: nil, timeout: 3)
        }
        if FileManager.default.fileExists(atPath: controlPath) {
            try? FileManager.default.removeItem(atPath: controlPath)
        }
    }

    private struct SSHLaunchResult {
        var exit: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool
    }

    /// Yields while the process runs so a liveness probe is not stuck behind `waitUntilExit`.
    private func launchSSH(extra: [String], remoteCommand: String?, timeout: TimeInterval) async -> SSHLaunchResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshExecutable)
        var args = baseSSHArgs(extra: extra)
        if remoteCommand != nil {
            args += ["-o", "ConnectTimeout=10"]
        }
        args.append(profile.sshTarget)
        if let remoteCommand {
            args.append(remoteCommand)
        }
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return SSHLaunchResult(
                exit: -1,
                stdout: "",
                stderr: "无法启动 ssh: \(error.localizedDescription)",
                timedOut: false
            )
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if process.isRunning {
            process.terminate()
            let killAfter = Date().addingTimeInterval(1)
            while process.isRunning, Date() < killAfter {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            while process.isRunning {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            let stdout = Self.readPipe(outPipe)
            let stderr = Self.readPipe(errPipe)
            return SSHLaunchResult(exit: -1, stdout: stdout, stderr: stderr, timedOut: true)
        }
        let stdout = Self.readPipe(outPipe)
        let stderr = Self.readPipe(errPipe)
        return SSHLaunchResult(exit: process.terminationStatus, stdout: stdout, stderr: stderr, timedOut: false)
    }

    private static func readPipe(_ pipe: Pipe) -> String {
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func startMaster(timeout: TimeInterval) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshExecutable)
        var args = baseSSHArgs(extra: ["-N", "-f", "-o", "ConnectTimeout=10"])
        args.append(profile.sshTarget)
        process.arguments = args

        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw SSHError.processFailed("无法启动 ssh: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if process.isRunning == false { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        var attempts = 0
        while !FileManager.default.fileExists(atPath: controlPath) && attempts < 40 {
            try await Task.sleep(nanoseconds: 50_000_000)
            attempts += 1
        }
        if !FileManager.default.fileExists(atPath: controlPath) {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let err = String(data: errData, encoding: .utf8) ?? ""
            throw SSHError.commandFailed(exit: process.terminationStatus, stderr: err.isEmpty ? "ControlMaster 未建立" : err)
        }
    }

    /// Windows OpenSSH often defaults to PowerShell; probe once and adapt wrappers.
    private func detectShellKind() async throws -> RemoteShellKind {
        if let out = try? await execRaw("$PSVersionTable.PSVersion.ToString()") {
            let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
            // e.g. "5.1.22621..." or "7.4..."
            if t.range(of: #"^\d+\.\d+"#, options: .regularExpression) != nil {
                return .powershell
            }
        }
        if let out = try? await execRaw("echo UNIX_OK"), out.contains("UNIX_OK") {
            return .unix
        }
        // Last resort: PowerShell-style env var
        if let out = try? await execRaw("Write-Output $env:OS"), out.uppercased().contains("WINDOWS") {
            return .powershell
        }
        return .unix
    }

    /// Windows hosts normally have no `uname`, so a failed probe is expected there;
    /// Git Bash's `uname` answers MINGW/MSYS rather than failing, which also means Windows.
    private func detectOSKind() async -> RemoteOSKind? {
        if let out = try? await execRaw("uname -s") {
            let t = out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t.hasPrefix("darwin") { return .macOS }
            if t.hasPrefix("linux") { return .linux }
            if t.contains("mingw") || t.contains("msys") || t.contains("cygwin") {
                return .windows
            }
        }
        if shellKind == .powershell { return .windows }
        if let out = try? await execRaw("Write-Output $env:OS"), out.uppercased().contains("WINDOWS") {
            return .windows
        }
        return nil
    }

    /// Run a command through the remote default shell with no extra wrapper (probe helper).
    /// Times out so a dead master cannot pin shell detection for a full ServerAlive cycle.
    private func execRaw(_ remoteCommand: String, timeout: TimeInterval = 15) async throws -> String {
        let result = await launchSSH(
            extra: ["-o", "ConnectTimeout=10"],
            remoteCommand: remoteCommand,
            timeout: timeout
        )
        if result.timedOut { throw SSHError.timeout }
        if result.exit != 0 {
            let message = result.stderr.isEmpty ? result.stdout : result.stderr
            throw SSHError.commandFailed(exit: result.exit, stderr: message)
        }
        return result.stdout
    }

    func disconnect() {
        if let process = masterProcess, process.isRunning {
            process.terminate()
            if !waitUntilStopped(process, timeout: 1) {
                killIfRunning(process)
            }
        }
        masterProcess = nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshExecutable)
        // `-O exit` 走本地 ControlMaster socket。主机不可达时 ssh 仍可能去新建连接，必须自己计时杀掉。
        process.arguments = baseSSHArgs(extra: ["-O", "exit", "-o", "ConnectTimeout=2"]) + [profile.sshTarget]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil, !waitUntilStopped(process, timeout: 3) {
            killIfRunning(process)
        }
        isConnected = false
        needsNewMaster = false
        lastAliveAt = nil
        disconnectReason = nil
        try? FileManager.default.removeItem(atPath: controlPath)
    }

    /// 连接建立后、恢复会话前调用。失败也只尝试一次，把原因交回界面，不再占住退出或启动。
    func reapStaleRuns() async -> StaleRunCleanup.Notice? {
        if didReapStaleRuns { return nil }
        didReapStaleRuns = true
        do {
            let output = try await run(RemoteAgentProcess.reapCommand(kind: shellKind), timeout: 8)
            return StaleRunCleanup.notice(from: output)
        } catch {
            return StaleRunCleanup.failureNotice(error.localizedDescription)
        }
    }

    func wrap(_ remoteCommand: String, cwd: String? = nil) -> String {
        var shellCmd = remoteCommand
        if let cd = ShellQuoting.cdPrefix(for: cwd ?? "", kind: shellKind) {
            shellCmd = cd + remoteCommand
        }
        // 主机级环境变量排在最前：ssh 会话不继承本机环境（实测本机 HTTPS_PROXY
        // 到不了 ssh 会话），需要代理之类的变量只能在这里显式注入。
        let env = ShellQuoting.environmentPrefix(profile.environment, kind: shellKind)
        return ShellQuoting.wrapLoginShell(env + shellCmd, kind: shellKind)
    }

    @discardableResult
    func run(
        _ remoteCommand: String,
        cwd: String? = nil,
        timeout: TimeInterval? = 60,
        input: Data? = nil
    ) async throws -> String {
        try await waitForReestablish()
        try await connect()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshExecutable)
        var args = baseSSHArgs()
        args += ["-o", "ConnectTimeout=10"]
        args.append(profile.sshTarget)
        args.append(wrap(remoteCommand, cwd: cwd))
        process.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = input.map { _ in Pipe() }
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe ?? FileHandle.nullDevice

        try process.run()
        if let input, let writer = inPipe?.fileHandleForWriting {
            // SSH may exit before reading the payload. Report that via its exit status.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global().async {
                defer { try? writer.close() }
                try? writer.write(contentsOf: input)
            }
        }

        let (stdout, stderr, exit) = try await waitForExit(process, outPipe: outPipe, errPipe: errPipe, timeout: timeout)
        if exit != 0 {
            let message = stderr.isEmpty ? stdout : stderr
            // A remote program's non-zero exit is not a dead link. Only ssh's own
            // transport errors clear the cached session; the agent channel stays up.
            if SSHTransportFailure.matches(exit: exit, stderr: message) {
                noteDead(message, notify: true)
            }
            throw SSHError.commandFailed(exit: exit, stderr: message)
        }
        return stdout
    }

    /// Polls instead of `waitUntilExit` so a liveness probe can run on this actor while a
    /// command is still in flight. Stdout is drained on another thread: reading it here
    /// would pin the actor, and not reading it would stall the remote once the pipe fills.
    /// The timeout was already part of the call; honoring it stops a dead TCP session from
    /// pinning every later probe for a full keepalive cycle.
    private func waitForExit(
        _ process: Process,
        outPipe: Pipe,
        errPipe: Pipe,
        timeout: TimeInterval?
    ) async throws -> (stdout: String, stderr: String, exit: Int32) {
        let stdoutBox = PipeDrain(outPipe)
        let stderrBox = PipeDrain(errPipe)
        let outTask = Task.detached { stdoutBox.readToEnd() }
        let errTask = Task.detached { stderrBox.readToEnd() }

        let deadline = timeout.map { Date().addingTimeInterval($0) }
        var timedOut = false
        do {
            while process.isRunning {
                if let deadline, Date() >= deadline {
                    timedOut = true
                    process.terminate()
                    let killAfter = Date().addingTimeInterval(1)
                    while process.isRunning, Date() < killAfter {
                        try await Task.sleep(nanoseconds: 50_000_000)
                    }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    while process.isRunning {
                        try await Task.sleep(nanoseconds: 20_000_000)
                    }
                    break
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        } catch is CancellationError {
            killIfRunning(process)
            throw CancellationError()
        }
        _ = await outTask.value
        _ = await errTask.value
        if timedOut { throw SSHError.timeout }
        return (stdoutBox.text, stderrBox.text, process.terminationStatus)
    }

    /// `disconnect` 不能 `waitUntilExit`：主机不可达时 `-O exit` 可能去新建连接，退出会被挂住。
    private func waitUntilStopped(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return !process.isRunning
    }

    private func killIfRunning(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        if waitUntilStopped(process, timeout: 0.4) { return }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    /// Upload a local file via scp over the multiplexed ControlMaster socket.
    func uploadFile(localPath: String, remotePath: String) async throws {
        try await waitForReestablish()
        try await connect()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/scp")
        var args = [
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(controlPath)",
            "-o", "ControlPersist=300",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=15",
        ]
        if !profile.usesSSHConfigAlias {
            args += ["-P", "\(profile.port)"]
            if !profile.identityFile.isEmpty {
                args += ["-i", NSString(string: profile.identityFile).expandingTildeInPath]
            }
        }
        args += [localPath, "\(profile.sshTarget):\(remotePath)"]
        process.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = outPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()
        let (_, stderr, exit) = try await waitForExit(process, outPipe: outPipe, errPipe: errPipe, timeout: 300)
        if exit != 0 {
            let err = stderr.isEmpty ? "scp 上传失败" : stderr
            if SSHTransportFailure.matches(exit: exit, stderr: err) {
                noteDead(err, notify: true)
            }
            throw SSHError.commandFailed(exit: exit, stderr: err)
        }
    }

    /// Launch a long-running remote process over the multiplexed connection.
    func makeExecProcess(
        _ remoteCommand: String,
        cwd: String? = nil,
        forceTTY: Bool = false
    ) async throws -> Process {
        try await waitForReestablish()
        guard isConnected || FileManager.default.fileExists(atPath: controlPath) else {
            throw SSHError.notConnected(profile.displayTarget)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshExecutable)
        var args = baseSSHArgs()
        if forceTTY {
            args += ["-tt"]
        }
        args.append(profile.sshTarget)
        args.append(wrap(remoteCommand, cwd: cwd))
        process.arguments = args
        return process
    }
}
