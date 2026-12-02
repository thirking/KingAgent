import Foundation

/// How a forked conversation attaches to the remote CLI.
///
/// Stored on `ConversationItem` so a relaunch still knows whether the first send must
/// fork, replay, or do nothing. Old `tree.json` files omit the key.
enum ForkRemoteBinding: String, Codable, Sendable {
    /// `claude --resume <parent> --fork-session --session-id <child>` and, when the cut
    /// is not the live end of the transcript, `--resume-session-at <chain entry>`.
    case claudeFork
    /// `_x.ai/session/fork` with `sourceSessionId` / `sourceCwd` / `newCwd`, then one
    /// `session/resume` of the child in that same process.
    case grokFork
    /// No remote fork. The first send starts a fresh session and prepends the copied
    /// transcript as text. Codex always lands here: this app does not keep a Codex
    /// session id, so `codex exec fork` has nothing to address.
    case replay
}

/// What `AgentBridge.start` needs to fork instead of resuming or creating a session.
struct AgentForkRequest: Sendable, Equatable {
    var binding: ForkRemoteBinding
    var sourceSessionID: String
    var childSessionID: String?
    var resumeAnchor: String?
}

/// Pure fork planning: copy the transcript, choose the remote binding, and build the
/// CLI arguments. SessionController only persists the result and asks the bridge to run it.
enum ConversationFork {
    static let titleSuffix = "（分叉）"
    static let sharedWorkdirNote = "与父对话共享同一工作目录，文件改动互相可见。"
    /// Replay is inlined into a shell command. Stay well under typical ARG_MAX.
    static let replayCharacterLimit = 16_000

    enum Failure: Error, Equatable {
        case busy
        case missingMessage
    }

    static func forkedTitle(_ title: String) -> String {
        title.hasSuffix(titleSuffix) ? title : title + titleSuffix
    }

    static func parentLinkTitle(_ parentTitle: String) -> String {
        "从「\(parentTitle)」分叉"
    }

    /// Flags that must be appended together. `--fork-session` does nothing without
    /// `--resume`; `--session-id` pins the child id so we do not have to scrape `system/init`.
    /// `--resume-session-at` keeps the chain up to and including that entry (print mode).
    static func claudeForkFlags(parentSessionID: String, childSessionID: String, anchor: String?) -> String {
        var flags = " --resume \(parentSessionID) --fork-session --session-id \(childSessionID)"
        if let anchor, !anchor.isEmpty {
            flags += " --resume-session-at \(anchor)"
        }
        return flags
    }

    /// All three fields are required. `targetPromptIndex` exists upstream but is not used:
    /// this app has not verified how that index lines up with a chat row.
    static func grokForkParams(sourceSessionID: String, cwd: String) -> [String: String] {
        [
            "sourceSessionId": sourceSessionID,
            "sourceCwd": cwd,
            "newCwd": cwd,
        ]
    }

    static func nativeRequest(for item: ConversationItem) -> AgentForkRequest? {
        guard item.forkPending == true,
              let binding = item.forkRemoteBinding,
              binding == .claudeFork || binding == .grokFork,
              let source = item.forkSourceSessionID, !source.isEmpty else { return nil }
        return AgentForkRequest(
            binding: binding,
            sourceSessionID: source,
            childSessionID: binding == .claudeFork ? item.forkChildSessionID : nil,
            resumeAnchor: item.forkResumeAnchor
        )
    }

    static func settledNote(for binding: ForkRemoteBinding) -> String {
        switch binding {
        case .claudeFork:
            return "远端会话已用 claude --resume --fork-session 从父会话分出，父会话 id 不变。\(sharedWorkdirNote)"
        case .grokFork:
            return "远端会话已用 _x.ai/session/fork 从父会话分出，并在同一进程 session/resume 了子会话。复制的是整段远端会话。\(sharedWorkdirNote)"
        case .replay:
            return "这条分叉没有远端会话副本，上下文来自本地记录的文字重放。\(sharedWorkdirNote)"
        }
    }

    static func failoverNote(kind: AgentKind, detail: String) -> String {
        let reason = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = reason.count > 160 ? String(reason.prefix(160)) + "…" : reason
        let why = clipped.isEmpty ? "" : "（\(clipped)）"
        return "\(kind.displayName) 远端分叉失败\(why)。已改成新会话，并把分叉点之前的本地记录附在这条消息前；工具调用细节不会还原。父会话未被修改。\(sharedWorkdirNote)"
    }

    /// Local copy plus the remote-binding decision. Does not touch the parent item.
    static func make(
        source: ConversationItem,
        messages: [ChatMessage],
        subagents: [SubagentRun],
        through messageID: ChatMessage.ID?,
        busy: Bool,
        now: Date = Date(),
        childSessionID: String = UUID().uuidString
    ) throws -> ConversationItem {
        if busy { throw Failure.busy }

        let keptMessages: [ChatMessage]
        let remoteNeedsCut: Bool
        // When the cut is an assistant/tool row, the next user message's rewind anchor is the
        // last chain entry before that later turn — the entry `--resume-session-at` must keep.
        let followingUserAnchor: String?
        if let messageID {
            guard let index = messages.firstIndex(where: { $0.id == messageID }) else {
                throw Failure.missingMessage
            }
            keptMessages = Array(messages[...index])
            let rest = messages.dropFirst(index + 1)
            remoteNeedsCut = rest.contains(where: countsAsRemoteTranscript)
            if messages[index].role == .user {
                followingUserAnchor = nil
            } else {
                followingUserAnchor = rest.first(where: { $0.role == .user })?.claudeRewindAnchor
            }
        } else {
            keptMessages = messages
            remoteNeedsCut = false
            followingUserAnchor = nil
        }

        let sourceSessionID = remoteSourceID(of: source)
        let inheritedAnchor = source.forkPending == true ? source.forkResumeAnchor : nil
        let decision = bind(
            kind: source.agentKind,
            sourceSessionID: sourceSessionID,
            inheritedAnchor: inheritedAnchor,
            remoteNeedsCut: remoteNeedsCut,
            kept: keptMessages,
            followingUserAnchor: followingUserAnchor,
            childSessionID: childSessionID
        )

        var child = ConversationItem(
            hostID: source.hostID,
            projectID: source.projectID,
            title: forkedTitle(source.title),
            agentKind: source.agentKind,
            createdAt: now,
            updatedAt: now
        )
        child.modelID = source.modelID
        child.magpieModelID = source.magpieModelID
        child.thinkingEffort = source.thinkingEffort
        child.permissionMode = source.permissionMode
        child.messages = keptMessages.filter(shouldPersist).map { StoredChatMessage(from: $0) }
        let keptRunIDs = Set(keptMessages.compactMap { $0.subagent?.runID })
        let keptRuns = messageID == nil
            ? subagents
            : subagents.filter { keptRunIDs.contains($0.id) }
        child.subagents = keptRuns.isEmpty ? nil : keptRuns.map { StoredSubagentRun(from: $0) }
        if let recap = keptMessages.last(where: { $0.isRecap == true }) {
            child.recap = recap.text
            child.recapUpdatedAt = recap.recapUpdatedAt ?? recap.createdAt
        } else if messageID == nil {
            child.recap = source.recap
            child.recapUpdatedAt = source.recapUpdatedAt
        }
        child.forkParentID = source.id
        child.forkPending = decision.pending
        child.forkRemoteBinding = decision.binding
        child.forkSourceSessionID = decision.sourceSessionID
        child.forkChildSessionID = decision.childSessionID
        child.forkResumeAnchor = decision.resumeAnchor
        child.forkNote = decision.note
        return child
    }

    static func replayPrompt(history: [ChatMessage], prompt: String, limit: Int = replayCharacterLimit) -> String {
        var lines: [String] = []
        var dropped = false
        for message in history where countsAsRemoteTranscript(message) || message.isRecap == true {
            let line = replayLine(message)
            guard !line.isEmpty else { continue }
            lines.append(line)
        }
        var body = lines.joined(separator: "\n\n")
        if body.count > limit {
            dropped = true
            body = String(body.suffix(limit))
        }
        let banner = dropped
            ? "以下是分叉点之前的对话（较早的记录已截断），仅作文字上下文。远端没有可恢复的会话，工具调用细节不会还原。"
            : "以下是分叉点之前的对话，仅作文字上下文。远端没有可恢复的会话，工具调用细节不会还原。"
        return """
        \(banner)

        \(body)

        用户的新消息：
        \(prompt)
        """
    }

    // MARK: - Binding

    private struct Decision {
        var binding: ForkRemoteBinding?
        var pending: Bool?
        var sourceSessionID: String?
        var childSessionID: String?
        var resumeAnchor: String?
        var note: String
    }

    private static func bind(
        kind: AgentKind,
        sourceSessionID: String?,
        inheritedAnchor: String?,
        remoteNeedsCut: Bool,
        kept: [ChatMessage],
        followingUserAnchor: String?,
        childSessionID: String
    ) -> Decision {
        if kind == .codex {
            let pending = !kept.isEmpty
            return Decision(
                binding: .replay,
                pending: pending ? true : false,
                note: """
                Codex 官方支持 `codex exec fork <会话 id>`，但本应用每次都走 `codex exec` 且不保存会话 id，没有可分叉的远端会话。\
                此分叉只复制本地记录，并在第一条消息前重放文字上下文；之后的调用仍是独立进程。\(sharedWorkdirNote)
                """
            )
        }

        guard let sourceSessionID, !sourceSessionID.isEmpty else {
            let pending = !kept.isEmpty
            return Decision(
                binding: pending ? .replay : nil,
                pending: pending ? true : false,
                note: pending
                    ? "父对话还没有可分叉的远端会话，这条分叉只复制本地记录，并在第一条消息前重放文字上下文。\(sharedWorkdirNote)"
                    : "父对话还没有远端会话，这条分叉只建立本地记录和父对话链接。\(sharedWorkdirNote)"
            )
        }

        switch kind {
        case .claude:
            if let anchor = claudeAnchor(
                remoteNeedsCut: remoteNeedsCut,
                inheritedAnchor: inheritedAnchor,
                kept: kept,
                followingUserAnchor: followingUserAnchor
            ) {
                return Decision(
                    binding: .claudeFork,
                    pending: true,
                    sourceSessionID: sourceSessionID,
                    childSessionID: childSessionID,
                    resumeAnchor: anchor.value,
                    note: anchor.value == nil
                        ? "发送第一条消息时会执行 claude --resume <父会话> --fork-session --session-id <新会话>，父会话保持原 id。\(sharedWorkdirNote)"
                        : "发送第一条消息时会执行 claude --resume <父会话> --fork-session --session-id <新会话> --resume-session-at <分叉点>，远端只保留到所选消息。\(sharedWorkdirNote)"
                )
            }
            return Decision(
                binding: .replay,
                pending: true,
                note: "Claude 的 --resume-session-at 需要 chain entry uuid，这条消息没有可用的锚点。已改为只复制本地记录，并在第一条消息里重放文字上下文。\(sharedWorkdirNote)"
            )
        case .grok:
            if remoteNeedsCut {
                return Decision(
                    binding: .replay,
                    pending: true,
                    note: "从某条消息分叉时，Grok 的 _x.ai/session/fork 会复制整段远端会话。可选的 targetPromptIndex 尚未在本应用验证，因此不使用。这条分叉只保留本地记录，并在第一条消息里重放文字上下文，工具调用细节不会还原。\(sharedWorkdirNote)"
                )
            }
            return Decision(
                binding: .grokFork,
                pending: true,
                sourceSessionID: sourceSessionID,
                note: "发送第一条消息时会调用 _x.ai/session/fork（sourceSessionId、sourceCwd、newCwd 都要），再在同一进程 session/resume 子会话。这条路径复制整段远端会话，不能按某条消息裁剪。\(sharedWorkdirNote)"
            )
        case .codex:
            return Decision(binding: .replay, pending: false, note: sharedWorkdirNote)
        }
    }

    /// `nil` means the cut cannot be expressed as a Claude fork and the caller must replay.
    /// `.value == nil` means a full-session fork (no `--resume-session-at`).
    private struct ClaudeAnchor {
        var value: String?
    }

    private static func claudeAnchor(
        remoteNeedsCut: Bool,
        inheritedAnchor: String?,
        kept: [ChatMessage],
        followingUserAnchor: String?
    ) -> ClaudeAnchor? {
        if !remoteNeedsCut {
            return ClaudeAnchor(value: inheritedAnchor.flatMap { $0.isEmpty ? nil : $0 })
        }
        guard let cut = kept.last else { return nil }
        // Inclusive user-message cut: the uuid we sent is that user entry.
        if cut.role == .user, let id = cut.claudeUserMessageID, !id.isEmpty {
            return ClaudeAnchor(value: id)
        }
        // Inclusive end-of-turn cut: the next user message's rewind anchor is the last
        // chain entry before that later message, which is the end of this turn.
        if cut.role != .user, let id = followingUserAnchor, !id.isEmpty {
            return ClaudeAnchor(value: id)
        }
        return nil
    }

    /// Remote source id: the live session, or the still-pending parent's source.
    private static func remoteSourceID(of source: ConversationItem) -> String? {
        switch source.agentKind {
        case .claude:
            if let id = source.claudeSessionID, !id.isEmpty { return id }
            if source.forkPending == true, let id = source.forkSourceSessionID, !id.isEmpty { return id }
            return nil
        case .grok:
            if let id = source.grokSessionID, !id.isEmpty { return id }
            if source.forkPending == true, let id = source.forkSourceSessionID, !id.isEmpty { return id }
            return nil
        case .codex:
            return nil
        }
    }

    private static func countsAsRemoteTranscript(_ message: ChatMessage) -> Bool {
        if message.isRecap == true || message.isTip || message.isNotice == true { return false }
        switch message.role {
        case .user, .assistant, .tool, .subagent:
            return true
        case .system:
            return false
        }
    }

    private static func shouldPersist(_ message: ChatMessage) -> Bool {
        !message.text.isEmpty || !message.thinking.isEmpty || !message.toolCalls.isEmpty
            || !message.images.isEmpty || message.subagent != nil
            || message.turnStartedAt != nil || message.isRecap == true
    }

    private static func replayLine(_ message: ChatMessage) -> String {
        let role: String
        switch message.role {
        case .user: role = "用户"
        case .assistant: role = "助手"
        case .tool: role = "工具"
        case .subagent: role = "子代理"
        case .system: role = "系统"
        }
        var text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > 800 { text = String(text.prefix(800)) + "…" }
        if message.isRecap == true {
            return text.isEmpty ? "" : "[摘要] \(text)"
        }
        var parts: [String] = []
        if !text.isEmpty { parts.append("[\(role)] \(text)") }
        if !message.toolCalls.isEmpty {
            let tools = message.toolCalls.prefix(6).map { call -> String in
                let input = String(call.input.prefix(160))
                let output = String(call.output.prefix(160))
                return "[工具] \(call.name): \(input) → \(output)"
            }
            parts.append(tools.joined(separator: "\n"))
        }
        if message.imagePlaceholderCount + message.images.count > 0 {
            parts.append("[图片] \(message.imagePlaceholderCount + message.images.count) 张，未写入重放文本")
        }
        return parts.joined(separator: "\n")
    }
}
