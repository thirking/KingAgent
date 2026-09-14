import Foundation
import Darwin
import Combine

/// Interactive SSH PTY session using system ssh -tt and a local pty pair.
@MainActor
final class TerminalSession: ObservableObject {
    @Published var output: String = ""
    @Published var isRunning = false
    @Published var lastError: String?

    private var masterFD: Int32 = -1
    private var childPID: pid_t = 0
    private var readerSource: DispatchSourceRead?
    private var reapSource: DispatchSourceProcess?
    private let profile: HostProfile
    private let controlPath: String
    private var cols: UInt16 = 120
    private var rows: UInt16 = 40

    init(profile: HostProfile, controlPath: String = "") {
        self.profile = profile
        self.controlPath = controlPath
    }

    func start(initialCommand: String? = nil) {
        stop()
        lastError = nil
        var master: Int32 = 0
        var slave: Int32 = 0
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            lastError = "openpty 失败"
            append("\r\n[openpty 失败]\r\n")
            return
        }
        masterFD = master
        applyWindowSize(fd: master)

        var args = [
            "-tt",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-p", "\(profile.port)",
        ]
        // Reuse ControlMaster when available so terminal doesn't re-auth.
        if !controlPath.isEmpty {
            args += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlPath)",
            ]
        }
        if !profile.identityFile.isEmpty {
            args += ["-i", NSString(string: profile.identityFile).expandingTildeInPath]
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
            append("\r\n[ssh spawn 失败: \(status)]\r\n")
            close(master)
            masterFD = -1
            return
        }
        childPID = pid

        let reap = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        reap.setEventHandler { [weak self] in
            reap.cancel()
            Task { @MainActor in
                self?.append("\r\n[连接已退出]\r\n")
                self?.handleChildExit()
            }
        }
        reap.resume()
        reapSource = reap

        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: .global())
        source.setEventHandler { [weak self] in
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            let n = read(master, &buf, buf.count)
            if n > 0 {
                let data = Data(buf[0..<n])
                let text = String(decoding: data, as: UTF8.self)
                Task { @MainActor in
                    self?.append(text)
                }
            } else if n < 0 {
                // EAGAIN shouldn't happen on dispatch source; treat as close
                source.cancel()
            } else {
                source.cancel()
            }
        }
        source.setCancelHandler {
            close(master)
        }
        source.resume()
        readerSource = source
        isRunning = true
        append("已连接 \(profile.displayTarget)\r\n")
    }

    func send(_ text: String) {
        guard masterFD >= 0, isRunning else { return }
        let data = Data(text.utf8)
        data.withUnsafeBytes { raw in
            _ = write(masterFD, raw.baseAddress, raw.count)
        }
    }

    func sendControl(_ char: Character) {
        // Ctrl+C = 0x03, Ctrl+D = 0x04, Ctrl+Z = 0x1A
        guard let ascii = char.asciiValue else { return }
        send(String(UnicodeScalar(ascii)))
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

    private func append(_ s: String) {
        output += s
        if output.count > 600_000 {
            output = String(output.suffix(300_000))
        }
    }
}
