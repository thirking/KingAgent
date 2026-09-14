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

struct ChatMessage: Identifiable, Hashable, Sendable {
    var id = UUID()
    var role: ChatRole
    var text: String
    var thinking: String = ""
    var toolCalls: [ToolCallRecord] = []
    var isError: Bool = false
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
}
