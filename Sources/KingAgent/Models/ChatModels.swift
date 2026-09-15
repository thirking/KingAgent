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
}
