import Foundation

/// Magpie runs under the same SSH account as the Agent CLI.
struct Magpie {
    let ssh: SSHClient

    struct AgentDefaults: Equatable {
        let model: String
        let effort: String
    }

    struct Model: Decodable, Identifiable, Sendable {
        private struct ReasoningLevel: Decodable { let effort: String }

        let id: String
        let displayName: String?
        private let reasoningLevels: [String]?
        private let supportedReasoningLevels: [ReasoningLevel]?

        var title: String { displayName.flatMap { $0.isEmpty ? nil : $0 } ?? id }

        func efforts(for agent: AgentKind) -> [ThinkingEffort] {
            let levels = reasoningLevels ?? supportedReasoningLevels?.map(\.effort) ?? []
            var seen: Set<ThinkingEffort> = []
            return levels.compactMap(ThinkingEffort.init(rawValue:))
                .filter { $0.isSupported(by: agent) && seen.insert($0).inserted }
        }

        private enum CodingKeys: String, CodingKey {
            case id
            case displayName = "display_name"
            case reasoningLevels = "reasoning_levels"
            case supportedReasoningLevels = "supported_reasoning_levels"
        }
    }

    struct ClaudeSettings: Decodable {
        struct Environment: Decodable {
            let modelCapabilities: String?

            private enum CodingKeys: String, CodingKey {
                case modelCapabilities = "CLAUDE_CODE_MODEL_CAPABILITIES"
            }
        }

        let model: String
        let env: Environment?
    }

    private struct Catalog: Decodable {
        let data: [Model]
    }

    private struct GatewayStatus: Decodable {
        let running: Bool
        let url: URL
    }

    func models(for agent: AgentKind) async throws -> [Model] {
        let url = try await localGateway().appending(path: "v1/models")
        let kind = await ssh.shellKind
        let command = kind == .powershell ? "& curl.exe" : "curl"
        let quote = kind == .powershell ? ShellQuoting.psQuote : ShellQuoting.quote
        let exitCode = kind == .powershell ? "; exit $LASTEXITCODE" : ""
        let output = try await ssh.run(
            "\(command) --noproxy '*' -fsS --max-time 10 -H 'Authorization: Bearer magpie-\(agent.rawValue)' "
                + quote(url.absoluteString) + exitCode
        )
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: Data(output.utf8)) else {
            throw SSHError.processFailed("无法读取 Magpie 模型列表")
        }
        var seen: Set<String> = []
        return catalog.data.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    func thinkingEfforts(for agent: AgentKind, modelID: String?) async throws -> [ThinkingEffort]? {
        let id: String
        if let modelID {
            id = modelID
        } else {
            let defaults = try await agentDefaults(for: agent)
            id = defaults.model
        }
        var candidates = [id]
        if modelID == nil {
            switch agent {
            case .claude:
                if id.hasSuffix("[1m]") { candidates.insert(String(id.dropLast(4)), at: 0) }
                candidates += ["claude/" + id, "anthropic/" + id]
            case .grok:
                if id.hasPrefix("magpie/") { candidates.insert(String(id.dropFirst(7)), at: 0) }
                candidates.append("grok/" + id)
            case .codex:
                candidates += ["codex/" + id, "openai/" + id]
            }
        }
        let catalog = try await models(for: agent)
        for candidate in candidates {
            if let model = catalog.first(where: { $0.id == candidate }) {
                return model.efforts(for: agent)
            }
        }
        return nil
    }

    /// Magpie supplies the CLI model spelling and the capabilities Claude uses to send effort.
    ///
    /// The first argument is the agent name. `magpie agent …` fails with
    /// `unknown agent "agent"`; Claude's command is `magpie claude config`.
    func claudeSettings(for id: String, gateway: URL) async throws -> ClaudeSettings {
        struct GeneratedConfig: Decodable {
            struct File: Decodable { let path: String; let content: String }
            let model: String
            let files: [File]
        }
        let output = try await run { cli, kind in
            let quote = kind == .powershell ? ShellQuoting.psQuote : ShellQuoting.quote
            let exitCode = kind == .powershell ? "; exit $LASTEXITCODE" : ""
            return "\(cli) claude config --gateway \(quote(gateway.absoluteString))"
                + " --key magpie-claude \(quote("--model=" + id)) --json" + exitCode
        }
        let config = try JSONDecoder().decode(GeneratedConfig.self, from: Data(output.utf8))
        guard config.model == id, let file = config.files.first(where: { $0.path.hasSuffix("settings.json") }) else {
            throw SSHError.processFailed("Magpie 未返回 Claude Code 模型配置")
        }
        return try JSONDecoder().decode(ClaudeSettings.self, from: Data(file.content.utf8))
    }

    func agentDefaults(for agent: AgentKind) async throws -> AgentDefaults {
        let output = try await run { cli, kind in
            let model = "\(cli) \(agent.rawValue) model"
            let effort = "\(cli) \(agent.rawValue) effort"
            switch kind {
            case .unix:
                return "\(model) && \(effort)"
            case .powershell:
                return "\(model); if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; \(effort); exit $LASTEXITCODE"
            }
        }
        let prefix = agent.displayName + " "
        let lines = ANSI.strip(output).split(whereSeparator: \.isNewline)
        func value(_ field: String) -> String? {
            let label = prefix + field + " "
            guard let line = lines.last(where: { $0.hasPrefix(label) }) else { return nil }
            let value = line.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
            return value == "default" ? "" : value
        }
        guard let model = value("model"), let effort = value("effort") else {
            throw SSHError.processFailed("无法读取 Magpie 的 \(agent.displayName) 设置")
        }
        return AgentDefaults(model: model, effort: effort)
    }

    /// Claude Code may need the alias written by Magpie rather than its catalog ID.
    func claudeLaunchModel() async throws -> String? {
        let script: String
        switch await ssh.shellKind {
        case .unix:
            let python = """
            import json, os, pathlib
            home = pathlib.Path(os.environ.get("CLAUDE_CONFIG_DIR") or pathlib.Path.home() / ".claude")
            path = home / "settings.json"
            if path.is_file():
                model = json.loads(path.read_text(encoding="utf-8-sig")).get("model")
                if isinstance(model, str):
                    print(model)
            """
            script = "python3 -c \(ShellQuoting.quote(python))"
        case .powershell:
            script = """
            $claudeDir = $env:CLAUDE_CONFIG_DIR
            if (!$claudeDir) { $claudeDir = Join-Path $HOME '.claude' }
            $settingsPath = Join-Path $claudeDir 'settings.json'
            if (Test-Path -LiteralPath $settingsPath -PathType Leaf) {
                (Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json).model
            }
            """
        }
        let model = try await ssh.run(script).trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty ? nil : model
    }

    func localGateway() async throws -> URL {
        let output = try await run { cli, kind in
            "\(cli) status --json" + (kind == .powershell ? "; exit $LASTEXITCODE" : "")
        }
        guard let status = try? JSONDecoder().decode(GatewayStatus.self, from: Data(output.utf8)),
              status.running, status.url.scheme == "http",
              let host = status.url.host, ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host),
              status.url.user == nil, status.url.password == nil,
              status.url.path.isEmpty || status.url.path == "/",
              status.url.query == nil, status.url.fragment == nil else {
            throw SSHError.processFailed("请在远端启动 Magpie 网关")
        }
        return status.url
    }

    private func run(_ command: (String, RemoteShellKind) -> String) async throws -> String {
        let kind = await ssh.shellKind
        let script: String
        switch kind {
        case .unix:
            script = """
            magpie_bin=$(command -v magpie) || magpie_bin=/Applications/magpie.app/Contents/MacOS/magpie
            [ -x "$magpie_bin" ] || { echo '远端未找到 Magpie CLI' >&2; exit 127; }
            \(command("\"$magpie_bin\"", kind))
            """
        case .powershell:
            script = """
            $magpieBin = Get-Command magpie -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if (!$magpieBin) { Write-Error '远端未找到 Magpie CLI'; exit 127 }
            \(command("& $magpieBin.Source", kind))
            """
        }
        return try await ssh.run(script)
    }
}
