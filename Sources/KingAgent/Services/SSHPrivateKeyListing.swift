import Foundation

/// A private key file under `~/.ssh`, addressed the way `HostProfile.identityFile` stores it.
struct SSHPrivateKey: Identifiable, Hashable, Sendable {
    /// Tilde-shortened when the file lives under the home directory (`~/.ssh/id_ed25519`).
    var path: String

    var id: String { path }

    var filename: String { (path as NSString).lastPathComponent }
}

/// Lists private keys a first-run picker can offer. Only the top level of `~/.ssh`:
/// keys dropped in a subdirectory are unusual, and walking `config` includes would
/// surface files that are not identities.
enum SSHPrivateKeyListing {
    /// Preferred order when several keys exist. Everything else sorts after these.
    private static let preferredRank = [
        "id_ed25519": 0,
        "id_ed25519_sk": 1,
        "id_ecdsa": 2,
        "id_ecdsa_sk": 3,
        "id_rsa": 4,
        "id_dsa": 5,
    ]

    private static let ignoredNames: Set<String> = [
        "config", "authorized_keys", "known_hosts", "known_hosts.old",
        "environment", "rc", "moduli",
    ]

    static func load(directory: String = "~/.ssh") -> [SSHPrivateKey] {
        let expanded = NSString(string: directory).expandingTildeInPath
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: expanded) else {
            return []
        }

        var keys: [SSHPrivateKey] = []
        for name in names {
            if name.hasPrefix(".") || name.hasSuffix(".pub") { continue }
            if ignoredNames.contains(name) || name.hasPrefix("known_hosts") { continue }
            let full = (expanded as NSString).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            // Well-known names stay visible even when the header can't be read, so a
            // permission error surfaces at test time instead of the key vanishing.
            let preferred = preferredRank[name] != nil || name.hasPrefix("id_")
            guard preferred || looksLikePrivateKey(at: full) else { continue }
            keys.append(SSHPrivateKey(path: shortenHome(full)))
        }

        return keys.sorted { lhs, rhs in
            let left = preferredRank[lhs.filename] ?? Int.max
            let right = preferredRank[rhs.filename] ?? Int.max
            if left != right { return left < right }
            return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
        }
    }

    private static func looksLikePrivateKey(at path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let header: Data?
        do {
            header = try handle.read(upToCount: 96)
        } catch {
            return false
        }
        guard let header, let text = String(data: header, encoding: .utf8) else { return false }
        return text.contains("PRIVATE KEY")
    }

    private static func shortenHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        let prefix = home.hasSuffix("/") ? home : home + "/"
        guard path.hasPrefix(prefix) else { return path }
        return "~/\(path.dropFirst(prefix.count))"
    }
}
