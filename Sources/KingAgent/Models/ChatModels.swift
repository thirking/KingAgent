import Foundation

/// Claude Code 的模型和 hook 诊断，可能在回合仍运行时出现。
/// 自定义网关模型会打出 `[claude-code:unrecognized_model]`，CLI 不会因此退出。
enum AgentNotice {
    static func looksLikeNotice(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[claude-code:") { return true }
        // A short ASCII log tag such as "Error: ", not a sentence that quotes the diagnostic.
        if let marker = trimmed.range(of: "[claude-code:") {
            let prefix = trimmed[..<marker.lowerBound]
            if !prefix.isEmpty,
               prefix.count <= 16,
               prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == ":" || $0 == " " || $0 == "\t") }) {
                return true
            }
        }
        return trimmed.range(of: #"^[A-Z][A-Za-z]+ hook \[.+\] failed:"#, options: .regularExpression) != nil
    }
}

enum ChatRole: String, Codable, Sendable {
    case user
    case assistant
    case system
    case tool
    /// Inline subagent card. The transcript itself lives in the `SubagentRun` it points at.
    case subagent
}

enum AgentPermissionMode: String, CaseIterable, Sendable, Codable {
    case supervised
    case autoAcceptEdits = "auto-accept-edits"
    case fullAccess = "full-access"

    /// 旧 `tree.json` 里的「自动」并入「自动接受编辑」。
    /// 缺字段仍是 nil，由 `effectivePermissionMode` 当成完全访问。
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case Self.supervised.rawValue:
            self = .supervised
        case Self.autoAcceptEdits.rawValue, "auto":
            self = .autoAcceptEdits
        case Self.fullAccess.rawValue:
            self = .fullAccess
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "未知权限档位 \(raw)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var title: String {
        switch self {
        case .supervised: "监督"
        case .autoAcceptEdits: "自动接受编辑"
        case .fullAccess: "完全访问"
        }
    }

    var explanation: String {
        switch self {
        case .supervised: "命令和文件修改需要时由你审批。"
        case .autoAcceptEdits: "自动批准文件编辑，命令和其他操作仍可能需要审批。"
        case .fullAccess: "命令和文件编辑无需逐次审批。"
        }
    }
}

enum ThinkingEffort: String, Codable, Hashable, Sendable {
    case none, minimal, low, medium, high, xhigh, max, ultra, persistent

    var title: String {
        switch self {
        case .none: return "关闭"
        case .minimal: return "最低"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .xhigh: return "极高"
        case .max: return "最高"
        case .ultra: return "超高"
        case .persistent: return "持续"
        }
    }

    func isSupported(by agent: AgentKind) -> Bool {
        switch (agent, self) {
        case (.claude, .none), (.claude, .minimal), (.claude, .ultra), (.claude, .persistent),
             (.grok, .ultra), (.grok, .persistent):
            return false
        default:
            return true
        }
    }
}

struct ToolCallRecord: Identifiable, Hashable, Sendable {
    var id = UUID()
    /// Claude's `tool_use` id, so a `tool_result` lands on the call that issued it
    /// instead of the most recently opened one. Empty for providers that send no id.
    var toolUseID: String = ""
    var name: String
    var input: String
    var output: String
    var isRunning: Bool
    /// Row title and expanded input body, derived from `input` once at init.
    /// Views must read these — parsing JSON in `body` re-parses every tool on each expand.
    var displayTitle: String
    var inputBlockText: String
    /// Images a tool handed back — today only a `Read` on an image file produces these.
    /// Bytes stay in memory: like user attachments they are not written to `tree.json`.
    var outputImages: [AttachedImage] = []
    /// Restored-from-disk count when `outputImages` is empty (bytes not persisted),
    /// so a reloaded conversation says the images existed instead of dropping them silently.
    var outputImagePlaceholderCount: Int = 0

    init(
        id: UUID = UUID(),
        toolUseID: String = "",
        name: String,
        input: String,
        output: String = "",
        isRunning: Bool,
        outputImages: [AttachedImage] = []
    ) {
        self.id = id
        self.toolUseID = toolUseID
        self.name = name
        self.input = input
        self.output = output
        self.isRunning = isRunning
        self.outputImages = outputImages
        let derived = Self.deriveDisplay(name: name, input: input)
        self.displayTitle = derived.title
        self.inputBlockText = derived.inputBlock
    }

    /// One JSON parse for both display strings. `pathHint` used to re-parse per key.
    private static func deriveDisplay(name: String, input: String) -> (title: String, inputBlock: String) {
        guard !input.isEmpty else {
            return (title: categoryTitle(name: name, hint: nil), inputBlock: "")
        }
        let object = (try? JSONSerialization.jsonObject(with: Data(input.utf8))) as? [String: Any]
        let description = (object?["description"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        var hint: String?
        if let object {
            // `target_file` is Grok's spelling; Claude Code uses `file_path`.
            for key in ["command", "cmd", "file_path", "filePath", "target_file", "path", "notebook_path", "pattern", "query", "glob"] {
                guard let value = object[key] as? String else { continue }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    hint = trimmed
                    break
                }
            }
        }
        var blockLines: [String] = []
        if let description { blockLines.append("# \(description)") }
        blockLines.append(hint ?? input)
        return (
            title: description ?? categoryTitle(name: name, hint: hint),
            inputBlock: blockLines.joined(separator: "\n")
        )
    }

    private static func categoryTitle(name: String, hint: String?) -> String {
        switch name.lowercased() {
        // `read_file` is what the Grok ACP path reports.
        case "read", "view", "ls", "read_file":
            // A read is about one file: the last path component reads better than a
            // truncated path, and the block that repeated the path is dropped anyway.
            return hint.map { "读取 \(lastPathComponent(of: $0))" } ?? "读取"
        case "glob", "grep", "search", "websearch":
            return shortHint(hint).map { "搜索 \($0)" } ?? "搜索"
        case "edit", "write", "multiedit", "notebookedit", "apply_patch", "patch":
            return shortHint(hint).map { "编辑 \($0)" } ?? "编辑"
        case "bash", "shell", "execute", "run", "terminal", "powershell":
            return shortHint(hint).map { "运行 \($0)" } ?? "运行命令"
        default:
            return shortHint(hint).map { "\(name) \($0)" } ?? name
        }
    }

    /// The file a path names, keeping its raw separators so a Windows path reads back
    /// as typed. Falls back to the whole string when there is no separator.
    private static func lastPathComponent(of path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    private static func shortHint(_ hint: String?) -> String? {
        hint.map { value -> String in
            let limit = 48
            guard value.count > limit else { return value }
            return "…" + String(value.suffix(limit - 1))
        }
    }
}

enum SubagentStatus: String, Codable, Hashable, Sendable {
    case running
    case done
    case failed

    var label: String {
        switch self {
        case .running: return "开始工作"
        case .done: return "已完成"
        case .failed: return "已失败"
        }
    }
}

/// Inline subagent row: just enough to draw the card and route a tap. The transcript
/// lives on the `SubagentRun` that `runID` points at.
struct SubagentCard: Hashable, Sendable {
    var runID: UUID
    var name: String
    var status: SubagentStatus
}

/// One Task-tool subagent: the prompt it was handed plus the transcript it produced.
struct SubagentRun: Identifiable, Hashable, Sendable {
    var id = UUID()
    /// The Task `tool_use` id this run belongs to. Every streamed message whose
    /// `parent_tool_use_id` matches is routed into `messages`.
    var toolUseID: String
    /// `description` from the Task input when present, else the subagent type.
    var name: String
    var subagentType: String
    /// The task text handed to the subagent — the panel's opening bubble.
    var prompt: String
    var status: SubagentStatus = .running
    var messages: [ChatMessage] = []
    var startedAt = Date()
    var finishedAt: Date?

    var elapsed: TimeInterval? {
        guard let finishedAt else { return nil }
        return finishedAt.timeIntervalSince(startedAt)
    }
}

/// In-memory image attachment (composer or user message). Bytes are not persisted to disk JSON.
struct AttachedImage: Identifiable, Hashable, Sendable {
    var id = UUID()
    var data: Data
    var mediaType: String
    var fileExtension: String
}

struct ChatMessage: Identifiable, Hashable, Sendable {
    var id = UUID()
    var role: ChatRole
    var text: String
    var thinking: String = ""
    var toolCalls: [ToolCallRecord] = []
    var images: [AttachedImage] = []
    /// Restored-from-disk count when `images` is empty (bytes not persisted).
    var imagePlaceholderCount: Int = 0
    var isError: Bool = false
    /// Centered status pill (compact result, etc.) instead of a left bubble.
    var isTip: Bool = false
    /// Agent 自己发的说明性提示（如 Claude Code 的 `[claude-code:…]`）：不是故障，
    /// 用淡色呈现。可选，避免旧会话文件缺这个键时解码失败。
    var isNotice: Bool?
    /// Set on `role == .subagent` rows only.
    var subagent: SubagentCard? = nil
    /// Grok 会话摘要行。可选，理由同 `isNotice`。
    var isRecap: Bool?
    /// 摘要生成的那一刻。渲染「3 分钟前」用它而不是 `createdAt`——两者通常相同，但摘要
    /// 行可能是从盘上读回来的，落盘字段只有一个就够。
    var recapUpdatedAt: Date?
    /// 这一轮处理开始的时刻。挂在 Agent 回合的第一条消息上，界面据此显示「已处理 Ns」。
    /// nil 表示这条消息不属于任何计时回合（用户消息、系统提示、盘上读回来的老记录）。
    var turnStartedAt: Date?
    /// 这一轮结束（`.done` / 出错 / 停止）的时刻。nil 表示还在跑，界面按当前时间实时计时。
    var turnFinishedAt: Date?
    /// Claude 用户消息的 uuid。`--rewind-files` 以它为锚点把远端文件回退到这条消息之前，
    /// 所以只有 claude 的、由本应用发出的用户消息会带上它。可选。
    var claudeUserMessageID: String?
    /// 对话回退锚点：这条消息**之前**最后一条 transcript entry 的 uuid。用它配
    /// `--resume-session-at` 能让模型忘掉这条消息及之后的一切。nil 表示这条消息是最早的一轮，
    /// 前面没有可锚定的 entry——此时只能回退文件，不能回退对话。
    var claudeRewindAnchor: String?
    var createdAt = Date()

    /// 盘上读回来后关掉缺完成时刻的回合。中断/猝死时没写上终点，历史若原样保留
    /// `turnFinishedAt == nil`，界面会把那段永远画成「处理中」。终点取本回合最后一条
    /// 消息的落盘时间，「已处理」才接近真实耗时。
    static func closingInterruptedTurns(_ messages: [ChatMessage]) -> [ChatMessage] {
        var messages = messages
        for i in messages.indices where messages[i].turnStartedAt != nil && messages[i].turnFinishedAt == nil {
            var end = messages[i].createdAt
            var j = i + 1
            while j < messages.count, messages[j].turnStartedAt == nil {
                end = max(end, messages[j].createdAt)
                j += 1
            }
            messages[i].turnFinishedAt = end
        }
        return messages
    }
}

/// How full the model's context window is. Only built when both numbers are known,
/// so the ring never renders a percentage of an unknown window.
struct ContextUsage: Equatable, Sendable {
    var usedTokens: Int
    var totalTokens: Int
    /// True while `usedTokens` is a local projection that the next API report will correct.
    var isEstimate: Bool = false

    var fraction: Double {
        guard totalTokens > 0 else { return 0 }
        return min(1, max(0, Double(usedTokens) / Double(totalTokens)))
    }

    var usedPercentLabel: String { Self.percentLabel(fraction) }

    var remainingPercentLabel: String { Self.percentLabel(1 - fraction) }

    var usedTokensLabel: String { Self.tokenLabel(usedTokens) }

    var totalTokensLabel: String { Self.tokenLabel(totalTokens) }

    /// `0.1864` → `"18.6"`.
    private static func percentLabel(_ value: Double) -> String {
        String(format: "%.1f", value * 100)
    }

    /// `186_400` → `"186.4K"`, `1_000_000` → `"1.0M"`.
    private static func tokenLabel(_ count: Int) -> String {
        switch count {
        case 1_000_000...:
            return String(format: "%.1fM", Double(count) / 1_000_000)
        case 1_000...:
            return String(format: "%.1fK", Double(count) / 1_000)
        default:
            return "\(count)"
        }
    }
}

/// One option of an `AskUserQuestion` prompt.
struct AgentAskOption: Hashable, Sendable {
    var label: String
    var description: String
}

/// One question of an `AskUserQuestion` call.
struct AgentAskQuestion: Hashable, Sendable {
    var question: String
    var header: String
    var multiSelect: Bool
    var options: [AgentAskOption]
}

/// An `AskUserQuestion` call the remote CLI is parked on, waiting for the user to answer.
///
/// Transient by design: it exists only while the process that asked it is running and is never
/// written to `tree.json`. It does live in the conversation workspace, so switching
/// conversations and back does not lose a question the CLI is still blocked on.
///
/// One of these covers one call. A single turn can park more than one (the model may issue two
/// `AskUserQuestion` calls in parallel), and each needs its own answer.
struct PendingAsk: Hashable, Sendable {
    /// The `control_request` id, quoted back with the answer.
    var requestID: String
    /// The call's original input, echoed back untouched alongside the answers.
    var inputJSON: String
    var questions: [AgentAskQuestion]
    /// Which question is on screen. One call may park several; they are asked one at a time.
    var index: Int = 0
    /// Answers so far, keyed by question text — the exact string the CLI matches on.
    var answers: [String: String] = [:]

    var current: AgentAskQuestion? {
        questions.indices.contains(index) ? questions[index] : nil
    }

    var isLastQuestion: Bool { index + 1 >= questions.count }
}

struct PendingToolApproval: Sendable {
    let id: UUID
    let agent: AgentKind
    let tool: String
    let detail: String
    let reason: String?
    let options: [String]
}

enum PendingAgentPrompt {
    case question(PendingAsk)
    case approval(PendingToolApproval)

    var approvalID: UUID? {
        if case .approval(let approval) = self { return approval.id }
        return nil
    }
}

/// A subagent's own output, split out from the parent turn. Claude Code forwards it as
/// ordinary assistant/user messages tagged with the Task call's `parent_tool_use_id`.
enum SubagentEvent: Sendable {
    case started(toolUseID: String, name: String, subagentType: String, prompt: String)
    case text(toolUseID: String, text: String)
    case thinking(toolUseID: String, text: String)
    case toolStart(toolUseID: String, toolCallID: String, name: String, input: String)
    case toolEnd(toolUseID: String, toolCallID: String, output: String, images: [AttachedImage])
    case finished(toolUseID: String, isError: Bool)
}

enum RemoteAgentEvent: Sendable {
    case textDelta(String)
    case assistantText(String)
    case thinking(String)
    /// Claude 扩展思考的增量，只驱动输入框上方的预览。
    /// 整段正文随后还会随 `assistant` 消息到一次，所以这里不写入聊天记录。
    /// `reset` 为真表示新的一段思考开始，预览换掉上一段。
    case thinkingDelta(text: String, reset: Bool)
    /// `id` is the provider's tool-call id (empty when it sends none).
    case toolStart(id: String, name: String, input: String)
    case toolEnd(id: String, name: String, input: String, output: String, isError: Bool, images: [AttachedImage])
    case system(String)
    case error(String)
    case done
    /// Claude transcript entry uuid that just landed. The conversation can later be
    /// truncated to any of these with `--resume-session-at <uuid>`, which is why the last
    /// one before a user message is remembered as that message's rewind anchor.
    case entryUUID(String)
    /// Names from Claude `system/init` `slash_commands`.
    case slashCommands([String])
    /// Context-window fill: the last API call's prompt size against the model's window.
    /// `isEstimate` marks a projection made while streaming, before the API reports back.
    case contextUsage(used: Int, total: Int, isEstimate: Bool)
    case subagent(SubagentEvent)
    /// Claude `TodoWrite` 的整份清单；每次都是全量，直接替换上一份。
    case todoList([TodoItem])
    /// Agent 向用户提问（Claude `AskUserQuestion` / Grok `_x.ai/ask_user_question`），CLI 正停在这个请求上等答复。
    case ask(PendingAsk)
    case approval(PendingToolApproval)
    case approvalResolved(UUID)
    /// Grok `session_recap`：整段会话摘要，供用户切回对话时回忆上下文。
    case recap(summary: String)
    /// 请求过 recap，但 CLI 判定当前会话给不出摘要（太短 / 功能被关）。
    case recapUnavailable
}
