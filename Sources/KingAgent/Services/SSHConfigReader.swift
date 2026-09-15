import Darwin
import Foundation

/// One concrete `Host <alias>` entry from an ssh config file, with the options
/// the system `ssh` would resolve for that alias.
struct SSHConfigHost: Identifiable, Hashable, Sendable {
    var alias: String
    var hostName: String
    var user: String
    var port: Int
    var identityFile: String

    var id: String { alias }
}

enum SSHConfigReader {
    static let defaultPath = "~/.ssh/config"

    /// ssh resolves a relative `Include` against `~/.ssh` for user config
    /// files, no matter where the including file itself lives.
    private static let userConfigDirectory = NSString(string: "~/.ssh").expandingTildeInPath

    /// Concrete host aliases from `path`, in the order the file declares them.
    /// Wildcard patterns (`Host *`, `Host 10.0.*`) name no host of their own, so
    /// they never appear here — they still contribute options to the aliases
    /// declared around them.
    static func loadEntries(from path: String = defaultPath) -> [SSHConfigHost] {
        let configPath = NSString(string: path).expandingTildeInPath

        // Whether an `Include` is read depends on the block enclosing it, which
        // in turn depends on the host being resolved — so the list of aliases
        // has to come from a permissive sweep first, then each candidate is
        // re-resolved strictly and dropped if this config never declares it.
        var sweep = ScanResult()
        scan(path: configPath, alias: nil, into: &sweep)

        var seen = Set<String>()
        var hosts: [SSHConfigHost] = []
        for alias in sweep.aliases where seen.insert(alias).inserted {
            var resolved = ScanResult()
            scan(path: configPath, alias: alias, into: &resolved)
            guard resolved.declared else { continue }
            hosts.append(
                SSHConfigHost(
                    alias: alias,
                    // A missing HostName means the alias doubles as the
                    // hostname, and a missing User means the local account;
                    // both mirror what ssh would do.
                    hostName: resolved.hostName ?? alias,
                    user: resolved.user ?? NSUserName(),
                    port: resolved.port ?? 22,
                    identityFile: resolved.identityFile ?? ""
                )
            )
        }
        return hosts
    }

    // MARK: - Scanning

    private struct ScanResult {
        var aliases: [String] = []
        var hostName: String?
        var user: String?
        var port: Int?
        var identityFile: String?
        var declared = false
    }

    /// Walks a config the way ssh does. With `alias == nil` it only gathers
    /// every concrete alias named anywhere; with an alias it resolves that one
    /// host and records whether the config actually declares it.
    ///
    /// `active` is threaded through recursion because ssh splices an included
    /// file in place: a `Host` line inside an `Include` changes the block that
    /// the lines *after* the `Include` belong to.
    private static func scan(
        path: String,
        alias: String?,
        depth: Int = 0,
        visited: Set<String> = [],
        into result: inout ScanResult
    ) {
        let resolvedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        guard depth < 10,
              !visited.contains(resolvedPath),
              let text = try? String(contentsOfFile: resolvedPath, encoding: .utf8) else {
            return
        }

        var active = true
        for line in text.components(separatedBy: .newlines) {
            let tokens = tokenize(line)
            guard let keyword = tokens.first?.lowercased() else { continue }
            let values = Array(tokens.dropFirst())

            switch keyword {
            case "host":
                let patterns = splitPatterns(values)
                if let alias {
                    active = matches(patterns, alias)
                    if active, patterns.contains(alias) { result.declared = true }
                } else {
                    active = true
                    result.aliases += patterns.filter(isConcreteAlias)
                }
            case "match":
                // A condition we cannot evaluate is treated as never matching;
                // `Match all` is the one form carrying no condition.
                active = alias == nil || values.map { $0.lowercased() } == ["all"]
            case "include":
                // ssh skips an Include whose enclosing block is inactive, so
                // the aliases inside such a file never exist for this host.
                guard active else { continue }
                for pattern in values {
                    for included in expandInclude(pattern) {
                        scan(
                            path: included,
                            alias: alias,
                            depth: depth + 1,
                            visited: visited.union([resolvedPath]),
                            into: &result
                        )
                    }
                }
            default:
                guard alias != nil, active, let value = values.first else { continue }
                apply(keyword, value, into: &result)
            }
        }
    }

    /// ssh takes the first value it finds for a keyword, so an option declared
    /// in an earlier block wins over one in a later, more specific block.
    private static func apply(_ key: String, _ value: String, into result: inout ScanResult) {
        switch key {
        case "hostname": if result.hostName == nil { result.hostName = value }
        case "user": if result.user == nil { result.user = value }
        case "port": if result.port == nil { result.port = Int(value) }
        case "identityfile": if result.identityFile == nil { result.identityFile = value }
        default: break
        }
    }

    private static func matches(_ patterns: [String], _ alias: String) -> Bool {
        var matched = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if globMatches(String(pattern.dropFirst()), alias) { return false }
            } else if globMatches(pattern, alias) {
                matched = true
            }
        }
        return matched
    }

    private static func globMatches(_ pattern: String, _ name: String) -> Bool {
        pattern.withCString { patternPointer in
            name.withCString { namePointer in
                fnmatch(patternPointer, namePointer, 0) == 0
            }
        }
    }

    private static func isConcreteAlias(_ pattern: String) -> Bool {
        !pattern.isEmpty
            && !pattern.hasPrefix("!")
            && !pattern.contains("*")
            && !pattern.contains("?")
            && !pattern.contains("[")
    }

    private static func expandInclude(_ pattern: String) -> [String] {
        let expanded = NSString(string: pattern).expandingTildeInPath
        let path = expanded.hasPrefix("/")
            ? expanded
            : (userConfigDirectory as NSString).appendingPathComponent(expanded)

        var matches = glob_t()
        defer { globfree(&matches) }
        guard Darwin.glob(path, 0, nil, &matches) == 0 else { return [] }

        return (0 ..< Int(matches.gl_pathc)).compactMap { index in
            matches.gl_pathv[index].map { String(cString: $0) }
        }
    }

    private static func splitPatterns(_ values: [String]) -> [String] {
        values
            .flatMap { $0.split(separator: ",").map(String.init) }
            .filter { !$0.isEmpty }
    }

    private static func tokenize(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var started = false
        var quoted = false

        for character in line {
            if character == "\"" {
                quoted.toggle()
                started = true
                continue
            }
            // `#` only opens a comment at the start of a word, so a `#` inside
            // a path such as `~/.ssh/known_hosts#1` survives.
            if !quoted, character == "#", !started { break }
            if !quoted, character == " " || character == "\t" {
                if started {
                    tokens.append(current)
                    current = ""
                    started = false
                }
                continue
            }
            current.append(character)
            started = true
        }
        if started { tokens.append(current) }
        return tokens
    }
}
