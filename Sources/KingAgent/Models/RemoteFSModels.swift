import Foundation

struct RemoteFileEntry: Identifiable, Hashable, Sendable {
    var id: String { path }
    var name: String
    var path: String
    var isDirectory: Bool
    var size: Int64
    var modifiedAt: Date?
}

struct RemoteModelSnapshot: Sendable {
    var agentKind: AgentKind
    var currentModel: String
    var availableModels: [String]
    var configPath: String
    var rawConfig: String
}
