import Foundation

enum RemoteShellKind: String, Sendable {
    case unix
    case powershell
}

enum ShellQuoting {
    /// Single-quote a string for POSIX shells, safe for embedding in remote commands.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// PowerShell single-quoted string ('' escapes a quote).
    static func psQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    static func join(_ parts: [String]) -> String {
        parts.map(quote).joined(separator: " ")
    }

    /// Prefix that puts common agent CLI locations on PATH for non-interactive ssh.
    static let agentPathPrefix = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "

    /// Windows/PowerShell PATH prefix + UTF-8 console (GBK hosts otherwise break JSON).
    static let psPathPrefix =
        "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); " +
        "$OutputEncoding = [System.Text.UTF8Encoding]::new($false); " +
        "$env:Path = \"$env:USERPROFILE\\.local\\bin;C:\\Program Files\\nodejs;C:\\Program Files\\Git\\cmd;$env:Path\"; "

    static func wrapLoginShell(_ script: String, kind: RemoteShellKind) -> String {
        switch kind {
        case .unix:
            return "bash -lc \(quote(agentPathPrefix + script))"
        case .powershell:
            // Windows OpenSSH DefaultShell is already PowerShell — pass script through.
            return psPathPrefix + script
        }
    }

    /// Change directory for the remote shell, without a trailing separator: usable as a
    /// prefix for another command and as the line typed into an interactive terminal.
    static func cdCommand(for path: String, kind: RemoteShellKind) -> String? {
        let p = path.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty else { return nil }
        switch kind {
        case .unix:
            if p == "~" {
                return "cd"
            }
            if p.hasPrefix("~/") {
                let rest = String(p.dropFirst(2))
                return "cd \"$HOME\"/\(quote(rest))"
            }
            return "cd \(quote(p))"
        case .powershell:
            if p == "~" {
                return "Set-Location $HOME"
            }
            if p.hasPrefix("~/") {
                let rest = String(p.dropFirst(2)).replacingOccurrences(of: "/", with: "\\")
                return "Set-Location (Join-Path $HOME \(psQuote(rest)))"
            }
            return "Set-Location -LiteralPath \(psQuote(p))"
        }
    }

    /// Build a remote `cd` prefix. Leading `~` must expand via the shell, so it is not single-quoted.
    static func cdPrefix(for path: String, kind: RemoteShellKind) -> String? {
        guard let cmd = cdCommand(for: path, kind: kind) else { return nil }
        return cmd + (kind == .unix ? " && " : "; ")
    }
}

enum ANSI {
    static func strip(_ input: String) -> String {
        var out = ""
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i]
            if ch == "\u{1B}" {
                var j = input.index(after: i)
                guard j < input.endIndex else { break }
                if input[j] == "[" {
                    j = input.index(after: j)
                    while j < input.endIndex {
                        let c = input[j]
                        j = input.index(after: j)
                        if c.isLetter || c == "~" { break }
                    }
                    i = j
                    continue
                } else if input[j] == "]" {
                    // OSC ... BEL or ST
                    j = input.index(after: j)
                    while j < input.endIndex {
                        let c = input[j]
                        j = input.index(after: j)
                        if c == "\u{07}" { break }
                        if c == "\u{1B}", j < input.endIndex, input[j] == "\\" {
                            j = input.index(after: j)
                            break
                        }
                    }
                    i = j
                    continue
                } else {
                    i = input.index(after: i)
                    continue
                }
            }
            out.append(ch)
            i = input.index(after: i)
        }
        return out
    }
}
