import Foundation

/// 一次 grok 登录在界面上的阶段。
enum GrokLoginPhase: Equatable, Sendable {
    /// 已经拉起远端进程，还没拿到设备码。
    case starting
    /// 已拿到设备码，等人在浏览器里确认；url / code 可能暂时为空。
    case awaitingAuthorization(url: String?, code: String?)
    case signedIn(email: String?)
    case failed(String)
}

/// 一次 `grok login --device-auth` 的运行。
///
/// 授权链接和设备码只出现在 **stderr**（stdout 实测只有一个换行字节），而 `SSHClient.run`
/// 会把 stderr 丢掉，所以这里必须用 `makeExecProcess` 自己读。该命令在非 TTY 下可用，
/// 不需要 forceTTY。
///
/// 两种结局都要兜住：有可复用 refresh_token 时它可能自己就退回成功；没有时它会停在
/// 「Waiting for authorization...」直到有人在浏览器里确认。界面不能假设是其中哪一种。
actor GrokLoginSession {
    private let ssh: SSHClient
    private var process: Process?
    private var onEvent: (@Sendable (GrokLoginPhase) -> Void)?
    private var stdoutPending = ""
    private var stderrPending = ""
    private var email: String?
    private var reportedSignIn = false
    private var done = false
    /// 远端说过的最后几句。这是个黑盒交互流程，把 CLI 的原话藏起来会让排查无从下手——
    /// 用户那次「一直停在请求设备码」就因为这个原因看不出到底卡在哪。
    private var recentLines: [String] = []
    private var sawDeviceCode = false

    /// 设备码窗口通常 300 秒。超过就认定失败，免得界面永远挂着。
    private static let lifetime: Duration = .seconds(300)
    /// 设备码请求正常几秒就回来。久等不到基本是远端到不了 auth.x.ai，
    /// 这时候继续转圈只会让人以为界面卡死。
    private static let deviceCodeDeadline: Duration = .seconds(45)

    init(ssh: SSHClient) {
        self.ssh = ssh
    }

    func start(
        proxyURL: String? = nil,
        onEvent: @escaping @Sendable (GrokLoginPhase) -> Void
    ) async throws {
        self.onEvent = onEvent
        // 设备码请求发往 auth.x.ai；没有代理的网络里这一步到不了，45 秒后只会报
        // 「需要代理」。有代理就带上，让登录真正走通。
        let kind = await ssh.shellKind
        let command = ShellQuoting.proxyPrefix(proxyURL, kind: kind) + "grok login --device-auth"
        let proc = try await ssh.makeExecProcess(command, cwd: nil, forceTTY: false)
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        try proc.run()
        process = proc
        onEvent(.starting)

        attach(outPipe.fileHandleForReading, fromStdout: true)
        attach(errPipe.fileHandleForReading, fromStdout: false)

        proc.terminationHandler = { p in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            Task { await self.finish(status: p.terminationStatus) }
        }

        Task {
            try? await Task.sleep(for: Self.lifetime)
            await self.expireIfRunning()
        }

        Task {
            try? await Task.sleep(for: Self.deviceCodeDeadline)
            await self.failIfNoDeviceCode()
        }
    }

    func cancel() {
        done = true
        process?.terminate()
        process = nil
        onEvent = nil
    }

    /// 两个流各自留一份行缓冲。共用一个的话，stdout 那个孤零零的换行可能正好切进
    /// stderr 传了一半的 URL 里，界面就会拿到一个被截断的链接。
    private func attach(_ handle: FileHandle, fromStdout: Bool) {
        handle.readabilityHandler = { fh in
            let data = fh.availableData
            guard !data.isEmpty else {
                fh.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { await self.consume(text, fromStdout: fromStdout) }
        }
    }

    private func consume(_ text: String, fromStdout: Bool) {
        guard !done else { return }
        var buffer = (fromStdout ? stdoutPending : stderrPending) + ANSI.strip(text)
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[buffer.startIndex..<nl])
            buffer = String(buffer[buffer.index(after: nl)...])
            handle(line.trimmingCharacters(in: .whitespaces))
        }
        if fromStdout {
            stdoutPending = buffer
        } else {
            stderrPending = buffer
        }
    }

    private func handle(_ line: String) {
        if let who = Self.signedInAs(line) {
            email = who
            reportedSignIn = true
            onEvent?(.signedIn(email: who.isEmpty ? nil : who))
            return
        }
        if !line.isEmpty {
            recentLines.append(line)
            if recentLines.count > 6 { recentLines.removeFirst() }
        }
        // 链接自带 user_code，以它为准；单独成行的码只是冗余，不单独成事件。
        guard let url = Self.deviceURL(line) else { return }
        sawDeviceCode = true
        onEvent?(.awaitingAuthorization(url: url, code: Self.userCode(in: url)))
    }

    private func finish(status: Int32) {
        guard !done else { return }
        done = true
        process = nil
        defer { onEvent = nil }
        if reportedSignIn { return }
        if status == 0 {
            onEvent?(.signedIn(email: email))
        } else {
            // 退出码单独报没有诊断价值：真正的根因在远端自己的那句话里。
            onEvent?(.failed("grok login 退出码 \(status)。\(remoteTail())"))
        }
    }

    /// 把远端最近说过的话拼一句，供失败消息用。
    private func remoteTail() -> String {
        recentLines.isEmpty
            ? "远端没有任何输出；若远端未登录，可在远端终端直接执行 grok login 看具体报错。"
            : "远端输出：" + recentLines.joined(separator: " / ")
    }

    private func expireIfRunning() async {
        guard !done, let proc = process, proc.isRunning else { return }
        done = true
        proc.terminate()
        process = nil
        onEvent?(.failed("等待授权超时（5 分钟），已结束这次登录。\(remoteTail())"))
        onEvent = nil
    }

    /// 等了 45 秒还没见到设备码：把远端原话报出来，别让界面无限转圈。
    private func failIfNoDeviceCode() async {
        guard !done, !reportedSignIn, !sawDeviceCode else { return }
        done = true
        process?.terminate()
        process = nil
        onEvent?(.failed(
            "远端没有返回设备码（已等 45 秒）。\(remoteTail())"
                + "常见原因是这台主机到不了 auth.x.ai，需要代理。"
        ))
        onEvent = nil
    }

    private static func signedInAs(_ line: String) -> String? {
        guard let range = line.range(of: "Signed in as") else { return nil }
        return line[range.upperBound...].trimmingCharacters(in: .whitespaces)
    }

    private static func deviceURL(_ line: String) -> String? {
        line.split(separator: " ")
            .first { $0.hasPrefix("https://") && $0.contains("user_code=") }
            .map(String.init)
    }

    private static func userCode(in url: String) -> String? {
        guard let range = url.range(of: "user_code=") else { return nil }
        let code = url[range.upperBound...].prefix { $0 != "&" }
        return code.isEmpty ? nil : String(code)
    }
}
