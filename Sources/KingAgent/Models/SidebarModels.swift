import Foundation

struct ProjectItem: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var hostID: UUID
    var name: String
    /// Remote project root (absolute or ~ path)
    var remotePath: String
    var createdAt: Date = Date()
}

struct ConversationItem: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var hostID: UUID
    var projectID: UUID
    var title: String
    var agentKind: AgentKind
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    /// Lightweight chat persistence (no tools binary payloads beyond text)
    var messages: [StoredChatMessage] = []
    /// Remote Claude Code session id for `--resume` after process/app restart.
    var claudeSessionID: String? = nil
}

struct StoredChatMessage: Codable, Hashable, Sendable {
    var role: ChatRole
    var text: String
    var thinking: String = ""
    var isError: Bool = false
    var toolName: String = ""
    var toolInput: String = ""
    var toolOutput: String = ""
    /// Image count only — raw bytes are intentionally not written to tree.json.
    var imageCount: Int = 0

    init(from message: ChatMessage) {
        self.role = message.role
        self.text = message.text
        self.thinking = message.thinking
        self.isError = message.isError
        self.imageCount = message.images.count + message.imagePlaceholderCount
        if let tool = message.toolCalls.first {
            self.toolName = tool.name
            self.toolInput = tool.input
            self.toolOutput = tool.output
        }
    }

    func asChatMessage() -> ChatMessage {
        var msg = ChatMessage(role: role, text: text, thinking: thinking, isError: isError)
        msg.imagePlaceholderCount = imageCount
        if !toolName.isEmpty {
            msg.toolCalls = [
                ToolCallRecord(name: toolName, input: toolInput, output: toolOutput, isRunning: false),
            ]
        }
        return msg
    }
}
