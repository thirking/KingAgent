import Foundation

/// 在全部主机 / 项目的对话里按标题和消息内容查找。
///
/// 当前打开的对话用内存里的消息（含尚未落盘的流式内容），其余对话用 `tree.json`
/// 里的记录。工具输出和子代理记录也算消息内容：用户经常记得的是文件名或命令，不是标题。
enum ConversationSearch {
    struct LiveCorpus: Sendable {
        var conversationID: UUID
        var messages: [ChatMessage]
        var subagents: [SubagentRun]
        var extra: [String]
    }

    struct Hit: Identifiable, Equatable {
        var id: UUID
        var title: String
        var agentKind: AgentKind
        var updatedAt: Date
        var hostName: String
        var projectName: String
        /// 标题本身不含查询时，摘出命中的那一小段。空字符串表示标题已命中。
        var snippet: String?

        var place: String {
            switch (hostName.isEmpty, projectName.isEmpty) {
            case (false, false): return "\(hostName) · \(projectName)"
            case (false, true): return hostName
            case (true, false): return projectName
            case (true, true): return ""
            }
        }
    }

    @MainActor
    static func liveCorpus(from session: SessionController) -> LiveCorpus? {
        guard let id = session.selectedConversationID else { return nil }
        return LiveCorpus(
            conversationID: id,
            messages: session.chatMessages,
            subagents: session.subagents,
            extra: session.liveThinking.isEmpty ? [] : [session.liveThinking]
        )
    }

    static func hits(
        conversations: [ConversationItem],
        hosts: [HostProfile],
        projects: [ProjectItem],
        query: String,
        live: LiveCorpus?
    ) -> [Hit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let hostNames = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.name) })
        let projectNames = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })
        return conversations.compactMap { conversation in
            guard let matched = match(conversation, query: q, live: live) else { return nil }
            return Hit(
                id: conversation.id,
                title: conversation.title,
                agentKind: conversation.agentKind,
                updatedAt: conversation.updatedAt,
                hostName: hostNames[conversation.hostID] ?? "",
                projectName: projectNames[conversation.projectID] ?? "",
                snippet: matched
            )
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 快速切换在查询为空时列出最近对话，不摘录正文。
    static func recent(
        conversations: [ConversationItem],
        hosts: [HostProfile],
        projects: [ProjectItem],
        limit: Int = 40
    ) -> [Hit] {
        let hostNames = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.name) })
        let projectNames = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })
        return conversations
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(limit)
            .map { conversation in
                Hit(
                    id: conversation.id,
                    title: conversation.title,
                    agentKind: conversation.agentKind,
                    updatedAt: conversation.updatedAt,
                    hostName: hostNames[conversation.hostID] ?? "",
                    projectName: projectNames[conversation.projectID] ?? "",
                    snippet: nil
                )
            }
    }

    /// `nil` 表示未命中。空字符串表示标题命中，界面不另摘一行。
    private static func match(_ conversation: ConversationItem, query: String, live: LiveCorpus?) -> String? {
        if conversation.title.localizedStandardContains(query) {
            return ""
        }
        for text in texts(for: conversation, live: live) where text.localizedStandardContains(query) {
            return excerpt(matching: query, in: text)
        }
        return nil
    }

    private static func texts(for conversation: ConversationItem, live: LiveCorpus?) -> [String] {
        if let live, live.conversationID == conversation.id {
            return live.extra
                + live.messages.flatMap(texts(of:))
                + live.subagents.flatMap(texts(of:))
        }
        return conversation.messages.flatMap(texts(of:))
            + (conversation.subagents ?? []).flatMap(texts(of:))
            + [conversation.recap ?? ""]
    }

    private static func texts(of message: ChatMessage) -> [String] {
        var parts = [message.text, message.thinking]
        for call in message.toolCalls {
            parts.append(call.name)
            parts.append(call.displayTitle)
            parts.append(call.input)
            parts.append(call.output)
        }
        if let card = message.subagent {
            parts.append(card.name)
        }
        return parts
    }

    private static func texts(of message: StoredChatMessage) -> [String] {
        var parts = [message.text, message.thinking, message.toolName, message.toolInput, message.toolOutput]
        for call in message.toolCalls {
            parts.append(call.name)
            parts.append(call.input)
            parts.append(call.output)
        }
        if let card = message.subagent {
            parts.append(card.name)
        }
        return parts
    }

    private static func texts(of run: SubagentRun) -> [String] {
        [run.name, run.prompt, run.subagentType] + run.messages.flatMap(texts(of:))
    }

    private static func texts(of run: StoredSubagentRun) -> [String] {
        [run.name, run.prompt, run.subagentType] + run.messages.flatMap(texts(of:))
    }

    /// 只切出命中附近的一小段，避免把整段工具输出铺进侧边栏。
    private static func excerpt(matching query: String, in text: String) -> String {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        guard let range = text.range(of: query, options: options, locale: .current)
            ?? text.range(of: query, options: options) else {
            return collapse(String(text.prefix(80)))
        }
        let start = text.index(range.lowerBound, offsetBy: -28, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 42, limitedBy: text.endIndex) ?? text.endIndex
        let collapsed = collapse(String(text[start..<end]))
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return prefix + collapsed + suffix
    }

    private static func collapse(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
