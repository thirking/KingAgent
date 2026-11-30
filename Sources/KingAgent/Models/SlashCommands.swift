import Foundation

/// Slash command entry shown in the composer picker.
struct SlashCommand: Identifiable, Hashable, Sendable {
    enum Category: String, Sendable {
        case command
        case skill

        var label: String {
            switch self {
            case .command: return "命令"
            case .skill: return "技能"
            }
        }
    }

    let name: String
    let summary: String
    let category: Category

    var id: String { name }
    var display: String { "/\(name)" }
}

enum SlashCommands {
    private static let model = SlashCommand(name: "model", summary: "选择此对话的模型", category: .command)
    private static let effort = SlashCommand(name: "effort", summary: "设置此对话的思考强度", category: .command)

    /// Curated picker list. Remote agent may not implement every entry.
    static let all: [SlashCommand] = [
        .init(name: "init", summary: "guided AGENTS.md setup", category: .command),
        .init(name: "review", summary: "review changes [commit|branch|pr], defaults to uncommitted", category: .command),
        .init(name: "compact", summary: "compact conversation history to free context", category: .command),
        .init(name: "clear", summary: "clear the conversation context", category: .command),
        .init(name: "status", summary: "show current session and model status", category: .command),
        model,
        effort,
        .init(name: "help", summary: "list available commands", category: .command),
        .init(name: "dream", summary: "consolidate project memory from memory files and raw trajectory", category: .skill),
        .init(name: "distill", summary: "find repeated workflows and package them into skills or commands", category: .skill),
        .init(name: "rebuild", summary: "rebuild conversation context from the latest checkpoint", category: .skill),
        .init(name: "loops", summary: "list active scheduled jobs; accepts `cancel <id>`", category: .skill),
        .init(name: "arxiv", summary: "find, read, or analyze academic papers on arXiv", category: .skill),
        .init(name: "claude-code", summary: "operate Claude Code CLI via the terminal", category: .skill),
        .init(name: "codex", summary: "run OpenAI Codex CLI in headless environments", category: .skill),
    ]

    static func isModelControl(_ name: String) -> Bool {
        ["model", "effort", "fast", "ultracode"].contains(name.lowercased())
    }

    /// While the caret is still on the first `/token` (no space yet), return the query after `/`.
    /// A space means the user finished picking — close the menu so Return can send.
    static func query(from text: String) -> String? {
        guard text.hasPrefix("/") else { return nil }
        let firstLine = text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? text
        guard firstLine.firstIndex(of: " ") == nil else { return nil }
        return String(firstLine.dropFirst())
    }

    static func matches(for query: String) -> [SlashCommand] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { $0.name.lowercased().hasPrefix(q) || $0.name.lowercased().contains(q) }
    }

    /// Prefer the live remote list; keep local summaries when we have them.
    static func resolved(remoteNames: [String]) -> [SlashCommand] {
        guard !remoteNames.isEmpty else { return all }
        let known = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
        return [model, effort] + remoteNames.filter { !isModelControl($0) }.map { name in
            if let cmd = known[name] { return cmd }
            return SlashCommand(name: name, summary: "", category: .skill)
        }
    }
}
