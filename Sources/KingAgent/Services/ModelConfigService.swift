import Foundation

struct ModelConfigService {
    let ssh: SSHClient
    let profile: AgentKind

    /// Built-in catalogs + remote discovery.
    static func knownModels(for kind: AgentKind) -> [String] {
        switch kind {
        case .claude:
            return [
                "claude-opus-4-8",
                "claude-sonnet-4-6",
                "claude-haiku-4-5",
                "opus",
                "sonnet",
                "haiku",
            ]
        case .grok:
            return ["grok-4.6", "grok-4.5"]
        case .codex:
            return ["gpt-5.1-codex", "gpt-5-codex", "o4-mini"]
        case .shell:
            return []
        }
    }

    func loadSnapshot() async throws -> RemoteModelSnapshot {
        switch profile {
        case .claude:
            return try await loadClaude()
        case .grok:
            return try await loadGrok()
        case .codex:
            return try await loadCodex()
        case .shell:
            return RemoteModelSnapshot(
                agentKind: .shell,
                currentModel: "",
                availableModels: [],
                configPath: "",
                rawConfig: ""
            )
        }
    }

    func applyModel(_ model: String) async throws {
        switch profile {
        case .claude:
            try await applyClaude(model)
        case .grok:
            try await applyGrok(model)
        case .codex:
            try await applyCodex(model)
        case .shell:
            break
        }
    }

    // MARK: - Claude

    private func loadClaude() async throws -> RemoteModelSnapshot {
        let path = "~/.claude/settings.json"
        var raw = ""
        var current = ""
        do {
            raw = try await readText(path)
            current = extractJSONString(raw, key: "model") ?? ""
        } catch {
            raw = "{}"
        }
        var models = Self.knownModels(for: .claude)
        if !current.isEmpty && !models.contains(current) {
            models.insert(current, at: 0)
        }
        return RemoteModelSnapshot(
            agentKind: .claude,
            currentModel: current,
            availableModels: models,
            configPath: path,
            rawConfig: raw
        )
    }

    private func applyClaude(_ model: String) async throws {
        let py = """
        import json, os, sys
        model = sys.argv[1]
        path = os.path.expanduser('~/.claude/settings.json')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        data = {}
        if os.path.exists(path):
            try:
                with open(path) as f:
                    data = json.load(f) or {}
            except Exception:
                data = {}
        if not isinstance(data, dict):
            data = {}
        data['model'] = model
        with open(path, 'w') as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write('\\n')
        print(path)
        """
        _ = try await runPython(py, args: [model])
    }

    // MARK: - Grok

    private func loadGrok() async throws -> RemoteModelSnapshot {
        let path = "~/.grok/config.toml"
        var raw = ""
        var current = ""
        do {
            raw = try await readText(path)
            current = extractTomlModelsDefault(raw) ?? ""
        } catch {
            raw = ""
        }
        // Prefer remote catalog if available
        var models = Self.knownModels(for: .grok)
        if let remoteList = try? await discoverGrokModels(), !remoteList.isEmpty {
            models = remoteList
        }
        if !current.isEmpty && !models.contains(current) {
            models.insert(current, at: 0)
        }
        return RemoteModelSnapshot(
            agentKind: .grok,
            currentModel: current,
            availableModels: models,
            configPath: path,
            rawConfig: raw
        )
    }

    private func discoverGrokModels() async throws -> [String]? {
        let kind = await ssh.shellKind
        let out = try await ssh.run(
            kind == .powershell
                ? "if (Get-Command grok -ErrorAction SilentlyContinue) { grok models 2>$null }"
                : "command -v grok >/dev/null && grok models 2>/dev/null || true"
        )
        var names: [String] = []
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("* ") || t.hasPrefix("- ") {
                var name = t.dropFirst(2).trimmingCharacters(in: .whitespaces)
                if let idx = name.firstIndex(of: " ") {
                    name = String(name[..<idx])
                }
                if !name.isEmpty { names.append(name) }
            }
        }
        return names.isEmpty ? nil : names
    }

    private func applyGrok(_ model: String) async throws {
        let py = """
        import os, re, sys
        model = sys.argv[1]
        path = os.path.expanduser('~/.grok/config.toml')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        text = open(path).read() if os.path.exists(path) else ''
        if re.search(r'(?m)^\\[models\\]', text):
            # replace default inside [models] section
            def repl_section(m):
                body = m.group(0)
                if re.search(r'(?m)^default\\s*=', body):
                    body = re.sub(r'(?m)^default\\s*=.*$', f'default = "{model}"', body, count=1)
                else:
                    body = body.rstrip() + f'\\ndefault = "{model}"\\n'
                return body
            text = re.sub(r'(?ms)^\\[models\\].*?(?=^\\[|\\Z)', repl_section, text)
        else:
            if text and not text.endswith('\\n'):
                text += '\\n'
            text += f'\\n[models]\\ndefault = "{model}"\\n'
        tmp = path + '.kingagent.tmp'
        open(tmp, 'w').write(text)
        os.replace(tmp, path)
        print(path)
        """
        _ = try await runPython(py, args: [model])
    }

    // MARK: - Codex

    private func loadCodex() async throws -> RemoteModelSnapshot {
        let path = "~/.codex/config.toml"
        var raw = ""
        var current = ""
        do {
            raw = try await readText(path)
            current = extractTomlKey(raw, key: "model") ?? ""
        } catch {
            raw = ""
        }
        var models = Self.knownModels(for: .codex)
        if !current.isEmpty && !models.contains(current) {
            models.insert(current, at: 0)
        }
        return RemoteModelSnapshot(
            agentKind: .codex,
            currentModel: current,
            availableModels: models,
            configPath: path,
            rawConfig: raw
        )
    }

    private func applyCodex(_ model: String) async throws {
        let py = """
        import os, re, sys
        model = sys.argv[1]
        path = os.path.expanduser('~/.codex/config.toml')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        text = open(path).read() if os.path.exists(path) else ''
        if re.search(r'(?m)^model\\s*=', text):
            text = re.sub(r'(?m)^model\\s*=.*$', f'model = "{model}"', text, count=1)
        else:
            if text and not text.endswith('\\n'):
                text += '\\n'
            text += f'\\nmodel = "{model}"\\n'
        tmp = path + '.kingagent.tmp'
        open(tmp, 'w').write(text)
        os.replace(tmp, path)
        print(path)
        """
        _ = try await runPython(py, args: [model])
    }

    // MARK: - helpers

    private func readText(_ path: String) async throws -> String {
        let kind = await ssh.shellKind
        switch kind {
        case .powershell:
            return try await ssh.run(
                "if (Test-Path -LiteralPath \(ShellQuoting.psQuote(path))) { Get-Content -LiteralPath \(ShellQuoting.psQuote(path)) -Raw }"
            )
        case .unix:
            let py = """
            import os,sys
            p=os.path.expanduser(sys.argv[1])
            if not os.path.exists(p):
                print('', end='')
                raise SystemExit
            with open(p,'rb') as f:
                print(f.read().decode('utf-8', errors='replace'), end='')
            """
            let remote = "python3 -c \(ShellQuoting.quote(py)) \(ShellQuoting.quote(path))"
            return try await ssh.run(remote)
        }
    }

    /// Prefer python3 on unix; try python/py on PowerShell hosts.
    private func runPython(_ py: String, args: [String] = []) async throws -> String {
        let kind = await ssh.shellKind
        let argStr = args.map { kind == .powershell ? ShellQuoting.psQuote($0) : ShellQuoting.quote($0) }.joined(separator: " ")
        let pyArg = kind == .powershell ? ShellQuoting.psQuote(py) : ShellQuoting.quote(py)
        if kind == .powershell {
            // Windows OpenSSH → PowerShell; try python then py
            let script = """
            $ErrorActionPreference='Stop'; \
            if (Get-Command python -ErrorAction SilentlyContinue) { python -c \(pyArg) \(argStr) } \
            elseif (Get-Command py -ErrorAction SilentlyContinue) { py -3 -c \(pyArg) \(argStr) } \
            else { Write-Error 'python not found on remote' }
            """
            return try await ssh.run(script)
        }
        return try await ssh.run("python3 -c \(pyArg) \(argStr)")
    }

    private func extractJSONString(_ json: String, key: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = obj[key] as? String else { return nil }
        return value
    }

    private func extractTomlModelsDefault(_ toml: String) -> String? {
        // Find [models] section then default = "..."
        let lines = toml.components(separatedBy: .newlines)
        var inModels = false
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") {
                inModels = (t == "[models]" || t.hasPrefix("[models]"))
                continue
            }
            guard inModels else { continue }
            if t.hasPrefix("default") {
                if let range = t.range(of: #"default\s*=\s*"([^"]+)""#, options: .regularExpression) {
                    let s = String(t[range])
                    if let q1 = s.firstIndex(of: "\""), let q2 = s.lastIndex(of: "\""), q1 < q2 {
                        return String(s[s.index(after: q1)..<q2])
                    }
                }
            }
        }
        return nil
    }

    private func extractTomlKey(_ toml: String, key: String) -> String? {
        for line in toml.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("\(key)") else { continue }
            if let range = t.range(of: #"\#(key)\s*=\s*"([^"]+)""#, options: .regularExpression) {
                let s = String(t[range])
                if let q1 = s.firstIndex(of: "\""), let q2 = s.lastIndex(of: "\""), q1 < q2 {
                    return String(s[s.index(after: q1)..<q2])
                }
            }
        }
        return nil
    }
}
