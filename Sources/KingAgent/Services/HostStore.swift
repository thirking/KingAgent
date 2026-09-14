import Foundation
import Combine

@MainActor
final class HostStore: ObservableObject {
    private let fileURL: URL
    @Published var hosts: [HostProfile] = []

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("KingAgent", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("hosts.json")
        load()
        if hosts.isEmpty {
            hosts = [
                HostProfile(
                    name: "本机自连",
                    host: "127.0.0.1",
                    user: NSUserName(),
                    identityFile: "~/.ssh/id_rsa",
                    remotePath: "~/Source/KingAgent",
                    agentKind: .claude,
                    notes: "密钥已配置，便于先跑通链路"
                )
            ]
            save()
        }
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([HostProfile].self, from: data) else { return }
        hosts = list
    }

    func save() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func upsert(_ host: HostProfile) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.append(host)
        }
        save()
    }

    func remove(id: UUID) {
        hosts.removeAll { $0.id == id }
        save()
    }
}
