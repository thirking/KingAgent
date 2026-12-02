import Foundation

struct AgentModelCatalog {
    let ssh: SSHClient
    let workdir: String?

    struct Model: Identifiable {
        let id: String
        let title: String
        var efforts: [ThinkingEffort]? = nil
    }

    private struct CodexCatalog: Decodable {
        struct Entry: Decodable {
            struct Level: Decodable { let effort: String }
            let slug: String
            let displayName: String?
            let visibility: String?
            let supportedReasoningLevels: [Level]?
        }
        let models: [Entry]
    }

    private struct ClaudeCache: Decodable {
        struct Entry: Decodable {
            let id: String
            let displayName: String?
        }
        let models: [Entry]
    }

    func models(for agent: AgentKind) async throws -> [Model] {
        let models: [Model]
        switch agent {
        case .codex:
            let output = try await runCLI("codex debug models")
            guard let catalog = try? Self.decode(CodexCatalog.self, output) else {
                throw SSHError.processFailed("无法读取 Codex 模型目录")
            }
            models = catalog.models.filter { $0.visibility == nil || $0.visibility == "list" }.map { entry in
                var seen = Set<ThinkingEffort>()
                let efforts = entry.supportedReasoningLevels?
                    .compactMap { ThinkingEffort(rawValue: $0.effort) }
                    .filter { $0.isSupported(by: .codex) && seen.insert($0).inserted }
                return Model(id: entry.slug, title: Self.title(entry.displayName, id: entry.slug), efforts: efforts)
            }
        case .grok:
            let output = try await runCLI("grok --no-auto-update models")
            let lines = ANSI.strip(output).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let header = lines.firstIndex(of: "Available models:") else {
                throw SSHError.processFailed("无法读取 Grok 模型目录")
            }
            models = lines.dropFirst(header + 1).compactMap { line in
                guard line.hasPrefix("- ") || line.hasPrefix("* "),
                      let id = line.dropFirst(2).split(whereSeparator: \.isWhitespace).first else { return nil }
                return Model(id: String(id), title: String(id))
            }
        case .claude:
            // “使用默认模型”行已提供 default，列表内不重复。
            let aliases = AgentKind.claudeModelAliases.dropFirst().map { Model(id: $0, title: $0) }
            let cache = try? await claudeGatewayCache()
            models = aliases + (cache?.models ?? []).filter { $0.id != "default" }.map {
                Model(id: $0.id, title: Self.title($0.displayName, id: $0.id))
            }
        }
        var seen = Set<String>()
        return models.filter { AgentKind.isValidModelID($0.id) && seen.insert($0.id).inserted }
    }

    func thinkingEfforts(for agent: AgentKind, modelID: String?) async -> [ThinkingEffort] {
        switch agent {
        case .claude:
            return [.low, .medium, .high, .xhigh, .max]
        case .grok:
            return [.none, .minimal, .low, .medium, .high, .xhigh, .max]
        case .codex:
            if let modelID,
               let model = try? await models(for: .codex).first(where: { $0.id == modelID }),
               let efforts = model.efforts {
                return efforts
            }
            // The configured default or a manual ID may not be in the experimental catalog.
            return [.none, .minimal, .low, .medium, .high, .xhigh, .max, .ultra]
        }
    }

    private func runCLI(_ command: String) async throws -> String {
        let suffix = await ssh.shellKind == .powershell ? "; exit $LASTEXITCODE" : ""
        return try await ssh.run(command + suffix, cwd: workdir, timeout: 15)
    }

    private func claudeGatewayCache() async throws -> ClaudeCache {
        let command: String
        switch await ssh.shellKind {
        case .unix:
            command = #"""
            cache="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/cache/gateway-models.json"
            if [ -f "$cache" ]; then cat "$cache"; fi
            """#
        case .powershell:
            command = """
            $claudeDir = $env:CLAUDE_CONFIG_DIR
            if (!$claudeDir) { $claudeDir = Join-Path $HOME '.claude' }
            $cache = Join-Path $claudeDir 'cache/gateway-models.json'
            if (Test-Path -LiteralPath $cache -PathType Leaf) {
                Get-Content -LiteralPath $cache -Raw -Encoding UTF8
            }
            """
        }
        let output = try await ssh.run(command, timeout: 5)
        return try Self.decode(ClaudeCache.self, output)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ output: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: Data(output.utf8))
    }

    private static func title(_ displayName: String?, id: String) -> String {
        displayName.flatMap { $0.isEmpty ? nil : $0 } ?? id
    }
}
