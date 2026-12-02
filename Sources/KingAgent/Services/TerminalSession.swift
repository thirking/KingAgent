import Foundation
import Darwin
import Combine

/// Interactive SSH PTY session using system ssh -tt and a local pty pair.
@MainActor
final class TerminalSession: Identifiable, ObservableObject {
    let id = UUID()
    @Published var isRunning = false
    @Published var lastError: String?
    /// Whether the PTY has ever produced output (a started session is not restarted).
    private(set) var hasOutput = false
    /// `startTerminal` 在等 shell 种类时还没真正 spawn。这段时间再进来一次不能开第二个 ssh。
    private(set) var isLaunching = false

    private var masterFD: Int32 = -1
    private var childPID: pid_t = 0
    private var readerSource: DispatchSourceRead?
    private var reapSource: DispatchSourceProcess?
    private let profile: HostProfile
    private let controlPath: String
    private var cols: UInt16 = 120
    private var rows: UInt16 = 40

    /// Terminal emulator sink, set when the emulator view is installed.
    private var sink: (@MainActor (Data) -> Void)?
    /// Recent raw bytes, replayed into a freshly created emulator view so a
    /// session that already ran is not blank when its tab is first shown.
    private var backlog: [Data] = []
    private var backlogBytes = 0
    private let backlogLimit = 512 * 1024

    init(profile: HostProfile, controlPath: String = "") {
        self.profile = profile
        self.controlPath = controlPath
    }

    /// Install the emulator sink; `replay` hands the retained history to a new view.
    func attachSink(_ newSink: @escaping @MainActor (Data) -> Void, replay: Bool) {
        sink = newSink
        if replay, backlogBytes > 0 {
            sink?(Data(backlog.joined()))
        }
    }

    private func deliver(_ data: Data) {
        guard !data.isEmpty else { return }
        hasOutput = true
        backlog.append(data)
        backlogBytes += data.count
        while backlogBytes > backlogLimit, let oldest = backlog.first {
            backlog.removeFirst()
            backlogBytes -= oldest.count
        }
        sink?(data)
    }

    func beginLaunch() {
        isLaunching = true
    }

    func start(initialCommand: String? = nil) {
        stop()
        isLaunching = false
        lastError = nil
        var master: Int32 = 0
        var slave: Int32 = 0
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            lastError = "openpty 失败"
            deliver(Data("\r\n[openpty 失败]\r\n".utf8))
            return
        }
        masterFD = master
        let fd = master
        applyWindowSize(fd: master)

        var args = [
            "-tt",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
        ]
        // A config alias resolves its own port and keys; overriding them here
        // would defeat ~/.ssh/config.
        if !profile.usesSSHConfigAlias {
            args += ["-p", "\(profile.port)"]
            if !profile.identityFile.isEmpty {
                args += ["-i", NSString(string: profile.identityFile).expandingTildeInPath]
            }
        }
        // Reuse ControlMaster when available so terminal doesn't re-auth.
        if !controlPath.isEmpty {
            args += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlPath)",
            ]
        }
        args.append(profile.sshTarget)
        if let initialCommand, !initialCommand.isEmpty {
            args.append(initialCommand)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_adddup2(&actions, slave, 0)
        posix_spawn_file_actions_adddup2(&actions, slave, 1)
        posix_spawn_file_actions_adddup2(&actions, slave, 2)
        posix_spawn_file_actions_addclose(&actions, master)

        let argvStrings = ["/usr/bin/ssh"] + args
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argv.append(nil)
        defer {
            for p in argv {
                if let p { free(p) }
            }
        }

        // Inherit env but force a sensible TERM for remote apps.
        setenv("TERM", "xterm-256color", 1)
        setenv("COLORTERM", "truecolor", 1)

        var pid: pid_t = 0
        let status = posix_spawn(&pid, "/usr/bin/ssh", &actions, nil, &argv, environ)
        posix_spawn_file_actions_destroy(&actions)
        close(slave)

        guard status == 0 else {
            lastError = "ssh spawn 失败 (\(status))"
            deliver(Data("\r\n[ssh spawn 失败: \(status)]\r\n".utf8))
            close(master)
            masterFD = -1
            return
        }
        childPID = pid

        let reap = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        // Handlers run on .global(); without @Sendable they inherit @MainActor
        // isolation from this class and the Swift 6 runtime traps on the
        // executor mismatch the first time output arrives.
        reap.setEventHandler { @Sendable [weak self] in
            reap.cancel()
            Task { @MainActor in
                self?.deliver(Data("\r\n[连接已退出]\r\n".utf8))
                self?.handleChildExit()
            }
        }
        reap.resume()
        reapSource = reap

        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: .global())
        source.setEventHandler { @Sendable [weak self] in
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                // Raw bytes: the emulator decodes UTF-8 itself, so a multi-byte
                // character split across reads is no longer mangled.
                let data = Data(buf[0..<n])
                Task { @MainActor in
                    self?.deliver(data)
                }
            } else {
                // n == 0 is EOF; n < 0 treated as close too
                source.cancel()
            }
        }
        source.setCancelHandler { @Sendable in
            close(fd)
        }
        source.resume()
        readerSource = source
        isRunning = true
    }

    func send(_ text: String) {
        send(bytes: ArraySlice(Array(text.utf8)))
    }

    /// Raw keystrokes from the emulator view.
    func send(bytes: ArraySlice<UInt8>) {
        guard masterFD >= 0, isRunning, !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { buf in
            _ = write(masterFD, buf.baseAddress, buf.count)
        }
    }

    func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        self.cols = UInt16(min(cols, 500))
        self.rows = UInt16(min(rows, 300))
        if masterFD >= 0 {
            applyWindowSize(fd: masterFD)
        }
    }

    func stop() {
        isLaunching = false
        if childPID > 0 {
            kill(childPID, SIGHUP)
            // give it a moment; escalate
            kill(childPID, SIGTERM)
            childPID = 0
        }
        readerSource?.cancel()
        readerSource = nil
        reapSource?.cancel()
        reapSource = nil
        if masterFD >= 0 {
            // closed in cancel handler once sources cancel
        }
        masterFD = -1
        isRunning = false
    }

    private func handleChildExit() {
        readerSource?.cancel()
        readerSource = nil
        reapSource?.cancel()
        reapSource = nil
        masterFD = -1
        childPID = 0
        isRunning = false
    }

    private func applyWindowSize(fd: Int32) {
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }
}
