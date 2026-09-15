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

    /// Brand mark bundled in Resources, with whether it carries its own colour.
    /// Monochrome marks are drawn as templates so they follow the current theme;
    /// `nil` means fall back to `systemImage`.
    var brandIcon: (name: String, isColored: Bool)? {
        switch self {
        case .claude: return ("claude", true)
        case .grok: return ("grok", false)
        case .codex: return ("codex", false)
        case .shell: return nil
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
