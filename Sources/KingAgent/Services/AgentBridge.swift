import Foundation
import Darwin

/// Streams remote CLI agent output as structured events.
/// Primary multi-turn path: Claude Code `--input-format stream-json --output-format stream-json`.
actor AgentBridge {
    enum StartError: LocalizedError {
        case missingSession

        var errorDescription: String? { "原 Claude 会话不存在" }
    }

    private let ssh: SSHClient
    private let profile: HostProfile
    private let agentKind: AgentKind
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var onEvent: (@Sendable (RemoteAgentEvent) async -> Void)?
    private var sessionId: String?
    /// Claude `--session-id` for an in-flight fork. Stream `session_id` values that disagree
    /// with it are ignored so a parent id cannot be written onto the child conversation.
    private var expectedForkSessionID: String?
    private var isRunning = false
    private var isPersistent = false
    private var generation = UUID()
    private var remoteRunID: UUID?
    private var stopTask: Task<Bool, Never>?
    private(set) var stopError: String?
    private var startingGeneration: UUID?
    private var missingResumeSession = false
    private var launchedDefaults: Magpie.AgentDefaults?
    private var launchedModelID: String?
    private var launchedEffort: ThinkingEffort?
    private var codexDiagnostics: [String] = []
    /// `turn.failed` / stream `error` already surfaced. Exit must not report it again.
    private var codexReportedFailure = false
    /// JSON-RPC ids we mint for ACP requests. Start at 1: Grok's reverse-requests use `0`.
    private var grokRPCID = 1
    private var grokPendingRPC: [String: CheckedContinuation<[String: Any], Error>] = [:]
    /// In-flight `session/prompt` id. Its JSON-RPC result is the turn boundary (`.done`).
    private var grokPromptRPCID: String?
    /// Prompt size of the most recent API call. A call opens with a partial figure and closes
    /// with its full one, so the largest seen is the true current size — until `/compact`, which
    /// shrinks the prompt and clears the baseline.
    private var lastCallTokens: Int?
    /// Figure from the call currently streaming, held back until that call closes.
    private var provisionalCallTokens: Int?
    /// Model window size, learned from `result`. Constant for the session's model, so it is
    /// kept across turns — that is what lets the ring update mid-turn instead of once at the end.
    private var contextWindow: Int?
    /// Characters produced since that figure was reported — the growth its successor will carry.
    /// Only ever feeds a projection, which the next report replaces.
    private var unmeasuredChars = 0
    private var lastContextPublishAt: ContinuousClock.Instant?
    /// Task `tool_use` ids being tracked as subagents, so the `tool_result` that carries one
    /// back closes that subagent instead of opening a plain tool row.
    private var subagentToolUseIDs: Set<String> = []
    /// 每条 `_x.ai/session_notification` 通知的 `_meta.eventId`，见过的记这里。
    /// 请求 recap 时 CLI 会把上一次生成的摘要重放一遍（同一个 eventId），不按 id 去重就会
    /// 拿一份旧摘要覆盖新的。只保留最近若干个——通知很稀疏，不需要无界集合。
    /// 放在主线程是因为去重发生在 `parseGrokEvents`（`parseAgentEvents` 是 `@MainActor`）；
    /// 会话换了 eventId 会从头来过，所以这里只按「最近 32 个」做窗口，不跨会话清理。
    @MainActor private static var seenRecapNotificationIDs = [String]()

    /// Rough English/code ratio, for the projection only.
    private static let charsPerToken = 4
    /// Streaming fires per token; the ring does not need to move that often.
    private static let contextPublishInterval: Duration = .milliseconds(400)

    private let ioQueue = DispatchQueue(label: "kingagent.agent.io")
    /// Events waiting to be delivered in order; see `emit(_:)`.
    private var pendingEvents: [RemoteAgentEvent] = []
    private var eventPump: Task<Void, Never>?
    /// Highest undecodable-line count already surfaced, so the notice fires once per increase.
    private var reportedUndecodableLines = 0
    /// Tail of the serialised stdout-processing chain. `readabilityHandler` fires on a pipe
    /// thread, and each `Task` it used to spawn was scheduled independently — so two reads
    /// could be processed in the wrong order and splice the reply. Chaining each batch onto
    /// the previous one's completion removes the scheduler from the picture.
    ///
    /// `nonisolated` so the pipe thread can append without hopping onto the actor first:
    /// awaiting that hop would itself be reorderable, which is the bug being fixed.
    private nonisolated let stdoutChain = LineChain()
    private nonisolated let stderrChain = LineChain()

    private nonisolated func enqueueStdout(_ lines: [String], generation: UUID) {
        stdoutChain.append(lines) { [weak self] batch in
            await self?.handleStdoutLines(batch, generation: generation)
        }
    }

    private nonisolated func enqueueStderr(_ lines: [String], generation: UUID, lost: Int) {
        stderrChain.append(lines) { [weak self] batch in
            await self?.handleStderrLines(batch, generation: generation, lost: lost)
        }
    }

    private nonisolated func resetChains() {
        stdoutChain.reset()
        stderrChain.reset()
    }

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
        resumeAnchor: String? = nil,
        modelID: String? = nil,
        effort: ThinkingEffort? = nil,
        reloadMagpie: Bool = false,
        fork: AgentForkRequest? = nil,
        onEvent: @escaping @Sendable (RemoteAgentEvent) async -> Void
    ) async throws {
        try Task.checkCancellation()
        let magpie = Magpie(ssh: ssh)
        var resumeSessionID = resumeSessionID
        var resumeAnchor = resumeAnchor
        var fork = fork
        if fork?.binding == .claudeFork, fork?.childSessionID?.isEmpty != false {
            fork?.childSessionID = UUID().uuidString
        }
        if let fork {
            // The fork request names the parent. Do not also resume that parent: Claude puts
            // the parent on `--resume` and the child on `--session-id`; Grok forks and then
            // resumes only the child.
            if fork.binding == .claudeFork {
                resumeSessionID = fork.sourceSessionID
                if let anchor = fork.resumeAnchor, !anchor.isEmpty {
                    resumeAnchor = anchor
                }
            } else if fork.binding == .grokFork {
                resumeSessionID = nil
                resumeAnchor = nil
            }
        }
        var defaults: Magpie.AgentDefaults?
        if isRunning, fork != nil {
            // A pending fork must not keep talking to a session that was started blank.
            guard await stop() else {
                throw SSHError.processFailed("停止旧 Agent 失败，请重试停止")
            }
            try Task.checkCancellation()
        }
        if isRunning {
            let selectionChanged = modelID != launchedModelID || effort != launchedEffort
            guard isPersistent, reloadMagpie || selectionChanged else { return }
            let previousRun = generation
            defaults = try? await magpie.agentDefaults(for: agentKind)
            try checkRun(previousRun)
            let defaultsChanged = defaults.map { $0 != launchedDefaults } ?? false
            guard selectionChanged || defaultsChanged else { return }
            resumeSessionID = resumeSessionID ?? sessionId
            guard await stop() else {
                throw SSHError.processFailed("停止旧 Agent 失败，请重试停止")
            }
            try Task.checkCancellation()
        }
        let runID = try beginRun()
        startingGeneration = runID
        missingResumeSession = false
        defer {
            if process == nil, generation == runID { remoteRunID = nil }
            if startingGeneration == runID { startingGeneration = nil }
        }
        self.onEvent = onEvent
        if defaults == nil {
            defaults = try? await magpie.agentDefaults(for: agentKind)
            try checkRun(runID)
        }
        if let child = fork?.childSessionID, fork?.binding == .claudeFork, !child.isEmpty {
            sessionId = child
            expectedForkSessionID = child
        } else {
            expectedForkSessionID = nil
            // Grok's child id arrives from `_x.ai/session/fork`. Leave it unset until then
            // so a parent id cannot be persisted onto the new conversation.
            sessionId = fork?.binding == .grokFork
                ? nil
                : resumeSessionID.flatMap { $0.isEmpty ? nil : $0 }
        }

        if modelID != nil, agentKind == .grok, defaults?.model.hasPrefix("magpie/") != true {
            throw SSHError.processFailed("请先在远端 Magpie 的 Agent 页面连接 Grok Build 并选一个网关模型")
        }
        var claudeModel: String?
        if modelID == nil, agentKind == .claude, resumeSessionID?.isEmpty == false {
            let defaultModel = defaults.flatMap { $0.model.isEmpty ? nil : $0.model } ?? "default"
            claudeModel = (try? await magpie.claudeLaunchModel()) ?? defaultModel
            try checkRun(runID)
        }
        let remoteCommand = try await buildLaunchCommand(
            resumeSessionID: resumeSessionID, resumeAnchor: resumeAnchor,
            forkChildSessionID: fork?.binding == .claudeFork ? fork?.childSessionID : nil,
            modelID: modelID, effort: effort,
            claudeModel: claudeModel, claudeDefaultEffort: defaults?.effort
        )
        try checkRun(runID)
        let cwd = resolveWorkdir(workdir)
        let command = RemoteAgentProcess.launchCommand(remoteCommand, id: runID, kind: await ssh.shellKind)
        let proc = try await ssh.makeExecProcess(command, cwd: cwd, forceTTY: false)
        try checkRun(runID)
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
        lastCallTokens = nil
        provisionalCallTokens = nil
        contextWindow = nil
        unmeasuredChars = 0
        lastContextPublishAt = nil
        subagentToolUseIDs.removeAll()
        reportedUndecodableLines = 0
        resetChains()

        attachIO(proc: proc, stdout: stdout.fileHandleForReading, stderr: stderr.fileHandleForReading)
        launchedDefaults = defaults
        launchedModelID = modelID
        launchedEffort = effort

        if agentKind == .grok {
            do {
                // Grok ACP `session/new` rejects relative cwd (`Path is not absolute: .`).
                let absoluteCwd = try await grokAbsoluteCwd(cwd)
                try checkRun(runID)
                let selection = modelID.map { Magpie.AgentDefaults(model: "magpie/" + $0, effort: "") }
                try await grokHandshake(
                    cwd: absoluteCwd, resumeSessionID: resumeSessionID,
                    forkSourceSessionID: fork?.binding == .grokFork ? fork?.sourceSessionID : nil,
                    defaults: selection ?? defaults, effort: effort, generation: runID
                )
            } catch {
                guard generation == runID else { throw CancellationError() }
                await stop()
                throw error
            }
        } else {
            try await Task.sleep(nanoseconds: 800_000_000)
            try checkRun(runID)
            if !isRunning {
                if missingResumeSession { throw StartError.missingSession }
                throw SSHError.processFailed("远程 Agent 进程已退出，请查看系统消息")
            }
        }
        try checkRun(runID)
    }

    private func beginRun() throws -> UUID {
        guard stopTask == nil, remoteRunID == nil else {
            throw SSHError.processFailed("上一 Agent 进程尚未停止，请重试停止")
        }
        generation = UUID()
        remoteRunID = generation
        return generation
    }

    private func checkRun(_ id: UUID) throws {
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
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

    /// Sends one user turn. Returns the uuid the CLI will key this message by, so the caller
    /// can address it later (`--rewind-files <uuid>` restores files to the state before it).
    /// Only claude takes a `uuid` on the user message; the other kinds return nil.
    @discardableResult
    func send(_ text: String, images: [AttachedImage] = []) async throws -> String? {
        try Task.checkCancellation()
        guard isRunning, processAlive, let stdinHandle else {
            throw SSHError.notConnected("agent 流式会话未运行")
        }
        if agentKind == .claude {
            lastCallTokens = nil
            provisionalCallTokens = nil
            unmeasuredChars = 0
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
            // Minted here rather than by the CLI: the caller needs the id the moment the
            // message is appended, and `--replay-user-messages` only echoes it back later.
            let userMessageID = UUID().uuidString
            let payload: [String: Any] = [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": content,
                ],
                "uuid": userMessageID,
            ]
            guard var line = jsonString(payload) else {
                throw SSHError.processFailed("无法编码用户消息")
            }
            line += "\n"
            try stdinHandle.write(contentsOf: Data(line.utf8))
            return userMessageID
        } else if agentKind == .grok {
            try sendGrokPrompt(text)
        } else {
            try stdinHandle.write(contentsOf: Data((text + "\n").utf8))
        }
        return nil
    }

    /// Run a single-shot agent prompt (grok/codex / claude one-shot).
    func runOnce(
        prompt: String,
        workdir: String? = nil,
        modelID: String? = nil,
        effort: ThinkingEffort? = nil,
        sandbox: CodexSandboxPolicy? = nil,
        onEvent: @escaping @Sendable (RemoteAgentEvent) async -> Void
    ) async throws {
        try Task.checkCancellation()
        let runID = try beginRun()
        defer { if process == nil, generation == runID { remoteRunID = nil } }
        self.onEvent = onEvent
        lastCallTokens = nil
        provisionalCallTokens = nil
        unmeasuredChars = 0
        codexDiagnostics.removeAll()
        codexReportedFailure = false
        let cmd = try await buildOneShotCommand(prompt: prompt, modelID: modelID, effort: effort, sandbox: sandbox)
        try checkRun(runID)
        let command = RemoteAgentProcess.launchCommand(cmd, id: runID, kind: await ssh.shellKind)
        let proc = try await ssh.makeExecProcess(command, cwd: resolveWorkdir(workdir), forceTTY: false)
        try checkRun(runID)
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr
        // 单次调用不读 stdin。Codex 三档都是 `--ask-for-approval never`，没有确认可读。
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
        process = proc
        isRunning = true
        isPersistent = false
        contextWindow = nil
        subagentToolUseIDs.removeAll()
        reportedUndecodableLines = 0
        resetChains()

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
        try checkRun(runID)
        if isCurrent(proc) { await handleExit(proc) }
    }

    /// 把远端文件回退到某条用户消息之前的状态。
    ///
    /// `--rewind-files` 是 CLI 的一个独立动作，不能和 prompt 混用，而且它自己会 `--resume`
    /// 同一个 session——所以调用方必须先把常驻进程停掉，否则两个进程会同时操作一份会话。
    /// 这里只负责执行并把输出带回去，进程生命周期由 `SessionController` 管。
    ///
    /// **必须在会话的项目目录里跑**：快照记的是相对路径，工作目录不对就会解析到别处，
    /// CLI 不报错、只把该文件列为 skipped，看起来像成功但文件没变。调用方传项目目录进来。
    ///
    /// session id 与消息 uuid 都是 UUID，直接插值即可，不需要再套一层引号。
    func rewindFiles(userMessageID: String, workdir: String) async throws -> String {
        guard agentKind == .claude else {
            throw SSHError.processFailed("只有 Claude 支持文件回退")
        }
        guard let sid = sessionId, !sid.isEmpty else {
            throw SSHError.processFailed("会话尚未建立，无法回退")
        }
        let cmd = await buildRewindCommand(sessionID: sid, userMessageID: userMessageID)
        return try await ssh.run(cmd, cwd: resolveWorkdir(workdir), timeout: 120)
    }

    /// 与常驻进程同源：`--rewind-files` 依赖 `--resume`，而它读的是**自己进程的环境**，
    /// 不是产生快照那个会话的。少了这个变量 CLI 直接回 `File rewinding is not enabled.`
    /// 并保持文件不动。
    private func buildRewindCommand(sessionID: String, userMessageID: String) async -> String {
        let kind = await ssh.shellKind
        let checkpoints = ShellQuoting.environmentPrefix(
            "CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING=true", kind: kind)
        let base = "claude --resume \(sessionID) --rewind-files \(userMessageID)"
        return kind == .powershell ? checkpoints + base : checkpoints + "exec " + base
    }

    @discardableResult
    func stop() async -> Bool {
        if let stopTask { return await stopTask.value }
        if agentKind == .grok, let sid = sessionId, grokPromptRPCID != nil {
            try? writeJSONRPC([
                "jsonrpc": "2.0",
                "method": "session/cancel",
                "params": ["sessionId": sid],
            ])
        }
        failGrokPending(SSHError.processFailed("远程 Agent 进程已停止"))
        grokPromptRPCID = nil
        launchedDefaults = nil
        launchedModelID = nil
        launchedEffort = nil
        let runID = remoteRunID
        let oldProcess = process
        generation = UUID()
        expectedForkSessionID = nil
        onEvent = nil
        pendingEvents.removeAll()
        process = nil
        isRunning = false
        isPersistent = false
        if let stdinHandle {
            try? stdinHandle.close()
        }
        stdinHandle = nil
        let task = Task { await self.finishStop(runID: runID, process: oldProcess) }
        stopTask = task
        let stopped = await task.value
        stopTask = nil
        return stopped
    }

    /// The shared ControlMaster was replaced because a probe already found it dead.
    /// Forget a local ssh that has exited, or stop one that has not noticed yet, so the
    /// next `start` opens a session instead of writing into the old pipe.
    /// A probe that finds the link alive must not call this — that process is the live agent.
    func resetAfterConnectionLoss() async {
        if process?.isRunning == true {
            _ = await stop()
            return
        }
        generation = UUID()
        process = nil
        remoteRunID = nil
        isRunning = false
        isPersistent = false
        if let stdinHandle {
            try? stdinHandle.close()
        }
        stdinHandle = nil
        onEvent = nil
        pendingEvents.removeAll()
    }

    private func finishStop(runID: UUID?, process: Process?) async -> Bool {
        stopError = nil
        if let runID {
            do {
                let command = RemoteAgentProcess.stopCommand(id: runID, kind: await ssh.shellKind)
                _ = try await ssh.run(command, timeout: 15)
                remoteRunID = nil
            } catch {
                // 保留 runID，用户可重试；不能把「SSH 已断」当成「远端已经停止」。
                stopError = error.localizedDescription
            }
        }
        if let process, process.isRunning {
            process.terminate()
            for _ in 0..<10 {
                if !process.isRunning { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        await waitForEventPump()
        return stopError == nil
    }

    // MARK: - Non-blocking process I/O

    private func attachIO(proc: Process, stdout: FileHandle, stderr: FileHandle) {
        let bridge = self
        let generation = generation
        let stdoutSplitter = LineSplitter()
        let stderrSplitter = LineSplitter()

        stdout.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            let lines = stdoutSplitter.append(data)
            guard !lines.isEmpty else { return }
            bridge.enqueueStdout(lines, generation: generation)
        }
        stderr.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            let lines = stderrSplitter.append(data)
            guard !lines.isEmpty else { return }
            bridge.enqueueStderr(lines, generation: generation, lost: stderrSplitter.undecodableLines)
        }

        proc.terminationHandler = { p in
            stdout.readabilityHandler = nil
            stderr.readabilityHandler = nil
            Task {
                // `stop()` terminates the old process without waiting for it to die, so this
                // handler fires *after* a replacement may already be running. The exit state
                // it writes is process-wide, so an unguarded call would flip `isRunning` off
                // under the new session — the next `send` then throws "会话未运行". Only the
                // process we are still tracking may report an exit.
                guard await bridge.isCurrent(p) else { return }
                await bridge.handleExit(p)
            }
        }
    }

    // MARK: - Command builders

    private func buildLaunchCommand(
        resumeSessionID: String?, resumeAnchor: String?, forkChildSessionID: String?,
        modelID: String?, effort: ThinkingEffort?,
        claudeModel: String?, claudeDefaultEffort: String?
    ) async throws -> String {
        let kind = await ssh.shellKind
        let selection = try await launchOptions(modelID: modelID, effort: effort, kind: kind)
        switch agentKind {
        case .claude:
            // `--forward-subagent-text` is what puts a subagent's own text/thinking on the
            // stream, tagged with `parent_tool_use_id`. Without it a Task call is opaque.
            //
            // `--permission-prompt-tool stdio` is the only way to get `AskUserQuestion` in
            // print mode: without a host-side prompt surface the CLI does not register the
            // tool at all, and the model is told the environment does not provide it.
            //
            // File checkpointing 不是命令行开关，只能靠环境变量打开。打开后 CLI 在改文件前
            // 把原内容存进远端 `~/.claude/file-history/<session-id>/`，「回退到某条消息」就是
            // 拿那条消息的 uuid 去查这份快照。关掉它整条 rewind 通路就不存在。
            let checkpoints = ShellQuoting.environmentPrefix(
                "CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING=true", kind: kind)
            var base = "claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --dangerously-skip-permissions --replay-user-messages --forward-subagent-text --permission-prompt-tool stdio"
                + selection.arguments
            // Session ids are UUIDs — safe to interpolate without extra quoting.
            // `--fork-session` is documented to require `--resume` / `--continue` and leaves the
            // original session id unchanged. `--resume-session-at` (print mode) keeps the chain
            // up to and including that entry. The suffix is built in one place so the harness
            // asserts the same string the process is given.
            let forking = forkChildSessionID?.isEmpty == false
            if let resumeSessionID, !resumeSessionID.isEmpty {
                if forking, let child = forkChildSessionID {
                    base += ConversationFork.claudeForkFlags(
                        parentSessionID: resumeSessionID,
                        childSessionID: child,
                        anchor: resumeAnchor
                    )
                } else {
                    base += " --resume \(resumeSessionID)"
                }
                let quote = kind == .powershell ? ShellQuoting.psQuote : ShellQuoting.quote
                if let claudeModel { base += " --model \(quote(claudeModel))" }
                if modelID == nil, effort == nil, let claudeDefaultEffort, !claudeDefaultEffort.isEmpty {
                    base += " --effort \(quote(claudeDefaultEffort))"
                }
            }
            // 对话回退：只加载到该 entry 为止，之后的消息（含模型记忆）不再进入上下文。
            // 依赖 `--resume`，没有它 CLI 直接报错。锚点取「目标用户消息之前最后一条 entry」，
            // 所以在目标消息处回退会连那一轮的助手回复一起丢掉。
            // Fork already folded the anchor into `claudeForkFlags`; adding it again would
            // pass `--resume-session-at` twice.
            if !forking, let resumeAnchor, !resumeAnchor.isEmpty, resumeSessionID?.isEmpty == false {
                base += " --resume-session-at \(resumeAnchor)"
            }
            // `exec` is a POSIX shell builtin — PowerShell will reject it. It must sit
            // immediately before `claude`: `exec export …` would replace the shell with
            // the builtin and the CLI would never start, so the env prefix goes outside.
            return checkpoints + selection.environment + (kind == .powershell ? base : "exec " + base)
        case .grok:
            // Headless `grok --single` is non-interactive: `ask_user_question` fails
            // immediately. ACP stdio is the bidirectional path (questions, permissions).
            // `--no-leader` keeps this conversation off a TUI leader that may already
            // be running on the same host.
            let grok = "grok --no-auto-update agent --always-approve --no-leader" + selection.arguments + " stdio"
            return kind == .powershell ? grok : "exec " + grok
        case .codex:
            return kind == .powershell ? "powershell -NoLogo" : "bash --noprofile --norc"
        }
    }

    private func buildOneShotCommand(
        prompt: String, modelID: String?, effort: ThinkingEffort?, sandbox: CodexSandboxPolicy? = nil
    ) async throws -> String {
        let kind = await ssh.shellKind
        let q = kind == .powershell ? ShellQuoting.psQuote(prompt) : ShellQuoting.quote(prompt)
        let selection = try await launchOptions(modelID: modelID, effort: effort, sandbox: sandbox, kind: kind)
        switch agentKind {
        case .claude:
            return selection.environment + "claude -p --output-format stream-json --verbose --include-partial-messages --dangerously-skip-permissions --forward-subagent-text"
                + selection.arguments + " -- " + q
        case .grok:
            return "grok --output-format streaming-json" + selection.arguments + " --single " + q
        case .codex:
            // Without `--json`, exec writes only the final message to stdout and hides
            // command, patch, and MCP activity on stderr. The UI then looks like a model
            // that never calls tools. Sandbox flags ride in `selection.arguments`.
            return "codex exec --json --skip-git-repo-check" + selection.arguments + " -- " + q
        }
    }

    private func launchOptions(
        modelID: String?, effort: ThinkingEffort?, sandbox: CodexSandboxPolicy? = nil, kind: RemoteShellKind
    ) async throws -> (environment: String, arguments: String) {
        guard effort?.isSupported(by: agentKind) != false else {
            throw SSHError.processFailed("\(agentKind.displayName) 不支持所选思考强度")
        }
        let quote = kind == .powershell ? ShellQuoting.psQuote : ShellQuoting.quote
        // Codex 才附加沙箱。nil 用默认档，避免旧对话漏掉 `--sandbox` 而落到远端 config.toml。
        func finish(_ environment: String, _ arguments: String) -> (environment: String, arguments: String) {
            guard agentKind == .codex else { return (environment, arguments) }
            let policy = sandbox ?? .defaultPolicy
            return (environment, arguments + policy.execArguments(quote: quote))
        }
        var environment = ""
        var arguments = ""
        if let effort {
            switch agentKind {
            case .claude:
                environment = ShellQuoting.environmentPrefix("CLAUDE_CODE_EFFORT_LEVEL=\(effort.rawValue)", kind: kind)
                arguments = " --effort " + quote(effort.rawValue)
            case .grok:
                arguments = " --reasoning-effort " + quote(effort.rawValue)
            case .codex:
                arguments = " -c " + quote("model_reasoning_effort=\"\(effort.rawValue)\"")
            }
        }
        guard let id = modelID else { return finish(environment, arguments) }
        if agentKind == .grok { return finish("", arguments + " --model " + quote("magpie/" + id)) }
        let magpie = Magpie(ssh: ssh)
        let gateway = try await magpie.localGateway()
        if agentKind == .claude {
            let settings = try await magpie.claudeSettings(for: id, gateway: gateway)
            environment += ShellQuoting.environmentPrefix(
                "ANTHROPIC_BASE_URL=\(gateway.absoluteString)\nANTHROPIC_AUTH_TOKEN=magpie-claude\nANTHROPIC_API_KEY=",
                kind: kind
            )
            if effort != nil, let capabilities = settings.env?.modelCapabilities {
                environment += kind == .powershell
                    ? "$env:CLAUDE_CODE_MODEL_CAPABILITIES = \(quote(capabilities)); "
                    : "export CLAUDE_CODE_MODEL_CAPABILITIES=\(quote(capabilities)); "
            }
            return finish(environment, arguments + " --model " + quote(settings.model))
        }
        let base = gateway.appending(path: "v1").absoluteString
        let catalog = gateway.appending(path: "v1/codex/models").absoluteString
        let provider = """
        model_providers.magpie={name="magpie",base_url="\(base)",model_catalog_url="\(catalog)",wire_api="responses",supports_websockets=false,experimental_bearer_token="magpie-codex",http_headers={"x-openai-actor-authorization"="magpie"}}
        """
        arguments += " -c " + quote("model_provider=\"magpie\"") + " -c " + quote(provider) + " --model " + quote(id)
        return finish("", arguments)
    }

    // MARK: - Output handling

    /// Lines from one pipe read, handled in the order they arrived. Text chunks are
    /// position-dependent — reordering them splices the reply — so the batch is drained
    /// sequentially rather than as independent tasks.
    private func handleStdoutLines(_ lines: [String], generation: UUID) async {
        for line in lines {
            guard self.generation == generation else { return }
            await handleStdoutLine(line, generation: generation)
        }
    }

    private func handleStdoutLine(_ line: String, generation: UUID) async {
        if agentKind == .grok {
            await handleGrokLine(line, generation: generation)
            return
        }
        let parsed = await Self.parseAgentEvents(line, kind: agentKind)
        guard self.generation == generation else { return }
        // A parked `can_use_tool` request blocks the turn until it is answered, so it is dealt
        // with before anything else on the line.
        if let request = parsed.permissionRequest {
            handlePermissionRequest(request)
        }
        publishContextUsage(from: parsed)
        // The entry uuid is independent of what the line has to show, so it goes out before
        // the empty-events early return below can drop it.
        if let entryUUID = parsed.entryUUID, !entryUUID.isEmpty {
            emit(.entryUUID(entryUUID))
        }
        let events = parsed.events
        if events.isEmpty {
            // Partial-message chatter: recognized, deliberately silent.
            if parsed.isProtocol { return }
            // grok streaming-json uses typed events; unparsed JSON is protocol noise, not UI text.
            if agentKind == .grok {
                if !line.hasPrefix("{") && !line.hasPrefix("[") {
                    emit(.assistantText(line))
                }
                return
            }
            if line.hasPrefix("{") || line.hasPrefix("[") {
                emit(.system(String(line.prefix(240))))
            } else {
                emit(.assistantText(line))
            }
            return
        }
        if let sid = Self.firstJSONString(line, key: "session_id"), !sid.isEmpty {
            if let expected = expectedForkSessionID, sid != expected {
                sessionId = expected
            } else {
                sessionId = sid
            }
        }
        for event in events {
            switch event {
            case .subagent(.started(let toolUseID, _, _, _)):
                if !toolUseID.isEmpty { subagentToolUseIDs.insert(toolUseID) }
                emit(event)
            case .toolEnd(let id, _, _, _, let isError, _):
                // The result handed back to a Task call ends that subagent; it never was a
                // tool row in the parent turn to begin with.
                if !id.isEmpty, subagentToolUseIDs.contains(id) {
                    emit(.subagent(.finished(toolUseID: id, isError: isError)))
                } else {
                    emit(event)
                }
            default:
                if agentKind == .codex, case .error = event {
                    codexReportedFailure = true
                }
                emit(event)
            }
        }
    }

    // MARK: - Parked permission requests

    /// Deal with a `can_use_tool` request, which the CLI is parked on until it is answered.
    ///
    /// Nothing here may be dropped: an `AskUserQuestion` becomes a panel in the UI, and any
    /// other tool is allowed outright — the same outcome `--dangerously-skip-permissions`
    /// gives every tool that never asks. `EnterPlanMode` / `ExitPlanMode` reach this path
    /// because the prompt surface that buys us `AskUserQuestion` registers them as well.
    private func handlePermissionRequest(_ request: ParsedPermissionRequest) {
        guard let questions = request.questions, !questions.isEmpty else {
            allow(requestID: request.requestID, inputJSON: request.inputJSON)
            return
        }
        emit(.ask(PendingAsk(
            requestID: request.requestID,
            inputJSON: request.inputJSON,
            questions: questions
        )))
    }

    /// Hand back the answer to a parked question. `answers` is keyed by the question text —
    /// the exact string the CLI asked with, which is what it matches on.
    func answerAsk(_ ask: PendingAsk) async {
        guard !ask.answers.isEmpty else { return }
        if agentKind == .grok {
            try? writeJSONRPC([
                "jsonrpc": "2.0",
                "id": GrokACP.jsonRPCIdWire(ask.requestID),
                "result": [
                    "outcome": "accepted",
                    "answers": ask.answers,
                    "partial_answers": [:] as [String: String],
                ],
            ])
            return
        }
        allow(requestID: ask.requestID, inputJSON: ask.inputJSON, patch: ["answers": ask.answers])
    }

    /// Dismiss a parked question without answering. The CLI hands the model a failed tool
    /// result carrying `message`, and the turn carries on with the model deciding for itself.
    func skipAsk(requestID: String) async {
        if agentKind == .grok {
            try? writeJSONRPC([
                "jsonrpc": "2.0",
                "id": GrokACP.jsonRPCIdWire(requestID),
                "result": ["outcome": "cancelled"],
            ])
            return
        }
        writeControlResponse([
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": requestID,
                "response": [
                    "behavior": "deny",
                    "message": "用户跳过了这个提问，未作回答。",
                ],
            ],
        ])
    }

    /// The call's own input is echoed back untouched: the rewritten input has to satisfy the
    /// same schema it arrived in, so only the answers are added to it.
    private func allow(requestID: String, inputJSON: String, patch: [String: Any] = [:]) {
        var input = (try? JSONSerialization.jsonObject(with: Data(inputJSON.utf8))) as? [String: Any] ?? [:]
        for (key, value) in patch { input[key] = value }
        writeControlResponse([
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": requestID,
                "response": [
                    "behavior": "allow",
                    "updatedInput": input,
                ],
            ],
        ])
    }

    /// Control frames go down the same stdin as user messages. A missing process means the
    /// turn is already over — the panel waiting on it is cleared by `done` / `error`.
    private func writeControlResponse(_ payload: [String: Any]) {
        guard isRunning, processAlive, let stdinHandle, var line = jsonString(payload) else { return }
        line += "\n"
        try? stdinHandle.write(contentsOf: Data(line.utf8))
    }

    // MARK: - Grok ACP

    private func writeJSONRPC(_ payload: [String: Any]) throws {
        guard isRunning, processAlive, let stdinHandle, var line = jsonString(payload) else {
            throw SSHError.processFailed("无法写入 Grok 会话")
        }
        line += "\n"
        try stdinHandle.write(contentsOf: Data(line.utf8))
    }

    /// Grok 1.0.13+ `session/new` requires an absolute cwd. `wrap()` already cd'd
    /// the process, so `pwd` in that directory is the reliable answer for `~` paths.
    private func grokAbsoluteCwd(_ workdir: String?) async throws -> String {
        if let workdir {
            let trimmed = workdir.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("/") { return trimmed }
            let chars = Array(trimmed)
            if chars.count >= 3, chars[0].isLetter, chars[1] == ":",
               chars[2] == "\\" || chars[2] == "/" {
                return trimmed
            }
        }
        let kind = await ssh.shellKind
        let cmd = kind == .powershell ? "(Get-Location).Path" : "pwd -P"
        let path = try await ssh.run(cmd, cwd: workdir, timeout: 15)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            throw SSHError.processFailed("无法解析 Grok 工作目录")
        }
        return path
    }

    /// Copy the parent Grok session, then resume the child once in this process.
    ///
    /// `_x.ai/session/fork` is not in the `initialize` capability list and does not register
    /// the child in the process session table — `session/prompt` on the new id returns
    /// `unknown session id` until `session/resume`. Callers must not resume a second time.
    /// `session/fork` without the `_x.ai/` prefix is `Method not found`.
    private func forkGrokSession(
        sourceSessionID: String, cwd: String, baseParams: [String: Any], generation: UUID
    ) async throws -> (sessionID: String, resumed: [String: Any]) {
        let fields = ConversationFork.grokForkParams(sourceSessionID: sourceSessionID, cwd: cwd)
        let params = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.value as Any) })
        let forked = try await grokRPC("_x.ai/session/fork", params: params, timeout: .seconds(60))
        try checkRun(generation)
        guard let newID = forked["newSessionId"] as? String, !newID.isEmpty else {
            throw SSHError.processFailed("Grok 分叉没有返回 newSessionId")
        }
        var resumedParams = baseParams
        resumedParams["sessionId"] = newID
        let resumed = try await grokRPC("session/resume", params: resumedParams, timeout: .seconds(45))
        try checkRun(generation)
        sessionId = newID
        return (newID, resumed)
    }

    private func grokHandshake(
        cwd: String, resumeSessionID: String?, forkSourceSessionID: String?,
        defaults: Magpie.AgentDefaults?, effort: ThinkingEffort?, generation: UUID
    ) async throws {
        grokRPCID = 1
        grokPromptRPCID = nil
        let initResult = try await grokRPC("initialize", params: [
            "protocolVersion": 1,
            "clientInfo": [
                "name": "KingAgent",
                "version": "1.0.0",
            ],
            "clientCapabilities": [:] as [String: Any],
        ], timeout: .seconds(45))
        try checkRun(generation)
        let modelState = (initResult["_meta"] as? [String: Any])?["modelState"] as? [String: Any]
        let models = modelState?["availableModels"] as? [[String: Any]] ?? []
        let methods = initResult["authMethods"] as? [[String: Any]] ?? []
        if methods.contains(where: { ($0["id"] as? String) == "cached_token" }) {
            _ = try? await grokRPC(
                "authenticate",
                params: ["methodId": "cached_token"],
                timeout: .seconds(12)
            )
            try checkRun(generation)
        }
        let params: [String: Any] = [
            "cwd": cwd,
            "mcpServers": [] as [Any],
            "_meta": ["yoloMode": true],
        ]
        if let forkSourceSessionID, !forkSourceSessionID.isEmpty {
            let (newID, resumed) = try await forkGrokSession(
                sourceSessionID: forkSourceSessionID, cwd: cwd, baseParams: params, generation: generation
            )
            try await applyGrokDefaults(
                defaults, effort: effort, models: models, resumed: resumed, sessionID: newID, generation: generation
            )
            emit(.system("会话已就绪 · 已从父会话分叉 · \(newID.prefix(8))"))
            return
        }
        // 优先 `session/resume`：它只把会话接回来，**不重放历史**（实测同一会话 load 会吐 34 条
        // 带 `_meta.isReplay` 的 update，resume 一条都没有）。界面自己就是历史，重放纯属噪声。
        // 老版本 CLI 没有 resume（`initialize` 的 sessionCapabilities 里才宣告），退回 `session/load`，
        // 那条路上的重放由 `GrokACP.isReplay` 挡掉。
        if let resumeSessionID, !resumeSessionID.isEmpty {
            var resumed = params
            resumed["sessionId"] = resumeSessionID
            for method in ["session/resume", "session/load"] {
                if let result = try? await grokRPC(method, params: resumed, timeout: .seconds(45)) {
                    try checkRun(generation)
                    sessionId = resumeSessionID
                    try await applyGrokDefaults(
                        defaults, effort: effort, models: models, resumed: result, sessionID: resumeSessionID, generation: generation
                    )
                    return
                }
                try checkRun(generation)
            }
            // 恢复失败时让调用方保留已保存的会话 ID，供用户重试。
            sessionId = nil
            throw SSHError.processFailed("无法恢复 Grok 会话 \(resumeSessionID)")
        }
        let created = try await grokRPC("session/new", params: params, timeout: .seconds(45))
        try checkRun(generation)
        guard let sid = created["sessionId"] as? String, !sid.isEmpty else {
            throw SSHError.processFailed("Grok ACP session/new 没有返回 sessionId")
        }
        sessionId = sid
        try await applyGrokDefaults(
            defaults, effort: effort, models: models, resumed: created, sessionID: sid, generation: generation
        )
        emit(.system("会话已就绪 · \(sid.prefix(8))"))
    }

    /// Grok 恢复会话时会保留原有选项，需显式同步 Magpie 当前的设置。
    private func applyGrokDefaults(
        _ defaults: Magpie.AgentDefaults?, effort: ThinkingEffort?, models: [[String: Any]],
        resumed: [String: Any], sessionID: String, generation: UUID
    ) async throws {
        let state = resumed["models"] as? [String: Any]
        let currentModel = state?["currentModelId"] as? String
        var options = resumed["configOptions"] as? [[String: Any]] ?? []
        var selectedModel = currentModel
        if let model = defaults?.model, !model.isEmpty, model != currentModel {
            do {
                let updated = try await grokRPC("session/set_config_option", params: [
                    "sessionId": sessionID, "configId": "model", "value": model,
                ], timeout: .seconds(12))
                options = updated["configOptions"] as? [[String: Any]] ?? []
            } catch {
                try checkRun(generation)
                _ = try await grokRPC("session/set_model", params: [
                    "sessionId": sessionID, "modelId": model,
                ], timeout: .seconds(12))
                options = []
            }
            try checkRun(generation)
            selectedModel = model
        }
        contextWindow = GrokACP.contextWindow(fromSessionNew: resumed, modelID: selectedModel)
        let option = options.first(where: { $0["id"] as? String == "reasoning_effort" })
        let choices = (option?["options"] as? [[String: Any]] ?? []).compactMap { $0["value"] as? String }
        let model = models.first { $0["modelId"] as? String == selectedModel }
        let modelDefault = (model?["_meta"] as? [String: Any])?["reasoningEffort"] as? String
        let defaultEffort = [defaults?.effort, modelDefault].compactMap { $0 }.first { choices.contains($0) }
        if let effort = effort?.rawValue ?? defaultEffort, option?["currentValue"] as? String != effort {
            _ = try await grokRPC("session/set_config_option", params: [
                "sessionId": sessionID, "configId": "reasoning_effort", "value": effort,
            ], timeout: .seconds(12))
            try checkRun(generation)
        }
    }

    private func grokRPC(
        _ method: String,
        params: [String: Any],
        timeout: Duration
    ) async throws -> [String: Any] {
        try Task.checkCancellation()
        let id = grokRPCID
        grokRPCID += 1
        let key = String(id)
        let generation = generation
        return try await withCheckedThrowingContinuation { cont in
            grokPendingRPC[key] = cont
            do {
                try writeJSONRPC([
                    "jsonrpc": "2.0",
                    "id": id,
                    "method": method,
                    "params": params,
                ])
            } catch {
                grokPendingRPC.removeValue(forKey: key)
                cont.resume(throwing: error)
                return
            }
            Task {
                try await Task.sleep(for: timeout)
                guard self.generation == generation else { return }
                timeoutGrokRPC(key)
            }
        }
    }

    private func timeoutGrokRPC(_ id: String) {
        guard let cont = grokPendingRPC.removeValue(forKey: id) else { return }
        cont.resume(throwing: SSHError.timeout)
    }

    private func failGrokPending(_ error: Error) {
        let pending = grokPendingRPC
        grokPendingRPC.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: error)
        }
    }

    private func sendGrokPrompt(_ text: String) throws {
        guard let sid = sessionId, !sid.isEmpty else {
            throw SSHError.notConnected("Grok ACP 会话未就绪")
        }
        let id = grokRPCID
        grokRPCID += 1
        grokPromptRPCID = String(id)
        try writeJSONRPC([
            "jsonrpc": "2.0",
            "id": id,
            "method": "session/prompt",
            "params": [
                "sessionId": sid,
                "prompt": [["type": "text", "text": text]],
            ],
        ])
    }

    /// 主动要一份会话摘要。
    ///
    /// `_x.ai/recap` 是 JSON-RPC**通知**（没有 `id`），实测远端不回任何应答；正文稍后从
    /// 另一条通知 `_x.ai/session_notification` 回来（见 `GrokACP.parseSessionNotification`）。
    /// 所以这里只负责发出，不等待结果——用 `grokRPC` 会白等一个永远不会到的应答。
    func requestGrokRecap() throws {
        guard agentKind == .grok, isPersistent, processAlive else {
            throw SSHError.notConnected("Grok 会话未运行")
        }
        guard let sid = sessionId, !sid.isEmpty else {
            throw SSHError.notConnected("Grok ACP 会话未就绪")
        }
        try writeJSONRPC([
            "jsonrpc": "2.0",
            "method": "_x.ai/recap",
            "params": ["sessionId": sid],
        ])
    }

    /// 记下这条通知的 eventId；返回 true 表示之前见过，应当丢弃。
    /// 主线程上跑：`parseGrokEvents` 是纯函数，去重需要可变状态，只能挂在主线程。
    @MainActor
    private static func consumeGrokNotificationID(_ id: String) -> Bool {
        var seen = Self.seenRecapNotificationIDs
        let isReplay = Self.consumeGrokNotificationID(id, seen: &seen)
        Self.seenRecapNotificationIDs = seen
        return isReplay
    }

    /// 去重的本体，纯函数，便于单独验证。
    static func consumeGrokNotificationID(_ id: String, seen: inout [String]) -> Bool {
        if seen.contains(id) { return true }
        seen.append(id)
        if seen.count > 32 { seen.removeFirst(seen.count - 32) }
        return false
    }

    private func handleGrokLine(_ line: String, generation: UUID) async {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if !line.hasPrefix("{") && !line.hasPrefix("[") {
                emit(.assistantText(line))
            }
            return
        }

        let method = obj["method"] as? String
        let rpcID = GrokACP.jsonRPCId(obj["id"])

        if let method, let rpcID, Self.grokReverseRequestMethods.contains(method) {
            handleGrokReverseRequest(method: method, id: rpcID, obj: obj)
            return
        }

        if method == nil, let rpcID {
            if let cont = grokPendingRPC.removeValue(forKey: rpcID) {
                if obj["error"] != nil {
                    cont.resume(throwing: SSHError.processFailed(GrokACP.errorMessage(from: obj)))
                } else {
                    cont.resume(returning: obj["result"] as? [String: Any] ?? [:])
                }
                return
            }
            if rpcID == grokPromptRPCID {
                grokPromptRPCID = nil
                if obj["error"] != nil {
                    emit(.error(GrokACP.errorMessage(from: obj)))
                } else {
                    publishGrokOccupancy(GrokACP.occupancyTokens(from: obj))
                    emit(.done)
                }
                return
            }
            return
        }

        let parsed = await Self.parseGrokEvents(obj, raw: line)
        guard self.generation == generation else { return }
        publishContextUsage(from: parsed)
        if parsed.events.isEmpty { return }
        for event in parsed.events {
            emit(event)
        }
    }

    /// Hand the event to the UI in call order.
    ///
    /// `onEvent` hops to the main actor with its own `Task`, so consecutive events would be
    /// serviced in whatever order the executor picks. Assistant text is position-dependent —
    /// reordering it splices the reply — so a pump inside this actor drains the queue in
    /// order instead, keeping the delivery sequence the stream actually had.
    private func emit(_ event: RemoteAgentEvent) {
        pendingEvents.append(event)
        startEventPumpIfIdle()
    }

    private func startEventPumpIfIdle() {
        guard eventPump == nil else { return }
        eventPump = Task { [weak self] in
            // Loop until the queue stays empty: events appended while this task is
            // suspended are picked up by the same pump, so ordering is never broken by a
            // second pump starting.
            while let self, !Task.isCancelled {
                let next = await self.popPendingEvent()
                guard let next else { break }
                await self.deliver(next)
            }
            await self?.finishEventPump()
        }
    }

    private func popPendingEvent() -> RemoteAgentEvent? {
        pendingEvents.isEmpty ? nil : pendingEvents.removeFirst()
    }

    private func finishEventPump() {
        eventPump = nil
        // A producer may have appended after the final empty check.
        if !pendingEvents.isEmpty { startEventPumpIfIdle() }
    }

    private func deliver(_ event: RemoteAgentEvent) async {
        // Awaited, not fire-and-forget: the UI applies the event on the main actor before
        // this returns, so the next event cannot overtake it. Text chunks are appended in
        // arrival order, so an out-of-order apply is what splices the reply.
        await onEvent?(event)
    }

    /// 等已经入队的事件送进界面。调用方必须 `await` 在 actor 上，好把 actor 让给泵；
    /// 自己占着 actor 空等的话，泵永远进不来。
    private func waitForEventPump() async {
        while eventPump != nil || !pendingEvents.isEmpty {
            if let pump = eventPump {
                await pump.value
            } else {
                await Task.yield()
            }
        }
    }

    /// ACP sends its notifications as methods carrying no `id` — `session/update` is one of
    /// them, and treating every non-response method as a reverse request answered it with
    /// "Method not found" and dropped the update. This is the full set of methods Grok asks
    /// the client to answer.
    private static let grokReverseRequestMethods: Set<String> = [
        "session/request_permission",
        "_x.ai/ask_user_question",
        "_x.ai/exit_plan_mode",
    ]

    private func handleGrokReverseRequest(method: String, id: String, obj: [String: Any]) {
        let params = obj["params"] as? [String: Any] ?? [:]
        if GrokACP.isAskUserQuestionMethod(method) {
            let questions = Self.askQuestions(from: params)
            if let questions, !questions.isEmpty {
                emit(.ask(PendingAsk(
                    requestID: id,
                    inputJSON: "{}",
                    questions: questions
                )))
            } else {
                try? writeJSONRPC([
                    "jsonrpc": "2.0",
                    "id": GrokACP.jsonRPCIdWire(id),
                    "result": ["outcome": "cancelled"],
                ])
            }
            return
        }
        if method == "session/request_permission" {
            let options = params["options"] as? [[String: Any]] ?? []
            let optionID = options.first(where: { ($0["kind"] as? String) == "allow_once" })?["optionId"] as? String
                ?? options.first?["optionId"] as? String
                ?? "allow-once"
            try? writeJSONRPC([
                "jsonrpc": "2.0",
                "id": GrokACP.jsonRPCIdWire(id),
                "result": [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": optionID,
                    ],
                ],
            ])
            return
        }
        if GrokACP.isExitPlanModeMethod(method) {
            try? writeJSONRPC([
                "jsonrpc": "2.0",
                "id": GrokACP.jsonRPCIdWire(id),
                "result": ["outcome": "approved"],
            ])
            return
        }
        try? writeJSONRPC([
            "jsonrpc": "2.0",
            "id": GrokACP.jsonRPCIdWire(id),
            "error": [
                "code": -32601,
                "message": "Method not found",
            ],
        ])
    }

    private func publishGrokOccupancy(_ used: Int?) {
        guard let used, let window = contextWindow, window > 0 else { return }
        lastCallTokens = used
        unmeasuredChars = 0
        emit(.contextUsage(used: used, total: window, isEstimate: false))
    }

    /// The CLI's own counts are authoritative. Anything counted between two of its reports is a
    /// projection, marked as such, that the next report replaces — so the ring can move while a
    /// long turn streams without ever inventing a number the CLI would contradict.
    private func publishContextUsage(from parsed: ParsedAgentLine) {
        if parsed.resetsContext {
            lastCallTokens = nil
            provisionalCallTokens = nil
            unmeasuredChars = 0
        }
        if let provisional = parsed.provisionalPromptTokens {
            provisionalCallTokens = provisional
        }
        if parsed.finalizesCall {
            // Prefer the closing figure; where a provider's delta reports only output tokens the
            // opening one stands. Publishing here rather than at the open keeps a partial count
            // off screen — the two differ by the whole cached prefix.
            if let tokens = parsed.callPromptTokens ?? provisionalCallTokens {
                lastCallTokens = max(lastCallTokens ?? 0, tokens)
            }
            provisionalCallTokens = nil
            unmeasuredChars = 0
        } else if parsed.streamedChars > 0 {
            unmeasuredChars += parsed.streamedChars
        }
        if let window = parsed.contextWindow {
            contextWindow = window
        }
        // Both halves are known from the second turn on, so the ring tracks each API call
        // rather than waiting for `result`. The first turn still reports once, at the end.
        guard let window = contextWindow, let measured = lastCallTokens else { return }
        let reported = parsed.finalizesCall || parsed.contextWindow != nil
        guard reported || claimContextPublishSlot() else { return }
        emit(
            .contextUsage(
                used: measured + unmeasuredChars / Self.charsPerToken,
                total: window,
                isEstimate: unmeasuredChars > 0
            )
        )
    }

    /// Rate-limits the projected updates only; a reported figure always goes straight through.
    private func claimContextPublishSlot() -> Bool {
        let now = ContinuousClock.now
        if let last = lastContextPublishAt, now - last < Self.contextPublishInterval {
            return false
        }
        lastContextPublishAt = now
        return true
    }

    /// Lines from one pipe read, drained in order (same reason as stdout).
    ///
    /// A line that arrived but never decoded is a lost frame — report the count once per
    /// batch so a corrupt stream is visible instead of silently short.
    private func handleStderrLines(_ lines: [String], generation: UUID, lost: Int) async {
        for line in lines {
            guard self.generation == generation else { return }
            await handleStderrLine(line)
        }
        guard self.generation == generation else { return }
        if lost > reportedUndecodableLines {
            reportedUndecodableLines = lost
            // 文案要命中 `SessionController.shouldShowSystemMessage` 的关键词白名单（「失败」），
            // 否则这条提示进不了界面。
            emit(.system("远端输出解析失败 \(lost) 行，已丢弃"))
        }
    }

    /// Claude Code 会把模型提示和 hook 失败写到 stderr。用 system 事件保留回合状态。
    private func handleStderrLine(_ line: String) async {
        let cleaned = ANSI.strip(line)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Drop empty / pure decoration / common PS prompt chrome.
        guard !cleaned.isEmpty,
              cleaned != "Line |",
              !cleaned.hasPrefix("~~~~"),
              !cleaned.contains("ssh-cmd-") else { return }
        if agentKind == .claude, startingGeneration == generation, sessionId != nil,
           cleaned.lowercased().hasPrefix("no conversation found with session id:") {
            missingResumeSession = true
            return
        }
        // Grok ACP keeps the process alive across turns. A stderr line must not
        // look like a turn failure — that would clear the ask panel and busy state.
        if agentKind == .grok {
            if AgentNotice.looksLikeNotice(cleaned) {
                emit(.system(cleaned))
            }
            return
        }
        if agentKind == .codex {
            // Codex exec writes its startup summary and token usage to stderr.
            if codexDiagnostics.count == 3 { codexDiagnostics.removeFirst() }
            codexDiagnostics.append(String(cleaned.prefix(400)))
            return
        }
        emit(AgentNotice.looksLikeNotice(cleaned) ? .system(cleaned) : .error(cleaned))
    }

    /// Whether `p` is still the process this bridge tracks. Exits are reported by the pipe
    /// thread, which may arrive after `stop()` has cleared or replaced the reference; only a
    /// still-tracked process may publish the shared exit state (see `handleExit`).
    private func isCurrent(_ p: Process) -> Bool {
        process === p
    }

    private func handleExit(_ exiting: Process) async {
        if agentKind == .codex {
            await stdoutChain.pendingTask()?.value
            await stderrChain.pendingTask()?.value
        }
        guard isCurrent(exiting) else { return }
        process = nil
        remoteRunID = nil
        isRunning = false
        isPersistent = false
        launchedDefaults = nil
        launchedModelID = nil
        launchedEffort = nil
        grokPromptRPCID = nil
        failGrokPending(SSHError.processFailed("远程 Agent 进程已退出"))
        // 启动失败由 start 的调用方处理；恢复失效后重建会话仍属于同一个回合。
        if startingGeneration != generation {
            if agentKind == .codex, exiting.terminationStatus != 0, !codexReportedFailure {
                let message = codexDiagnostics.joined(separator: "\n")
                emit(.error(message.isEmpty ? "Codex 执行失败（状态码 \(exiting.terminationStatus)）" : message))
            } else if !(agentKind == .codex && codexReportedFailure) {
                emit(.done)
            }
        }
        // 单次调用在进程退出后立刻返回。若不等泵把 .done 送到界面，调用方会先清掉
        // isAgentBusy，回合计时却还停在「运行中」。
        await waitForEventPump()
    }

    @MainActor
    static func parseAgentEvents(_ line: String, kind: AgentKind) -> ParsedAgentLine {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ParsedAgentLine()
        }
        switch kind {
        case .claude:
            return parseClaudeEvents(obj, raw: line)
        case .grok:
            return parseGrokEvents(obj, raw: line)
        case .codex:
            return parseCodexEvents(obj, raw: line)
        }
    }

    @MainActor
    static func parseAgentLine(_ line: String, kind: AgentKind) -> RemoteAgentEvent? {
        parseAgentEvents(line, kind: kind).events.first
    }

    private static func parseClaudeEvents(_ obj: [String: Any], raw: String) -> ParsedAgentLine {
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
                return ParsedAgentLine(events: events)
            case "status":
                // `/compact` reports progress/failure here; without this the UI looks silent.
                if obj["status"] as? String == "compacting" {
                    return ParsedAgentLine(events: [.system("正在压缩上下文…")])
                }
                if let compactResult = obj["compact_result"] as? String {
                    if compactResult == "failed" {
                        let err = (obj["compact_error"] as? String) ?? "未知原因"
                        return ParsedAgentLine(events: [.system("压缩失败：\(err)")])
                    }
                    return ParsedAgentLine(events: [.system("上下文已压缩")])
                }
                // Other ticks (`requesting`, …) carry nothing for the UI.
                return ParsedAgentLine(isProtocol: true)
            case "compact_boundary":
                // Successful `/compact` reports here (not via status).
                let pre = (obj["compact_metadata"] as? [String: Any])?["pre_tokens"] as? Int
                return ParsedAgentLine(
                    events: [.system(pre.map { "上下文已压缩（压缩前 \($0) tokens）" } ?? "上下文已压缩")],
                    resetsContext: true
                )
            case "api_retry":
                let attempt = obj["attempt"] as? Int ?? 0
                let max = obj["max_retries"] as? Int ?? 0
                let status = obj["error_status"] as? Int ?? 0
                let err = obj["error"] as? String ?? ""
                return ParsedAgentLine(events: [.system("API 重试 \(attempt)/\(max) status=\(status) \(err)")])
            case "thinking_tokens":
                // Progress ticks from extended thinking; the text itself arrives in `assistant`.
                return ParsedAgentLine(isProtocol: true)
            case "error":
                let msg = (obj["error"] as? String) ?? raw
                return ParsedAgentLine(events: [AgentNotice.looksLikeNotice(msg) ? .system(msg) : .error(msg)])
            default:
                return ParsedAgentLine(events: [.system("system:\(subtype)")])
            }
        case "file-history-snapshot":
            // 文件快照登记行，与 `file-history-delta` 一起构成本条消息的文件回退依据。
            // 实测它们只写进磁盘上的 transcript，不进这条 stdout 流，所以这个分支目前不会
            // 命中；留着是防御——真漏进来时它是协议行，不该当成正文显示。
            return ParsedAgentLine(isProtocol: true)
        case "control_response":
            // Claude can echo host replies on stdout. The tool result arrives in a user frame.
            return ParsedAgentLine(isProtocol: true)
        case "control_request":
            // The host-side prompt surface that `--permission-prompt-tool stdio` turns on:
            // it asks before a tool runs and parks the turn. Only `can_use_tool` concerns us.
            guard let request = obj["request"] as? [String: Any],
                  request["subtype"] as? String == "can_use_tool" else {
                return ParsedAgentLine(isProtocol: true)
            }
            let toolName = request["tool_name"] as? String ?? ""
            let input = request["input"] as? [String: Any]
            return ParsedAgentLine(
                permissionRequest: ParsedPermissionRequest(
                    requestID: obj["request_id"] as? String ?? "",
                    // Re-encoded rather than kept as a dictionary so the parsed line stays
                    // `Sendable`; an answer echoes this straight back to the CLI.
                    inputJSON: input.map { stringify($0) } ?? "{}",
                    questions: toolName == "AskUserQuestion" ? Self.askQuestions(from: input) : nil
                ),
                // Recognized protocol: the line itself is not something to show.
                isProtocol: true
            )
        case "assistant":
            var out: [RemoteAgentEvent] = []
            // A parent id means this line came out of a subagent, not the main loop.
            let parent = Self.parentToolUseID(obj)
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
                        let callID = block["id"] as? String ?? ""
                        let raw = block["input"] as? [String: Any]
                        let input = raw.map { stringify($0) } ?? ""
                        if let parent {
                            out.append(.subagent(.toolStart(toolUseID: parent, toolCallID: callID, name: name, input: input)))
                        } else if let launch = Self.subagentLaunch(name: name, input: raw) {
                            out.append(.subagent(.started(
                                toolUseID: callID,
                                name: launch.name,
                                subagentType: launch.subagentType,
                                prompt: launch.prompt
                            )))
                        } else {
                            out.append(.toolStart(id: callID, name: name, input: input))
                            // 子代理自己的清单不算父会话的进度，所以只在主循环里取。
                            if let todos = Self.todoItems(from: raw) {
                                out.append(.todoList(todos))
                            }
                        }
                    }
                }
                let think = thinkings.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
                let text = texts.joined(separator: "\n")
                if let parent {
                    if !think.isEmpty {
                        out.insert(.subagent(.thinking(toolUseID: parent, text: think)), at: 0)
                    }
                    if !text.isEmpty {
                        out.insert(.subagent(.text(toolUseID: parent, text: text)), at: think.isEmpty ? 0 : 1)
                    }
                } else {
                    if !think.isEmpty {
                        out.insert(.thinking(think), at: 0)
                    }
                    if !text.isEmpty {
                        out.insert(.assistantText(text), at: think.isEmpty ? 0 : 1)
                    }
                }
            } else if let text = obj["text"] as? String {
                if let parent {
                    out.append(.subagent(.text(toolUseID: parent, text: text)))
                } else {
                    out.append(.assistantText(text))
                }
            }
            // This entry's uuid is what a truncating `--resume-session-at` anchors on. Only
            // main-loop entries qualify: subagent lines sit on a different chain.
            return ParsedAgentLine(events: out, entryUUID: parent == nil ? obj["uuid"] as? String : nil)
        case "stream_event":
            // 用量只在这里出现。回答正文仍整段从 `assistant` 来。
            // 思考增量是例外：它们先送到进行中回合的「思考中…」，整段随后再覆盖一次。
            guard let event = obj["event"] as? [String: Any] else {
                return ParsedAgentLine(isProtocol: true)
            }
            // A subagent streams against its own prompt and its own window; folding those
            // numbers into the ring would report the child's context as the parent's.
            if Self.parentToolUseID(obj) != nil || Self.parentToolUseID(event) != nil {
                return ParsedAgentLine(isProtocol: true)
            }
            switch event["type"] as? String ?? "" {
            case "message_start":
                // Partial: the full count only lands once the call closes.
                return ParsedAgentLine(
                    provisionalPromptTokens: Self.promptTokens(from: event),
                    isProtocol: true
                )
            case "message_delta":
                return ParsedAgentLine(
                    callPromptTokens: Self.promptTokens(from: event),
                    finalizesCall: true,
                    isProtocol: true
                )
            case "content_block_start":
                // 新的一段思考开始。增量随后才到，整段还会在 assistant 消息里再来一次。
                let block = event["content_block"] as? [String: Any]
                guard block?["type"] as? String == "thinking" else {
                    return ParsedAgentLine(isProtocol: true)
                }
                return ParsedAgentLine(
                    events: [.thinkingDelta(text: "", reset: true)],
                    isProtocol: true
                )
            case "content_block_delta":
                let delta = event["delta"] as? [String: Any]
                if delta?["type"] as? String == "thinking_delta",
                   let chunk = delta?["thinking"] as? String, !chunk.isEmpty {
                    return ParsedAgentLine(
                        events: [.thinkingDelta(text: chunk, reset: false)],
                        streamedChars: chunk.count,
                        isProtocol: true
                    )
                }
                let chars = ["text", "partial_json"]
                    .compactMap { delta?[$0] as? String }
                    .reduce(0) { $0 + $1.count }
                return ParsedAgentLine(streamedChars: chars, isProtocol: true)
            default:
                // Everything the model streams — answer, thinking, tool arguments — becomes part
                // of the next prompt, so its size is what a projection grows by.
                let delta = event["delta"] as? [String: Any]
                let chars = ["text", "thinking", "partial_json"]
                    .compactMap { delta?[$0] as? String }
                    .reduce(0) { $0 + $1.count }
                return ParsedAgentLine(streamedChars: chars, isProtocol: true)
            }
        case "user":
            // A result for the Task call itself carries no parent and ends the subagent;
            // one carrying a parent is a result *inside* the subagent's own transcript.
            let parent = Self.parentToolUseID(obj)
            if let message = obj["message"] as? [String: Any],
               let content = message["content"] as? [[String: Any]] {
                for block in content {
                    if block["type"] as? String == "tool_result",
                       let contentVal = block["content"] {
                        let split = splitToolResult(contentVal)
                        let output = split.text
                        let callID = block["tool_use_id"] as? String ?? ""
                        let isError = block["is_error"] as? Bool ?? false
                        if let parent {
                            return ParsedAgentLine(events: [
                                .subagent(.toolEnd(
                                    toolUseID: parent,
                                    toolCallID: callID,
                                    output: output,
                                    images: split.images
                                )),
                            ])
                        }
                        return ParsedAgentLine(
                            events: [.toolEnd(
                                id: callID,
                                name: "tool",
                                input: "",
                                output: output,
                                isError: isError,
                                images: split.images
                            )],
                            streamedChars: output.count
                        )
                    }
                }
            }
            return ParsedAgentLine()
        case "result":
            // 自定义模型的 `[claude-code:unrecognized_model]` 有时被塞进 result。
            // 这不是回合结束：CLI 仍会继续跑工具。当成失败会把界面打成「已停止」。
            let resultText = (obj["result"] as? String) ?? ""
            let err = (obj["error"] as? String) ?? ""
            if AgentNotice.looksLikeNotice(err) || AgentNotice.looksLikeNotice(resultText) {
                let notice = AgentNotice.looksLikeNotice(err) ? err : resultText
                return ParsedAgentLine(events: [.system(notice)])
            }
            if let subtype = obj["subtype"] as? String, subtype == "error" {
                return ParsedAgentLine(events: [.error(err.isEmpty ? "agent error" : err)])
            }
            return ParsedAgentLine(events: [.done], contextWindow: contextWindow(from: obj), isProtocol: true)
        default:
            return ParsedAgentLine(events: [.system(raw)])
        }
    }

    /// Model window size, as `result` reports it. The numerator cannot come from `result.usage`:
    /// that sums every API call the turn made, so a turn with tool calls over-reports.
    private static func contextWindow(from result: [String: Any]) -> Int? {
        // Subagents log their own entry; the widest window is the one the conversation runs in.
        guard let modelUsage = result["modelUsage"] as? [String: Any] else { return nil }
        var total = 0
        for entry in modelUsage.values {
            guard let window = (entry as? [String: Any])?["contextWindow"] as? Int else { continue }
            total = max(total, window)
        }
        return total > 0 ? total : nil
    }

    /// The Task call this line belongs to, when it came out of a subagent rather than the
    /// main loop. Claude tags every forwarded subagent message this way.
    private static func parentToolUseID(_ obj: [String: Any]) -> String? {
        guard let id = obj["parent_tool_use_id"] as? String, !id.isEmpty else { return nil }
        return id
    }

    /// A Task call spawns a subagent: its input carries a `subagent_type` and a `prompt`.
    /// The tool is named `Task` (other builds may spell it `Agent`), so the input is what
    /// actually identifies it. Returns the label to show on the inline card.
    private static func subagentLaunch(
        name: String,
        input: [String: Any]?
    ) -> (name: String, subagentType: String, prompt: String)? {
        guard let input else { return nil }
        let subagentType = (input["subagent_type"] as? String) ?? ""
        guard name == "Task" || name == "Agent" || !subagentType.isEmpty else { return nil }
        let description = (input["description"] as? String) ?? ""
        let prompt = (input["prompt"] as? String) ?? ""
        let label = !description.isEmpty ? description : (subagentType.isEmpty ? name : subagentType)
        return (label, subagentType, prompt)
    }

    /// `AskUserQuestion` / Grok `ask_user_question` 的入参：要问用户的每个问题及其选项。
    /// 认不出 `questions` 就返回 nil——这种请求没有可画的东西，让调用方按普通工具处理。
    private static func askQuestions(from input: [String: Any]?) -> [AgentAskQuestion]? {
        guard let entries = input?["questions"] as? [[String: Any]] else { return nil }
        let questions = entries.compactMap { entry -> AgentAskQuestion? in
            guard let text = entry["question"] as? String, !text.isEmpty else { return nil }
            let options = (entry["options"] as? [[String: Any]] ?? []).compactMap {
                option -> AgentAskOption? in
                guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                return AgentAskOption(
                    label: label,
                    description: option["description"] as? String ?? ""
                )
            }
            let multi = (entry["multiSelect"] as? Bool)
                ?? (entry["multi_select"] as? Bool)
                ?? false
            return AgentAskQuestion(
                question: text,
                header: entry["header"] as? String ?? "",
                multiSelect: multi,
                options: options
            )
        }
        return questions.isEmpty ? nil : questions
    }

    /// `TodoWrite` 的入参带整份清单，所以每次下发都整体替换。认不出 `todos` 就返回 nil
    /// （别的工具、或格式变了的 Claude 版本），界面按「没有任务列表」处理。
    private static func todoItems(from input: [String: Any]?) -> [TodoItem]? {
        guard let entries = input?["todos"] as? [[String: Any]] else { return nil }
        return entries.compactMap { entry in
            guard let content = entry["content"] as? String,
                  let raw = entry["status"] as? String,
                  let status = TodoStatus(rawValue: raw) else { return nil }
            return TodoItem(content: content, status: status)
        }
    }

    /// Prompt size carried by one streaming event, or nil when it carries none. `message_start`
    /// opens an API call and `message_delta` closes it; either may hold the counters, and a
    /// delta that reports only output tokens leaves the last measurement standing.
    ///
    /// The three input counters are disjoint, so their sum is the whole prompt. Output is left
    /// out, matching how Claude Code's status line computes its percentage.
    private static func promptTokens(from event: [String: Any]) -> Int? {
        let usage = (event["usage"] as? [String: Any])
            ?? ((event["message"] as? [String: Any])?["usage"] as? [String: Any])
        guard let usage else { return nil }
        let total = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
            .compactMap { usage[$0] as? Int }
            .reduce(0, +)
        return total > 0 ? total : nil
    }

    @MainActor
    private static func parseGrokEvents(_ obj: [String: Any], raw: String) -> ParsedAgentLine {
        if let method = obj["method"] as? String {
            if method == "session/update" || method.hasSuffix("session/update") {
                return GrokACP.parseSessionUpdate(obj)
            }
            // recap 走的是 `_x.ai/session_notification`，**不以 session/update 结尾**，
            // 只靠上面那个后缀判断会把它当协议噪声丢掉。
            if let recap = GrokACP.parseSessionNotification(obj) {
                let id = GrokACP.notificationEventID(obj)
                if let id, Self.consumeGrokNotificationID(id) {
                    return ParsedAgentLine(isProtocol: true)
                }
                return recap
            }
            return ParsedAgentLine(isProtocol: true)
        }
        if obj["jsonrpc"] != nil {
            return ParsedAgentLine(isProtocol: true)
        }

        // Headless streaming-json: one typed event per line (`grok --single` fallback).
        let type = obj["type"] as? String ?? ""
        switch type {
        case "text":
            if let data = obj["data"] as? String {
                return ParsedAgentLine(events: [.assistantText(data)], streamedChars: data.count)
            }
            return ParsedAgentLine(isProtocol: true)
        case "tool_call":
            let name = (obj["title"] as? String) ?? (obj["toolName"] as? String) ?? "tool"
            let input = obj["rawInput"].map { stringifyAny($0) } ?? ""
            let id = (obj["toolCallId"] as? String) ?? ""
            return ParsedAgentLine(events: [.toolStart(id: id, name: name, input: input)])
        case "tool_call_update":
            guard let status = obj["status"] as? String, status == "completed" || status == "failed" else {
                return ParsedAgentLine(isProtocol: true)
            }
            let output = obj["rawOutput"].map { stringifyAny($0) } ?? ""
            let id = (obj["toolCallId"] as? String) ?? ""
            return ParsedAgentLine(
                events: [.toolEnd(id: id, name: "tool", input: "", output: output, isError: status == "failed", images: [])],
                streamedChars: output.count
            )
        case "available_commands", "usage", "end", "reasoning", "thinking", "thought":
            return ParsedAgentLine(isProtocol: true)
        case "":
            break
        default:
            return ParsedAgentLine(isProtocol: true)
        }

        if let text = obj["text"] as? String {
            return ParsedAgentLine(events: [.assistantText(text)], streamedChars: text.count)
        }
        if let message = obj["message"] as? String {
            return ParsedAgentLine(events: [.assistantText(message)], streamedChars: message.count)
        }
        return ParsedAgentLine(events: [.system(raw)])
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

    /// `codex exec --json` writes one thread event per line. Tool activity is an item,
    /// not a top-level `text` field, so the generic parser never saw it.
    /// https://learn.chatgpt.com/docs/non-interactive-mode
    private static func parseCodexEvents(_ obj: [String: Any], raw: String) -> ParsedAgentLine {
        let type = obj["type"] as? String ?? ""
        switch type {
        case "thread.started", "turn.started":
            return ParsedAgentLine(isProtocol: true)
        case "turn.completed":
            return ParsedAgentLine(events: [.done], isProtocol: true)
        case "turn.failed":
            let message = ((obj["error"] as? [String: Any])?["message"] as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "Codex 执行失败"
            return ParsedAgentLine(events: [.error(message)])
        case "error":
            let message = obj["message"] as? String ?? raw
            // Transient reconnect notices are not the end of the turn.
            if message.range(of: "reconnecting", options: .caseInsensitive) != nil {
                return ParsedAgentLine(events: [.system(message)])
            }
            return ParsedAgentLine(events: [.error(message)])
        case "item.started", "item.updated", "item.completed":
            return parseCodexItem(obj, phase: type)
        case "":
            if let text = obj["text"] as? String {
                return ParsedAgentLine(events: [.assistantText(text)], streamedChars: text.count)
            }
            if let message = obj["message"] as? String {
                return ParsedAgentLine(events: [.assistantText(message)], streamedChars: message.count)
            }
            return ParsedAgentLine()
        default:
            return ParsedAgentLine(isProtocol: true)
        }
    }

    private static func parseCodexItem(_ obj: [String: Any], phase: String) -> ParsedAgentLine {
        guard let item = obj["item"] as? [String: Any] else {
            return ParsedAgentLine(isProtocol: true)
        }
        let id = item["id"] as? String ?? ""
        let kind = (item["type"] as? String) ?? (item["item_type"] as? String) ?? ""
        switch kind {
        case "agent_message", "assistant_message":
            guard phase == "item.completed",
                  let text = item["text"] as? String,
                  !text.isEmpty else {
                return ParsedAgentLine(isProtocol: true)
            }
            return ParsedAgentLine(events: [.assistantText(text)], streamedChars: text.count)
        case "reasoning":
            guard phase == "item.completed",
                  let text = item["text"] as? String,
                  !text.isEmpty else {
                return ParsedAgentLine(isProtocol: true)
            }
            return ParsedAgentLine(events: [.thinking(text)], streamedChars: text.count)
        case "command_execution":
            return codexCommandEvents(item, id: id, phase: phase)
        case "file_change":
            return codexFileChangeEvents(item, id: id, phase: phase)
        case "mcp_tool_call":
            return codexMCPEvents(item, id: id, phase: phase)
        case "web_search":
            return codexWebSearchEvents(item, id: id, phase: phase)
        case "todo_list":
            return ParsedAgentLine(events: [.todoList(codexTodos(item))])
        case "collab_tool_call":
            return codexCollabEvents(item, id: id, phase: phase)
        case "error":
            let message = item["message"] as? String ?? ""
            guard !message.isEmpty else { return ParsedAgentLine(isProtocol: true) }
            return ParsedAgentLine(events: [.system(message)])
        default:
            return ParsedAgentLine(isProtocol: true)
        }
    }

    private static func codexCommandEvents(_ item: [String: Any], id: String, phase: String) -> ParsedAgentLine {
        let command = item["command"] as? String ?? ""
        let input = codexJSON(["command": command])
        if phase == "item.completed" {
            let output = item["aggregated_output"] as? String ?? ""
            let status = item["status"] as? String ?? ""
            let exitCode = codexInt(item["exit_code"])
            let failed = status == "failed" || status == "declined" || (exitCode ?? 0) != 0
            return ParsedAgentLine(
                events: [
                    .toolStart(id: id, name: "shell", input: input),
                    .toolEnd(id: id, name: "shell", input: input, output: output, isError: failed, images: []),
                ],
                streamedChars: output.count
            )
        }
        guard phase == "item.started" else { return ParsedAgentLine(isProtocol: true) }
        return ParsedAgentLine(events: [.toolStart(id: id, name: "shell", input: input)])
    }

    private static func codexFileChangeEvents(_ item: [String: Any], id: String, phase: String) -> ParsedAgentLine {
        let changes = item["changes"] as? [[String: Any]] ?? []
        let lines = changes.compactMap { change -> String? in
            guard let path = change["path"] as? String, !path.isEmpty else { return nil }
            let kind = change["kind"] as? String ?? "update"
            return "\(kind) \(path)"
        }
        let summary = lines.joined(separator: "\n")
        let input: String
        if lines.count == 1, let path = changes.first?["path"] as? String {
            input = codexJSON(["file_path": path])
        } else {
            input = summary
        }
        let status = item["status"] as? String ?? ""
        let failed = status == "failed"
        if phase == "item.completed" {
            return ParsedAgentLine(events: [
                .toolStart(id: id, name: "apply_patch", input: input),
                .toolEnd(id: id, name: "apply_patch", input: input, output: summary, isError: failed, images: []),
            ])
        }
        guard phase == "item.started" else { return ParsedAgentLine(isProtocol: true) }
        return ParsedAgentLine(events: [.toolStart(id: id, name: "apply_patch", input: input)])
    }

    private static func codexMCPEvents(_ item: [String: Any], id: String, phase: String) -> ParsedAgentLine {
        let server = item["server"] as? String ?? ""
        let tool = item["tool"] as? String ?? "tool"
        let name = server.isEmpty ? tool : "\(server)/\(tool)"
        let arguments: String
        if let value = item["arguments"], !(value is NSNull) {
            arguments = stringifyAny(value)
        } else {
            arguments = ""
        }
        if phase == "item.completed" {
            let failed = (item["status"] as? String) == "failed"
            let error = (item["error"] as? [String: Any])?["message"] as? String ?? ""
            let result = codexMCPResultText(item["result"] as? [String: Any])
            let output = failed && !error.isEmpty ? error : result
            return ParsedAgentLine(
                events: [
                    .toolStart(id: id, name: name, input: arguments),
                    .toolEnd(id: id, name: name, input: arguments, output: output, isError: failed, images: []),
                ],
                streamedChars: output.count
            )
        }
        guard phase == "item.started" else { return ParsedAgentLine(isProtocol: true) }
        return ParsedAgentLine(events: [.toolStart(id: id, name: name, input: arguments)])
    }

    private static func codexWebSearchEvents(_ item: [String: Any], id: String, phase: String) -> ParsedAgentLine {
        let query = item["query"] as? String ?? ""
        let input = codexJSON(["query": query])
        if phase == "item.completed" {
            return ParsedAgentLine(events: [
                .toolStart(id: id, name: "websearch", input: input),
                .toolEnd(id: id, name: "websearch", input: input, output: "", isError: false, images: []),
            ])
        }
        guard phase == "item.started" else { return ParsedAgentLine(isProtocol: true) }
        return ParsedAgentLine(events: [.toolStart(id: id, name: "websearch", input: input)])
    }

    private static func codexCollabEvents(_ item: [String: Any], id: String, phase: String) -> ParsedAgentLine {
        let tool = item["tool"] as? String ?? "collab"
        let prompt = item["prompt"] as? String ?? ""
        let failed = (item["status"] as? String) == "failed"
        if phase == "item.completed" {
            return ParsedAgentLine(events: [
                .toolStart(id: id, name: tool, input: prompt),
                .toolEnd(id: id, name: tool, input: prompt, output: "", isError: failed, images: []),
            ])
        }
        guard phase == "item.started" else { return ParsedAgentLine(isProtocol: true) }
        return ParsedAgentLine(events: [.toolStart(id: id, name: tool, input: prompt)])
    }

    private static func codexTodos(_ item: [String: Any]) -> [TodoItem] {
        (item["items"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let text = entry["text"] as? String, !text.isEmpty else { return nil }
            let completed = entry["completed"] as? Bool ?? false
            return TodoItem(content: text, status: completed ? .completed : .pending)
        }
    }

    private static func codexMCPResultText(_ result: [String: Any]?) -> String {
        guard let result else { return "" }
        if let content = result["content"] as? [[String: Any]] {
            let texts = content.compactMap { $0["text"] as? String }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        if let structured = result["structured_content"] {
            return stringifyAny(structured)
        }
        return ""
    }

    private static func codexJSON(_ fields: [String: String]) -> String {
        guard JSONSerialization.isValidJSONObject(fields),
              let data = try? JSONSerialization.data(
                withJSONObject: fields,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let text = String(data: data, encoding: .utf8) else {
            return fields.values.joined(separator: "\n")
        }
        return text
    }

    private static func codexInt(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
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

    /// Split a tool result into its text half and any image blocks. A `Read` on an image
    /// file hands back an image payload, which used to fall through to the `stringify`
    /// branch and dump the whole base64 body into the transcript.
    ///
    /// A plain string is re-read as JSON when it looks like one: transcripts written by an
    /// older build stored the stringified payload, and this recovers those images too.
    private static func splitToolResult(_ value: Any) -> (text: String, images: [AttachedImage]) {
        if let s = value as? String {
            if let block = ImagePayload.jsonObject(s), let image = ImagePayload.image(from: block) {
                return ("", [image])
            }
            return (s, [])
        }
        if let arr = value as? [[String: Any]] {
            var texts: [String] = []
            var images: [AttachedImage] = []
            for block in arr {
                if let image = ImagePayload.image(from: block) {
                    images.append(image)
                    continue
                }
                if let t = block["text"] as? String {
                    texts.append(t)
                    continue
                }
                texts.append(stringify(block))
            }
            return (texts.joined(separator: "\n"), images)
        }
        if let dict = value as? [String: Any] {
            if let image = ImagePayload.image(from: dict) { return ("", [image]) }
            return (stringify(dict), [])
        }
        return ("\(value)", [])
    }

    private static func stringifyToolResult(_ value: Any) -> String {
        splitToolResult(value).text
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

/// One parsed stdout line. Carries the events to publish plus the context numbers that only
/// this line knows, so the parsers stay pure and the bridge owns the running state.
struct ParsedAgentLine {
    var events: [RemoteAgentEvent] = []
    /// A `can_use_tool` request the CLI is parked on, when this line carries one.
    var permissionRequest: ParsedPermissionRequest?
    /// The transcript entry uuid this line represents, when the line carries one. Only claude
    /// sends these, and only they can serve as a `--resume-session-at` anchor.
    var entryUUID: String?
    /// Prompt size from `message_start` — partial, held until the call closes.
    var provisionalPromptTokens: Int?
    /// Prompt size from `message_delta`, the figure that closes an API call.
    var callPromptTokens: Int?
    /// This line ends an API call, so its prompt count is final and publishable.
    var finalizesCall = false
    /// Model window size, from Claude's `result`.
    var contextWindow: Int?
    /// `/compact` shrank the conversation, so the running baseline no longer applies.
    var resetsContext = false
    /// Characters this line added to the conversation, which the next prompt will carry.
    var streamedChars = 0
    /// The line is recognized protocol, so an empty `events` is not unparsed noise.
    var isProtocol = false
}

/// A `can_use_tool` control request: the CLI is waiting for the host to allow or deny a tool
/// before the turn can move on. Only `AskUserQuestion` can be put to the user here; everything
/// else is allowed on the spot.
struct ParsedPermissionRequest: Sendable {
    var requestID: String
    /// The call's `input`, re-encoded so an answer can echo it back.
    var inputJSON: String
    /// The questions to ask, or nil when this is not an `AskUserQuestion` request.
    var questions: [AgentAskQuestion]?
}

/// Serialises batches of lines in the order they were produced.
///
/// A pipe's `readabilityHandler` runs on its own thread, and spawning a `Task` per read
/// lets the executor order them arbitrarily. Each batch is instead chained onto the
/// previous batch's completion, so sequence is structural rather than scheduled.
private final class LineChain: @unchecked Sendable {
    typealias Handler = @Sendable ([String]) async -> Void

    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    func append(_ lines: [String], handler: @escaping Handler) {
        lock.lock()
        let previous = tail
        let next = Task {
            await previous?.value
            await handler(lines)
        }
        tail = next
        lock.unlock()
    }

    func reset() {
        lock.lock()
        tail = nil
        lock.unlock()
    }

    func pendingTask() -> Task<Void, Never>? {
        lock.withLock { tail }
    }
}

/// Thread-safe line accumulator for process pipes.
///
/// Splits on newline only, so a multi-byte character straddling two pipe reads stays in
/// the buffer and is decoded whole — it is never cut in the middle.
private final class LineSplitter: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()
    /// Lines that arrived but could not be decoded as UTF-8. Counted rather than dropped
    /// silently: a malformed line in an ACP stream is a lost protocol frame, and losing
    /// one is invisible in the transcript otherwise.
    private(set) var undecodableLines = 0

    func reset() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        undecodableLines = 0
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
            guard let line = String(data: lineData, encoding: .utf8) else {
                undecodableLines += 1
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                lines.append(trimmed)
            }
        }
        return lines
    }
}
