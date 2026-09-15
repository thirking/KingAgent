import Foundation

/// Streams remote CLI agent output as structured events.
/// Primary multi-turn path: Claude Code `--input-format stream-json --output-format stream-json`.
actor AgentBridge {
    private let ssh: SSHClient
    private let profile: HostProfile
    private let agentKind: AgentKind
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var onEvent: (@Sendable (RemoteAgentEvent) -> Void)?
    private var sessionId: String?
    private var isRunning = false
    private var isPersistent = false

    private let ioQueue = DispatchQueue(label: "kingagent.agent.io")
    private let stdoutSplitter = LineSplitter()
    private let stderrSplitter = LineSplitter()

    init(ssh: SSHClient, profile: HostProfile, agentKind: AgentKind) {
        self.ssh = ssh
        self.profile = profile
        self.agentKind = agentKind
    }

    var activeSessionId: String? { sessionId }
    var persistentStarted: Bool { isPersistent }
    var processAlive: Bool { isRunning && (process?.isRunning ?? false) }

    func start(
        workdir: String? = nil,
        resumeSessionID: String? = nil,
        onEvent: @escaping @Sendable (RemoteAgentEvent) -> Void
    ) async throws {
        if isRunning { return }
        self.onEvent = onEvent
        if let resumeSessionID, !resumeSessionID.isEmpty {
            sessionId = resumeSessionID
        }

        let remoteCommand = await buildLaunchCommand(resumeSessionID: resumeSessionID)
        let cwd = resolveWorkdir(workdir)
        let proc = try await ssh.makeExecProcess(remoteCommand, cwd: cwd, forceTTY: false)
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr

        try proc.run()
        process = proc
        stdinHandle = stdin.fileHandleForWriting
        isRunning = true
        isPersistent = true
        stdoutSplitter.reset()
        stderrSplitter.reset()

        attachIO(proc: proc, stdout: stdout.fileHandleForReading, stderr: stderr.fileHandleForReading)

        try await Task.sleep(nanoseconds: 800_000_000)
        if !isRunning {
            throw SSHError.processFailed("远程 Agent 进程已退出，请查看系统消息")
        }
    }

    private func resolveWorkdir(_ workdir: String?) -> String? {
        if let workdir, !workdir.isEmpty, workdir != "~" {
            return workdir
        }
        if !profile.remotePath.isEmpty {
            return profile.remotePath
        }
        return nil
    }

    func send(_ text: String, images: [AttachedImage] = []) async throws {
        guard isRunning, processAlive, let stdinHandle else {
            throw SSHError.notConnected("agent 流式会话未运行")
        }
        if agentKind == .claude {
            var content: [[String: Any]] = []
            for img in images {
                content.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": img.mediaType,
                        "data": img.data.base64EncodedString(),
                    ],
                ])
            }
            if !text.isEmpty {
                content.append(["type": "text", "text": text])
            }
            if content.isEmpty {
                throw SSHError.processFailed("空消息")
            }
            let payload: [String: Any] = [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": content,
                ],
            ]
            guard var line = jsonString(payload) else {
                throw SSHError.processFailed("无法编码用户消息")
            }
            line += "\n"
            try stdinHandle.write(contentsOf: Data(line.utf8))
        } else {
            try stdinHandle.write(contentsOf: Data((text + "\n").utf8))
        }
    }

    /// Run a single-shot agent prompt (grok/codex/shell / claude one-shot).
    func runOnce(
        prompt: String,
        workdir: String? = nil,
        onEvent: @escaping @Sendable (RemoteAgentEvent) -> Void
    ) async throws {
        self.onEvent = onEvent
        let cmd = await buildOneShotCommand(prompt: prompt)
        let proc = try await ssh.makeExecProcess(cmd, cwd: resolveWorkdir(workdir), forceTTY: false)
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
        process = proc
        isRunning = true
        isPersistent = false
        stdoutSplitter.reset()
        stderrSplitter.reset()

        attachIO(proc: proc, stdout: stdout.fileHandleForReading, stderr: stderr.fileHandleForReading)

        // Wait for termination via continuation instead of blocking waitUntilExit.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                // terminationHandler already set in attachIO; poll isRunning
                while proc.isRunning {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                cont.resume()
            }
        }
        await handleExit(proc.terminationStatus)
    }

    func stop() {
        if let stdinHandle {
            try? stdinHandle.close()
        }
        stdinHandle = nil
        if let process, process.isRunning {
            process.interrupt()
        }
        process = nil
        isRunning = false
        isPersistent = false
    }

    // MARK: - Non-blocking process I/O

    private func attachIO(proc: Process, stdout: FileHandle, stderr: FileHandle) {
        let bridge = self

        stdout.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            for line in bridge.stdoutSplitter.append(data) {
                Task { await bridge.handleStdoutLine(line) }
            }
        }
        stderr.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            for line in bridge.stderrSplitter.append(data) {
                Task { await bridge.handleStderrLine(line) }
            }
        }

        proc.terminationHandler = { p in
            stdout.readabilityHandler = nil
            stderr.readabilityHandler = nil
            Task {
                await bridge.handleExit(p.terminationStatus)
            }
        }
    }

    // MARK: - Command builders

    private func buildLaunchCommand(resumeSessionID: String? = nil) async -> String {
        let kind = await ssh.shellKind
        switch agentKind {
        case .claude:
            var base = "claude -p --input-format stream-json --output-format stream-json --verbose --dangerously-skip-permissions --replay-user-messages"
            // Session ids are UUIDs — safe to interpolate without extra quoting.
            if let resumeSessionID, !resumeSessionID.isEmpty {
                base += " --resume \(resumeSessionID)"
            }
            // `exec` is a POSIX shell builtin — PowerShell will reject it.
            return kind == .powershell ? base : "exec " + base
        case .grok, .codex:
            return kind == .powershell ? "powershell -NoLogo" : "bash --noprofile --norc"
        case .shell:
            return kind == .powershell ? "powershell -NoLogo" : "bash --noprofile --norc -l"
        }
    }

    private func buildOneShotCommand(prompt: String) async -> String {
        let kind = await ssh.shellKind
        let q = kind == .powershell ? ShellQuoting.psQuote(prompt) : ShellQuoting.quote(prompt)
        switch agentKind {
        case .claude:
            return "claude -p \(q) --output-format stream-json --verbose --dangerously-skip-permissions"
        case .grok:
            return "grok --single \(q) --output-format streaming-json"
        case .codex:
            return "codex exec --skip-git-repo-check \(q)"
        case .shell:
            return prompt
        }
    }

    // MARK: - Output handling

    private func handleStdoutLine(_ line: String) async {
        let events = Self.parseAgentEvents(line, kind: agentKind)
        if events.isEmpty {
            // grok streaming-json uses typed events; unparsed JSON is protocol noise, not UI text.
            if agentKind == .grok {
                if !line.hasPrefix("{") && !line.hasPrefix("[") {
                    onEvent?(.assistantText(line))
                }
                return
            }
            if line.hasPrefix("{") || line.hasPrefix("[") {
                onEvent?(.system(String(line.prefix(240))))
            } else {
                onEvent?(.assistantText(line))
            }
            return
        }
        if let sid = Self.firstJSONString(line, key: "session_id") {
            sessionId = sid
        }
        for event in events {
            onEvent?(event)
        }
    }

    private func handleStderrLine(_ line: String) async {
        let cleaned = ANSI.strip(line)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Drop empty / pure decoration / common PS prompt chrome.
        guard !cleaned.isEmpty,
              cleaned != "Line |",
              !cleaned.hasPrefix("~~~~"),
              !cleaned.contains("ssh-cmd-") else { return }
        onEvent?(.error(cleaned))
    }

    private func handleExit(_ status: Int32) async {
        isRunning = false
        isPersistent = false
        onEvent?(.done)
    }

    static func parseAgentEvents(_ line: String, kind: AgentKind) -> [RemoteAgentEvent] {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        switch kind {
        case .claude:
            return parseClaudeEvents(obj, raw: line)
        case .grok:
            if let e = parseGrok(obj, raw: line) { return [e] }
            return []
        case .codex, .shell:
            if let e = parseGeneric(obj, raw: line) { return [e] }
            return []
        }
    }

    static func parseAgentLine(_ line: String, kind: AgentKind) -> RemoteAgentEvent? {
        parseAgentEvents(line, kind: kind).first
    }

    private static func parseClaudeEvents(_ obj: [String: Any], raw: String) -> [RemoteAgentEvent] {
        let type = obj["type"] as? String ?? ""
        switch type {
        case "system":
            let subtype = obj["subtype"] as? String ?? ""
            switch subtype {
            case "init":
                let sid = obj["session_id"] as? String
                var events: [RemoteAgentEvent] = []
                if let cmds = obj["slash_commands"] as? [String], !cmds.isEmpty {
                    events.append(.slashCommands(cmds))
                }
                events.append(.system("会话已就绪" + (sid.map { " · \($0.prefix(8))" } ?? "")))
                return events
            case "status":
                // `/compact` reports progress/failure here; without this the UI looks silent.
                if obj["status"] as? String == "compacting" {
                    return [.system("正在压缩上下文…")]
                }
                if let compactResult = obj["compact_result"] as? String {
                    if compactResult == "failed" {
                        let err = (obj["compact_error"] as? String) ?? "未知原因"
                        return [.system("压缩失败：\(err)")]
                    }
                    return [.system("上下文已压缩")]
                }
                return []
            case "compact_boundary":
                // Successful `/compact` reports here (not via status).
                let pre = (obj["compact_metadata"] as? [String: Any])?["pre_tokens"] as? Int
                return [.system(pre.map { "上下文已压缩（压缩前 \($0) tokens）" } ?? "上下文已压缩")]
            case "api_retry":
                let attempt = obj["attempt"] as? Int ?? 0
                let max = obj["max_retries"] as? Int ?? 0
                let status = obj["error_status"] as? Int ?? 0
                let err = obj["error"] as? String ?? ""
                return [.system("API 重试 \(attempt)/\(max) status=\(status) \(err)")]
            case "error":
                let msg = (obj["error"] as? String) ?? raw
                return [.error(msg)]
            default:
                return [.system("system:\(subtype)")]
            }
        case "assistant":
            var out: [RemoteAgentEvent] = []
            if let message = obj["message"] as? [String: Any],
               let content = message["content"] as? [[String: Any]] {
                var texts: [String] = []
                var thinkings: [String] = []
                for block in content {
                    let btype = block["type"] as? String ?? ""
                    if btype == "text", let text = block["text"] as? String {
                        texts.append(text)
                    } else if btype == "thinking", let thinking = block["thinking"] as? String {
                        thinkings.append(thinking)
                    } else if btype == "tool_use",
                              let name = block["name"] as? String {
                        let input = (block["input"] as? [String: Any]).map { stringify($0) } ?? ""
                        out.append(.toolStart(name: name, input: input))
                    }
                }
                let think = thinkings.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !think.isEmpty {
                    out.insert(.thinking(think), at: 0)
                }
                let text = texts.joined(separator: "\n")
                if !text.isEmpty {
                    out.insert(.assistantText(text), at: think.isEmpty ? 0 : 1)
                }
            } else if let text = obj["text"] as? String {
                out.append(.assistantText(text))
            }
            return out
        case "stream_event":
            if let event = obj["event"] as? [String: Any] {
                let et = event["type"] as? String ?? ""
                if et == "content_block_delta",
                   let delta = event["delta"] as? [String: Any] {
                    if let text = delta["text"] as? String {
                        return [.assistantText(text)]
                    }
                    if let thinking = delta["thinking"] as? String {
                        return [.thinking(thinking)]
                    }
                }
            }
            return []
        case "user":
            if let message = obj["message"] as? [String: Any],
               let content = message["content"] as? [[String: Any]] {
                for block in content {
                    if block["type"] as? String == "tool_result",
                       let contentVal = block["content"] {
                        let output = stringifyToolResult(contentVal)
                        return [.toolEnd(name: "tool", input: "", output: output)]
                    }
                }
            }
            return []
        case "result":
            if let subtype = obj["subtype"] as? String, subtype == "error" {
                let err = (obj["error"] as? String) ?? "agent error"
                return [.error(err)]
            }
            var events: [RemoteAgentEvent] = []
            if let usage = contextUsage(from: obj) {
                events.append(usage)
            }
            events.append(.done)
            return events
        default:
            return [.system(raw)]
        }
    }

    /// `result` carries the turn's final API usage plus a window size per model. The three
    /// input counters are disjoint, so their sum is the whole prompt; adding the output gives
    /// how much of the window the conversation now occupies.
    private static func contextUsage(from result: [String: Any]) -> RemoteAgentEvent? {
        guard let usage = result["usage"] as? [String: Any] else { return nil }
        let used = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
            .compactMap { usage[$0] as? Int }
            .reduce(0, +)
        guard used > 0 else { return nil }
        // Subagents log their own entry; the widest window is the one the conversation runs in.
        guard let modelUsage = result["modelUsage"] as? [String: Any] else { return nil }
        var total = 0
        for entry in modelUsage.values {
            guard let window = (entry as? [String: Any])?["contextWindow"] as? Int else { continue }
            total = max(total, window)
        }
        guard total > 0 else { return nil }
        return .contextUsage(used: used, total: total)
    }

    private static func parseGrok(_ obj: [String: Any], raw: String) -> RemoteAgentEvent? {
        // ACP multi-turn path: method: session/update
        if let method = obj["method"] as? String, method.contains("session/update") {
            if let params = obj["params"] as? [String: Any],
               let update = params["update"] as? [String: Any] {
                let ut = update["sessionUpdate"] as? String ?? update["type"] as? String ?? ""
                if ut.contains("agent_message") || ut.contains("agent_message_chunk"),
                   let content = update["content"] as? [String: Any],
                   let text = content["text"] as? String {
                    return .assistantText(text)
                }
                if ut.contains("tool_call"), let title = update["title"] as? String {
                    return .toolStart(name: title, input: stringify(update))
                }
            }
            return .system(raw)
        }

        // Headless streaming-json: one typed event per line.
        let type = obj["type"] as? String ?? ""
        switch type {
        case "text":
            if let data = obj["data"] as? String { return .assistantText(data) }
            return nil
        case "tool_call":
            let name = (obj["title"] as? String) ?? (obj["toolName"] as? String) ?? "tool"
            let input = obj["rawInput"].map { stringifyAny($0) } ?? ""
            return .toolStart(name: name, input: input)
        case "tool_call_update":
            guard let status = obj["status"] as? String, status == "completed" else { return nil }
            let output = obj["rawOutput"].map { stringifyAny($0) } ?? ""
            return .toolEnd(name: "tool", input: "", output: output)
        case "available_commands", "usage", "end", "reasoning", "thinking":
            return nil
        case "":
            break
        default:
            return nil
        }

        if let text = obj["text"] as? String { return .assistantText(text) }
        if let message = obj["message"] as? String { return .assistantText(message) }
        return .system(raw)
    }

    private static func stringifyAny(_ value: Any) -> String {
        if let dict = value as? [String: Any] { return stringify(dict) }
        if let s = value as? String { return s }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "\(value)"
    }

    private static func parseGeneric(_ obj: [String: Any], raw: String) -> RemoteAgentEvent? {
        if let text = obj["text"] as? String { return .assistantText(text) }
        if let message = obj["message"] as? String { return .assistantText(message) }
        return .system(raw)
    }

    private static func stringify(_ dict: [String: Any]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .prettyPrinted]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "\(dict)"
    }

    private static func stringifyToolResult(_ value: Any) -> String {
        if let s = value as? String { return s }
        if let arr = value as? [[String: Any]] {
            return arr.map { block in
                if let t = block["text"] as? String { return t }
                return stringify(block)
            }.joined(separator: "\n")
        }
        if let dict = value as? [String: Any] { return stringify(dict) }
        return "\(value)"
    }

    private static func firstJSONString(_ line: String, key: String) -> String? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let v = obj[key] as? String { return v }
        if let nested = obj["message"] as? [String: Any], let v = nested[key] as? String { return v }
        return nil
    }

    private func jsonString(_ obj: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}

/// Thread-safe line accumulator for process pipes.
private final class LineSplitter: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()

    func reset() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
        var lines: [String] = []
        while let range = buffer.range(of: Data([0x0A])) {
            let lineData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                lines.append(trimmed)
            }
        }
        return lines
    }
}
