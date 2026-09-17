import Foundation

struct HostProfile: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var user: String
    var port: Int = 22
    var identityFile: String = ""
    var remotePath: String = "~"
    var notes: String = ""
    /// Set when the host came from an entry in `~/.ssh/config`. Connecting by
    /// alias lets the system ssh resolve HostName/User/Port/IdentityFile itself,
    /// which is the only way to honour ProxyCommand and friends.
    var sshConfigAlias: String? = nil
    /// Last platform seen on this host. Nil until a connection succeeds.
    var remoteOS: RemoteOSKind? = nil

    var usesSSHConfigAlias: Bool {
        !(sshConfigAlias ?? "").isEmpty
    }

    /// Destination handed to `ssh` / `scp`.
    var sshTarget: String {
        if usesSSHConfigAlias, let alias = sshConfigAlias { return alias }
        return "\(user)@\(host)"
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
