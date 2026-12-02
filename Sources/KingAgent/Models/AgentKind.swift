import Foundation

enum AgentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude
    case grok
    case codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .grok: return "Grok Build"
        case .codex: return "Codex"
        }
    }

    var systemImage: String {
        switch self {
        case .claude: return "sparkles"
        case .grok: return "bolt.fill"
        case .codex: return "curlybraces"
        }
    }

    /// Brand mark bundled in Resources as a vector PDF, with whether it carries
    /// its own colour. Monochrome marks are drawn as templates so they follow the
    /// current theme; `nil` means fall back to `systemImage`.
    var brandIcon: (name: String, isColored: Bool)? {
        switch self {
        case .claude: return ("Claude", true)
        case .grok: return ("Grok", false)
        case .codex: return ("Codex", false)
        }
    }

    var remoteBinary: String {
        switch self {
        case .claude: return "claude"
        case .grok: return "grok"
        case .codex: return "codex"
        }
    }

    static let claudeModelAliases = ["default", "opus", "sonnet", "haiku", "fable", "opus[1m]", "sonnet[1m]"]

    static func isValidModelID(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix("-")
            && id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }
}
