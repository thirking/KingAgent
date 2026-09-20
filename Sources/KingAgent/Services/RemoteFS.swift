import Foundation

struct RemoteFS {
    let ssh: SSHClient
    let profile: HostProfile

    func listDirectory(_ path: String) async throws -> [RemoteFileEntry] {
        let kind = await ssh.shellKind
        let out: String
        switch kind {
        case .powershell:
            out = try await ssh.run(Self.psListScript(path))
        case .unix:
            out = try await ssh.run(Self.unixListScript(path))
        }
        return try Self.decodeListing(out)
    }

    private static func unixListScript(_ path: String) -> String {
        let py = """
        import os,sys,json
        p=os.path.expanduser(sys.argv[1] or '.')
        try:
            names=sorted(os.listdir(p), key=lambda n:(not os.path.isdir(os.path.join(p,n)), n.lower()))
        except Exception as e:
            print(json.dumps({'error':str(e)})); raise SystemExit
        items=[]
        for n in names:
            if n.startswith('.') and n not in ('.env',):
                continue
            fp=os.path.join(p,n)
            try:
                st=os.lstat(fp)
                items.append({'name':n,'path':fp,'isDirectory':os.path.isdir(fp),'size':st.st_size,'modifiedAt':st.st_mtime})
            except Exception:
                pass
        print(json.dumps({'items':items}))
        """
        return "python3 -c \(ShellQuoting.quote(py)) \(ShellQuoting.quote(path))"
    }

    private static func psListScript(_ path: String) -> String {
        let p = ShellQuoting.psQuote(path)
        // 行尾不要写 `\`：PowerShell 的续行符是反引号，`\` 会被当成一条待执行的命令。
        return """
        $ErrorActionPreference='Stop'
        $p = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(\(p))
        $items = @(Get-ChildItem -LiteralPath $p -Force -ErrorAction Stop | Where-Object { -not ($_.Name.StartsWith('.') -and $_.Name -ne '.env') } | ForEach-Object {
          [PSCustomObject]@{
            name=$_.Name
            path=$_.FullName
            isDirectory=[bool]$_.PSIsContainer
            size=[int64]$(if($_.PSIsContainer){0}else{$_.Length})
            modifiedAt=[double][DateTimeOffset]::new($_.LastWriteTimeUtc).ToUnixTimeSeconds()
          }
        })
        [PSCustomObject]@{items=$items} | ConvertTo-Json -Compress -Depth 4
        """
    }

    private static func decodeListing(_ raw: String) throws -> [RemoteFileEntry] {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\u{FEFF}") {
            trimmed.removeFirst()
        }
        // PowerShell may prepend Write-Output noise; isolate first JSON object/array.
        if let brace = trimmed.firstIndex(where: { $0 == "{" || $0 == "[" }) {
            trimmed = String(trimmed[brace...])
        }
        guard let data = trimmed.data(using: .utf8) else { return [] }

        struct Item: Decodable {
            var name: String
            var path: String
            var isDirectory: Bool
            var size: Int64
            var modifiedAt: Double?
        }
        struct Payload: Decodable {
            var items: [Item]?
            var error: String?
        }

        func mapItems(_ items: [Item]) -> [RemoteFileEntry] {
            items.map {
                RemoteFileEntry(
                    name: $0.name,
                    path: $0.path,
                    isDirectory: $0.isDirectory,
                    size: $0.size,
                    modifiedAt: $0.modifiedAt.map { Date(timeIntervalSince1970: $0) }
                )
            }
        }

        if let payload = try? JSONDecoder().decode(Payload.self, from: data) {
            if let err = payload.error {
                throw SSHError.commandFailed(exit: 1, stderr: err)
            }
            if let items = payload.items {
                return mapItems(items)
            }
        }
        if let arr = try? JSONDecoder().decode([Item].self, from: data) {
            return mapItems(arr)
        }
        // Single item object
        if let one = try? JSONDecoder().decode(Item.self, from: data) {
            return mapItems([one])
        }
        throw SSHError.commandFailed(exit: 1, stderr: "无法解析目录列表: \(trimmed.prefix(200))")
    }

    func readFile(_ path: String) async throws -> String {
        let kind = await ssh.shellKind
        switch kind {
        case .powershell:
            return try await ssh.run(
                "Get-Content -LiteralPath \(ShellQuoting.psQuote(path)) -Raw -Encoding UTF8",
                timeout: 120
            )
        case .unix:
            let py = """
            import os,sys
            p=os.path.expanduser(sys.argv[1])
            with open(p,'rb') as f:
                data=f.read()
            print(data.decode('utf-8', errors='replace'), end='')
            """
            let remote = "python3 -c \(ShellQuoting.quote(py)) \(ShellQuoting.quote(path))"
            return try await ssh.run(remote, timeout: 120)
        }
    }

    func writeFile(_ path: String, content: String) async throws {
        let b64 = Data(content.utf8).base64EncodedString()
        let kind = await ssh.shellKind
        switch kind {
        case .powershell:
            let script = """
            $p = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(\(ShellQuoting.psQuote(path)))
            $dir = Split-Path -Parent $p
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            [IO.File]::WriteAllBytes($p, [Convert]::FromBase64String(\(ShellQuoting.psQuote(b64))))
            """
            try await ssh.run(script, timeout: 120)
        case .unix:
            let remote = "python3 -c \(ShellQuoting.quote("""
            import os,sys,base64
            p=os.path.expanduser(sys.argv[1])
            data=base64.b64decode(sys.argv[2])
            os.makedirs(os.path.dirname(p) or '.', exist_ok=True)
            tmp=p+'.kingagent.tmp'
            open(tmp,'wb').write(data)
            os.replace(tmp,p)
            """)) \(ShellQuoting.quote(path)) \(ShellQuoting.quote(b64))"
            try await ssh.run(remote, timeout: 120)
        }
    }

    func homeDirectory() async throws -> String {
        let kind = await ssh.shellKind
        let cmd = kind == .powershell ? "Write-Output $HOME" : "printf '%s' \"$HOME\""
        let out = try await ssh.run(cmd)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first ?? out
    }

    func expandPath(_ path: String) async throws -> String {
        if path.hasPrefix("~") || path.isEmpty {
            let home = try await homeDirectory()
            return Self.expandingTilde(path, home: home)
        }
        return path
    }

    /// 展开 `~` 的纯函数形式，不碰远端。缓存了 home 目录的地方用它，省掉一次 SSH 往返。
    /// 口径必须与 `expandPath` 完全一致。
    static func expandingTilde(_ path: String, home: String) -> String {
        guard path.hasPrefix("~") || path.isEmpty else { return path }
        if path == "~" || path.isEmpty { return home }
        guard path.hasPrefix("~/") else { return path }
        let rest = String(path.dropFirst(2))
        if home.contains("\\") || home.contains(":") {
            return home + "\\" + rest.replacingOccurrences(of: "/", with: "\\")
        }
        return home + "/" + rest
    }
}
