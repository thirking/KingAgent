import Foundation

enum ChatRole: String, Codable, Sendable {
    case user
    case assistant
    case system
    case tool
}

enum ThinkingEffort: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case low
    case medium
    case high

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "关闭"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }
}

struct ToolCallRecord: Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var input: String
    var output: String
    var isRunning: Bool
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
    var createdAt = Date()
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

enum RemoteAgentEvent: Sendable {
    case textDelta(String)
    case assistantText(String)
    case thinking(String)
    case toolStart(name: String, input: String)
    case toolEnd(name: String, input: String, output: String)
    case system(String)
    case error(String)
    case done
    /// Names from Claude `system/init` `slash_commands`.
    case slashCommands([String])
    /// Context-window fill: the last API call's prompt size against the model's window.
    /// `isEstimate` marks a projection made while streaming, before the API reports back.
    case contextUsage(used: Int, total: Int, isEstimate: Bool)
}
