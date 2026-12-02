import Foundation

struct ProjectItem: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var hostID: UUID
    var name: String
    /// Remote project root (absolute or ~ path)
    var remotePath: String
    var createdAt: Date = Date()
}

struct ConversationItem: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var hostID: UUID
    var projectID: UUID
    var title: String
    var agentKind: AgentKind
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var modelID: String? = nil
    /// 旧目录里的模型 ID。无法直接迁移时保留，直到用户重新选择。
    var magpieModelID: String? = nil
    var thinkingEffort: ThinkingEffort? = nil
    var permissionMode: AgentPermissionMode? = nil

    var effectivePermissionMode: AgentPermissionMode { permissionMode ?? .fullAccess }

    /// Lightweight chat persistence (no tools binary payloads beyond text)
    var messages: [StoredChatMessage] = []
    /// Remote Claude Code session id for `--resume` after process/app restart.
    var claudeSessionID: String? = nil
    /// Remote Grok ACP session id, reattached with `session/resume` on restart. Optional for
    /// the same reason as `subagents`: old `tree.json` has no such key.
    var grokSessionID: String? = nil
    /// Task-tool subagents run in this conversation, each with its own transcript.
    /// Optional on purpose: a synthesized `init(from:)` ignores property defaults, so a
    /// non-optional field would fail the whole `tree.json` decode for every file written
    /// before subagents existed.
    var subagents: [StoredSubagentRun]? = nil
    /// Grok 最近一次会话摘要。落盘是有意的：它存在的意义就是「隔一段时间回来还能想起
    /// 上下文」，不跨会话保存就失去了一半价值。可选，理由同 `subagents`。
    var recap: String? = nil
    var recapUpdatedAt: Date? = nil
    /// 分叉来源。可选：合成 `init(from:)` 会忽略默认值，非可选字段会让旧 `tree.json` 解不开。
    var forkParentID: UUID? = nil
    /// 方案 A：本地记录已经复制，远端会话要等第一条消息才绑定。`nil` / `false` 都表示不用再分叉。
    var forkPending: Bool? = nil
    var forkRemoteBinding: ForkRemoteBinding? = nil
    /// 父会话的 claude / grok id，在分叉执行时使用。父对话之后继续聊不会换这个 id。
    var forkSourceSessionID: String? = nil
    /// Claude `--session-id`。调用方生成，避免从 `system/init` 再抓一次。
    var forkChildSessionID: String? = nil
    /// Claude `--resume-session-at`。nil 表示分叉整段会话。
    var forkResumeAnchor: String? = nil
    /// 分叉说明，含共享工作目录和做不到的地方。界面直接显示。
    var forkNote: String? = nil

    mutating func migrateModelSelection() {
        guard let legacyID = magpieModelID else { return }
        if modelID != nil {
            magpieModelID = nil
            return
        }
        let prefix = "magpie/"
        let id = legacyID.hasPrefix(prefix) ? String(legacyID.dropFirst(prefix.count)) : legacyID
        guard AgentKind.isValidModelID(id) else { return }
        switch agentKind {
        case .claude:
            guard AgentKind.claudeModelAliases.contains(id) || id.hasPrefix("claude-") else { return }
        case .grok:
            guard id.hasPrefix("grok-"), !id.contains("/") else { return }
        case .codex:
            guard !id.contains("/"),
                  id.hasPrefix("gpt-") || id.range(of: #"^o[0-9]"#, options: .regularExpression) != nil else { return }
        }
        modelID = agentKind == .claude && id == "default" ? nil : id
        magpieModelID = nil
    }
}

struct StoredToolCall: Codable, Hashable, Sendable {
    var name: String = ""
    var input: String = ""
    var output: String = ""
    /// Image count only — raw bytes are intentionally not written to tree.json.
    var imageCount: Int = 0

    init(name: String = "", input: String = "", output: String = "", imageCount: Int = 0) {
        self.name = name
        self.input = input
        self.output = output
        self.imageCount = imageCount
    }

    /// Hand-written so `imageCount` stays a plain Int for callers while tree.json written
    /// before the field existed still decodes — a synthesized init would demand the key.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        input = try c.decodeIfPresent(String.self, forKey: .input) ?? ""
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        imageCount = try c.decodeIfPresent(Int.self, forKey: .imageCount) ?? 0
    }
}

struct StoredChatMessage: Codable, Hashable, Sendable {
    var role: ChatRole
    var text: String
    var thinking: String = ""
    var isError: Bool = false
    var isTip: Bool = false
    /// Optional for the same reason as `ConversationItem.subagents`: a synthesized
    /// `init(from:)` ignores defaults, so a non-optional field would break every
    /// `tree.json` written before notices existed.
    var isNotice: Bool? = nil
    /// Grok 会话摘要行；`recapUpdatedAt` 是它随身带的生成时刻。
    var isRecap: Bool? = nil
    var recapUpdatedAt: Date? = nil
    /// Legacy single-tool fields; kept so old tree.json still decodes.
    var toolName: String = ""
    var toolInput: String = ""
    var toolOutput: String = ""
    var toolCalls: [StoredToolCall] = []
    /// Image count only — raw bytes are intentionally not written to tree.json.
    var imageCount: Int = 0
    /// Set on inline subagent card rows; the transcript itself is stored under
    /// `ConversationItem.subagents`.
    var subagent: StoredSubagentCard? = nil
    /// 「已处理 Ns」的起止时刻。可选，理由同 `isNotice`：老 `tree.json` 没有这两个键。
    var turnStartedAt: Date? = nil
    var turnFinishedAt: Date? = nil
    /// 消息落地的时刻，界面据此显示用户消息下方的时间。可选，理由同 `isNotice`：老
    /// `tree.json` 没有这个键，解出来是 nil，界面就不显示时间，而不是拿重开对话的时刻冒充。
    var createdAt: Date? = nil
    /// Claude 用户消息的 uuid，`--rewind-files` 的锚点。可选，理由同 `isNotice`。
    var claudeUserMessageID: String? = nil
    /// 对话回退锚点（这条消息之前最后一条 entry 的 uuid），配 `--resume-session-at` 用。
    var claudeRewindAnchor: String? = nil

    init(from message: ChatMessage) {
        self.role = message.role
        self.text = message.text
        self.thinking = message.thinking
        self.isError = message.isError
        self.isTip = message.isTip
        self.isNotice = message.isNotice
        self.isRecap = message.isRecap
        self.recapUpdatedAt = message.recapUpdatedAt
        self.turnStartedAt = message.turnStartedAt
        self.turnFinishedAt = message.turnFinishedAt
        self.createdAt = message.createdAt
        self.claudeUserMessageID = message.claudeUserMessageID
        self.claudeRewindAnchor = message.claudeRewindAnchor
        self.imageCount = message.images.count + message.imagePlaceholderCount
        self.subagent = message.subagent.map(StoredSubagentCard.init(from:))
        self.toolCalls = message.toolCalls.map {
            StoredToolCall(
                name: $0.name,
                input: $0.input,
                output: $0.output,
                imageCount: $0.outputImages.count + $0.outputImagePlaceholderCount
            )
        }
        if let tool = message.toolCalls.first {
            self.toolName = tool.name
            self.toolInput = tool.input
            self.toolOutput = tool.output
        }
    }

    func asChatMessage() -> ChatMessage {
        var msg = ChatMessage(role: role, text: text, thinking: thinking, isError: isError)
        msg.isTip = isTip
        msg.isNotice = isNotice
        msg.isRecap = isRecap
        msg.recapUpdatedAt = recapUpdatedAt
        msg.turnStartedAt = turnStartedAt
        msg.turnFinishedAt = turnFinishedAt
        msg.claudeUserMessageID = claudeUserMessageID
        msg.claudeRewindAnchor = claudeRewindAnchor
        // 老记录没有落盘时间：留 nil，界面不显示时间，也不拿读盘时刻顶替。
        msg.createdAt = createdAt ?? Date()
        // 归一化早于本字段写下的记录：当时这类提示被当成了 error。
        if AgentNotice.looksLikeNotice(text) {
            msg.isNotice = true
            msg.isError = false
        }
        msg.imagePlaceholderCount = imageCount
        msg.subagent = subagent?.asSubagentCard()
        if !toolCalls.isEmpty {
            msg.toolCalls = toolCalls.map {
                var record = ToolCallRecord(
                    name: $0.name,
                    input: $0.input,
                    output: Self.stripUnreadableImagePayload($0.output),
                    isRunning: false
                )
                record.outputImagePlaceholderCount = $0.imageCount
                return record
            }
        } else if !toolName.isEmpty {
            msg.toolCalls = [
                ToolCallRecord(name: toolName, input: toolInput, output: toolOutput, isRunning: false),
            ]
        }
        return msg
    }

    /// Transcripts written before images were parsed stored the image payload as text, and
    /// the 4000-character cap kept only a few KB of it — too little to decode, so the tool
    /// row would otherwise open onto a wall of base64. The payload is replaced by a note
    /// saying why it is gone; nothing readable is lost, since the rest was never stored.
    static func stripUnreadableImagePayload(_ output: String) -> String {
        guard output.contains("iVBORw0") else { return output }
        return "（图片数据在旧版本中被截断，已无法恢复）"
    }
}

/// Persisted form of an inline subagent card row.
struct StoredSubagentCard: Codable, Hashable, Sendable {
    var runID: UUID
    var name: String
    var status: SubagentStatus

    init(runID: UUID, name: String, status: SubagentStatus) {
        self.runID = runID
        self.name = name
        self.status = status
    }

    init(from card: SubagentCard) {
        self.init(runID: card.runID, name: card.name, status: card.status)
    }

    func asSubagentCard() -> SubagentCard {
        SubagentCard(runID: runID, name: name, status: status)
    }
}

/// Persisted form of one Task-tool subagent, transcript included.
struct StoredSubagentRun: Codable, Hashable, Sendable {
    var id: UUID
    var toolUseID: String
    var name: String
    var subagentType: String
    var prompt: String
    var status: SubagentStatus
    var startedAt: Date
    var finishedAt: Date?
    var messages: [StoredChatMessage]

    init(from run: SubagentRun) {
        self.id = run.id
        self.toolUseID = run.toolUseID
        self.name = run.name
        self.subagentType = run.subagentType
        self.prompt = run.prompt
        self.status = run.status
        self.startedAt = run.startedAt
        self.finishedAt = run.finishedAt
        self.messages = run.messages.map { StoredChatMessage(from: $0) }
    }

    func asSubagentRun() -> SubagentRun {
        var run = SubagentRun(
            id: id,
            toolUseID: toolUseID,
            name: name,
            subagentType: subagentType,
            prompt: prompt,
            status: status
        )
        run.startedAt = startedAt
        run.finishedAt = finishedAt
        // Subagent transcripts are always finished once restored; nothing is streaming.
        run.messages = ChatMessage.closingInterruptedTurns(messages.map { $0.asChatMessage() })
        return run
    }
}
