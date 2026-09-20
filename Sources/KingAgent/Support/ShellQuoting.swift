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

    /// 把主机上配置的 `KEY=VALUE` 列表转成远端命令前缀（多条用分号或换行分隔）。
    /// 分号同时是分隔符，所以 value 里不能带分号；代理地址这类值不受影响。
    ///
    /// key 必须是合法变量名：这个字符串最终拼进远端 shell，放行 `;` 或 `$()` 就等于
    /// 让一段配置内容变成任意命令。value 走正常的引号规则。
    static func environmentPrefix(_ spec: String?, kind: RemoteShellKind) -> String {
        guard let spec, !spec.isEmpty else { return "" }
        var out = ""
        for raw in spec.split(whereSeparator: { $0 == "\n" || $0 == ";" }) {
            let item = raw.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty, !item.hasPrefix("#") else { continue }
            guard let eq = item.firstIndex(of: "=") else { continue }
            let key = String(item[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard isValidEnvironmentKey(key) else { continue }
            switch kind {
            case .unix:
                out += "export \(key)=\(quote(value)); "
            case .powershell:
                out += "$env:\(key) = \(psQuote(value)); "
            }
        }
        return out
    }

    private static func isValidEnvironmentKey(_ key: String) -> Bool {
        guard let first = key.first, first.isASCII, first.isLetter || first == "_" else { return false }
        return key.dropFirst().allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")
        }
    }

    /// 代理前缀：HTTPS_PROXY + ALL_PROXY（reqwest 只认这两个就够，覆盖 http 与 https）。
    ///
    /// 值走 `environmentPrefix` 的引号规则，拼进远端 shell 不会注入；`;` 与换行在那里
    /// 是条目分隔符，值里带了会被截断——代理地址不含这些，可接受。
    static func proxyPrefix(_ url: String?, kind: RemoteShellKind) -> String {
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "" }
        return environmentPrefix("HTTPS_PROXY=\(trimmed)\nALL_PROXY=\(trimmed)", kind: kind)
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

    /// `cd` 到路径再把绝对路径打出来：返回的就是远端自己认的那个目录。
    /// 调用方手上有项目路径但还没展开 `~` 时用它，比先问 home 目录再拼少一次往返。
    /// 依赖 `cdCommand` 已经对路径做过引号处理，这里只负责拼上取路径的那半句。
    static func cdPwdCommand(for path: String, kind: RemoteShellKind) -> String? {
        guard let cd = cdCommand(for: path, kind: kind) else { return nil }
        switch kind {
        case .unix:
            return cd + " && pwd -P"
        case .powershell:
            return cd + "; (Get-Location).Path"
        }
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
