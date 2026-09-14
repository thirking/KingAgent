import Foundation

struct HostProfile: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var user: String
    var port: Int = 22
    var identityFile: String = ""
    var remotePath: String = "~"
    var agentKind: AgentKind = .claude
    var notes: String = ""

    var sshTarget: String {
        "\(user)@\(host)"
    }

    var displayTarget: String {
        "\(user)@\(host):\(port)"
    }

    static let sample = HostProfile(
        name: "Dev Box",
        host: "192.168.1.10",
        user: "dev",
        remotePath: "~/projects/app"
    )
}
