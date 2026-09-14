import Foundation

enum AgentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude
    case grok
    case codex
    case shell

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .grok: return "Grok Build"
        case .codex: return "Codex"
        case .shell: return "Shell"
        }
    }

    var systemImage: String {
        switch self {
        case .claude: return "sparkles"
        case .grok: return "bolt.fill"
        case .codex: return "curlybraces"
        case .shell: return "terminal"
        }
    }

    var remoteBinary: String {
        switch self {
        case .claude: return "claude"
        case .grok: return "grok"
        case .codex: return "codex"
        case .shell: return "bash"
        }
    }
}
