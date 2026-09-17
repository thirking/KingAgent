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
    /// 需要在远端命令前注入的环境变量，形如 `KEY=VALUE`，多条用分号或换行分隔。
    ///
    /// 远端 ssh 会话不继承本机环境（实测本机 `HTTPS_PROXY` 到不了 ssh 会话），
    /// 所以需要代理之类的变量时必须在这里显式写一遍。
    ///
    /// 必须是 optional：合成 Codable 对有默认值的非 optional 字段仍要求键存在，
    /// 而 `HostStore` 用 `try?` 解码整个主机数组——一个字段解不出来，主机列表就全空。
    var environment: String? = nil

    /// 供界面绑定：nil 与空串等价。
    var environmentText: String {
        get { environment ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            environment = trimmed.isEmpty ? nil : newValue
        }
    }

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
