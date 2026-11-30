import Foundation
import Darwin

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

    /// `controlPathSuffix` gives a short-lived client its own ControlMaster socket.
    /// `deinit` unlinks whatever socket it owns, so a client that is thrown away after
    /// one screen must not share the socket the host's long-lived clients multiplex over.
    init(profile: HostProfile, controlPathSuffix: String = "") {
        self.profile = profile
        let suffix = controlPathSuffix.isEmpty ? "" : "-\(controlPathSuffix)"
        self.controlPath = NSTemporaryDirectory() + "kingagent-\(profile.id.uuidString.prefix(8))\(suffix).sock"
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
    func connect(timeout: TimeInterval = 20) async throws {
        if isConnected { return }
        try await startMaster(timeout: timeout)
        isConnected = true
        shellKind = try await detectShellKind()
        osKind = await detectOSKind()
    }

    private func startMaster(timeout: TimeInterval) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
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
    private func execRaw(_ remoteCommand: String) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var args = baseSSHArgs()
        args += ["-o", "ConnectTimeout=10"]
        args.append(profile.sshTarget)
        args.append(remoteCommand)
        process.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw SSHError.commandFailed(exit: process.terminationStatus, stderr: stderr.isEmpty ? stdout : stderr)
        }
        return stdout
    }

    func disconnect() {
        if let p = masterProcess, p.isRunning {
            p.interrupt()
        }
        masterProcess = nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = baseSSHArgs(extra: ["-O", "exit"]) + [profile.sshTarget]
        try? process.run()
        process.waitUntilExit()
        isConnected = false
        try? FileManager.default.removeItem(atPath: controlPath)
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
        try await connect()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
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

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw SSHError.commandFailed(exit: process.terminationStatus, stderr: stderr.isEmpty ? stdout : stderr)
        }
        return stdout
    }

    /// Upload a local file via scp over the multiplexed ControlMaster socket.
    func uploadFile(localPath: String, remotePath: String) async throws {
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

        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        try process.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let err = String(data: errData, encoding: .utf8) ?? ""
            throw SSHError.commandFailed(exit: process.terminationStatus, stderr: err.isEmpty ? "scp 上传失败" : err)
        }
    }

    /// Launch a long-running remote process over the multiplexed connection.
    func makeExecProcess(
        _ remoteCommand: String,
        cwd: String? = nil,
        forceTTY: Bool = false
    ) throws -> Process {
        guard isConnected || FileManager.default.fileExists(atPath: controlPath) else {
            throw SSHError.notConnected(profile.displayTarget)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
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
