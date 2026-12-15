import Foundation

struct AgentModelCatalog {
    let ssh: SSHClient
    let workdir: String?

    static let claudeInitializeRequestID = "1"
    static let claudeInitializeRequest =
        #"{"type":"control_request","request_id":"1","request":{"subtype":"initialize"}}"# + "\n"
    static let claudeInitializeTimeout: TimeInterval = 9

    static let claudeInitializePrimaryFlags = [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
        "--no-session-persistence",
        "--strict-mcp-config",
    ]

    static let claudeInitializeFallbackFlags = [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
    ]

    /// PowerShell 中命令缺失时 `$LASTEXITCODE` 为 `$null`，直接 `exit $LASTEXITCODE` 会返回 0。
    static let powerShellExitSuffix =
        "; if ($null -ne $LASTEXITCODE) { exit $LASTEXITCODE } elseif (-not $?) { exit 1 }"

    struct Model: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        var efforts: [ThinkingEffort]? = nil
    }

    private struct ClaudeControlResponse: Decodable {
        struct Payload: Decodable {
            struct Inner: Decodable {
                let models: [Entry]?
            }
            let subtype: String?
            let requestId: String?
            let response: Inner?
        }

        struct Entry: Decodable {
            let value: String?
            let displayName: String?
            let resolvedModel: String?
            let supportsEffort: Bool?
            let supportedEffortLevels: [String]?
        }

        let type: String?
        let response: Payload?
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
            models = try await claudeModels()
        }
        var seen = Set<String>()
        return models.filter { AgentKind.isValidModelID($0.id) && seen.insert($0.id).inserted }
    }

    func thinkingEfforts(for agent: AgentKind, modelID: String?) async -> [ThinkingEffort] {
        switch agent {
        case .claude:
            if let modelID,
               let model = try? await models(for: .claude).first(where: { $0.id == modelID }),
               let efforts = model.efforts {
                return efforts
            }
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

    static func claudeInitializeCommand(flags: [String], kind: RemoteShellKind) -> String {
        let quote = kind == .powershell ? ShellQuoting.psQuote : ShellQuoting.quote
        let args = flags.map(quote).joined(separator: " ")
        let command = args.isEmpty ? "claude" : "claude \(args)"
        return kind == .powershell ? command + powerShellExitSuffix : command
    }

    static func parseClaudeInitializeModels(_ output: String) -> [Model] {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("{") else { continue }
            guard let frame = try? decode(ClaudeControlResponse.self, line),
                  frame.type == "control_response",
                  let payload = frame.response,
                  payload.subtype == "success",
                  payload.requestId == nil || payload.requestId == claudeInitializeRequestID,
                  let entries = payload.response?.models else {
                continue
            }
            return extractClaudeModels(from: entries)
        }
        return []
    }

    static func shouldRetryClaudeInitializeWithFallbackFlags(after error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let sshError = error as? SSHError else { return false }
        switch sshError {
        case .timeout, .notConnected:
            return false
        case .commandFailed(let exit, let stderr):
            if exit == 127 || exit == 255 || looksLikeMissingCommand(stderr) {
                return false
            }
            return true
        case .processFailed(let message):
            return !looksLikeMissingCommand(message)
        }
    }

    static func looksLikeUnknownOption(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("unknown option")
            || lower.contains("unrecognized option")
            || lower.contains("unexpected argument")
            || lower.contains("--strict-mcp-config")
            || lower.contains("--no-session-persistence")
    }

    private static func looksLikeMissingCommand(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("command not found")
            || lower.contains("is not recognized as")
    }

    private static func extractClaudeModels(from entries: [ClaudeControlResponse.Entry]) -> [Model] {
        let explicitIDs = Set(entries.compactMap { entry -> String? in
            guard let value = entry.value,
                  value != "default",
                  AgentKind.isValidModelID(value) else {
                return nil
            }
            return value
        })

        var result: [Model] = []
        var seen = Set<String>()

        for entry in entries {
            guard let value = entry.value,
                  value != "default",
                  AgentKind.isValidModelID(value) else {
                continue
            }
            let efforts = claudeEfforts(
                supportsEffort: entry.supportsEffort,
                supportedEffortLevels: entry.supportedEffortLevels
            )
            if seen.insert(value).inserted {
                result.append(Model(
                    id: value,
                    title: title(entry.displayName, id: value),
                    efforts: efforts
                ))
            }
            if let resolved = entry.resolvedModel,
               resolved != value,
               resolved != "default",
               AgentKind.isValidModelID(resolved),
               !explicitIDs.contains(resolved),
               seen.insert(resolved).inserted {
                result.append(Model(
                    id: resolved,
                    title: resolved,
                    efforts: efforts
                ))
            }
        }
        return result
    }

    private static func claudeEfforts(
        supportsEffort: Bool?,
        supportedEffortLevels: [String]?
    ) -> [ThinkingEffort]? {
        if supportsEffort == false {
            return []
        }
        guard let levels = supportedEffortLevels else {
            return nil
        }
        var seen = Set<ThinkingEffort>()
        let parsed = levels
            .compactMap { ThinkingEffort(rawValue: $0) }
            .filter { $0.isSupported(by: .claude) && seen.insert($0).inserted }
        if parsed.isEmpty, supportsEffort == true {
            return nil
        }
        return parsed
    }

    private func claudeModels() async throws -> [Model] {
        if let probed = try await probeClaudeInitializeModels(), !probed.isEmpty {
            return probed
        }
        try Task.checkCancellation()
        // “使用默认模型”行已提供 default，列表内不重复。
        let aliases = AgentKind.claudeModelAliases.dropFirst().map { Model(id: $0, title: $0) }
        let cache: ClaudeCache?
        do {
            cache = try await claudeGatewayCache()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            cache = nil
        }
        return aliases + (cache?.models ?? []).filter { $0.id != "default" }.map {
            Model(id: $0.id, title: Self.title($0.displayName, id: $0.id))
        }
    }

    private func probeClaudeInitializeModels() async throws -> [Model]? {
        try Task.checkCancellation()
        let kind = await ssh.shellKind
        let payload = Data(Self.claudeInitializeRequest.utf8)

        do {
            let output = try await ssh.run(
                Self.claudeInitializeCommand(flags: Self.claudeInitializePrimaryFlags, kind: kind),
                cwd: workdir,
                timeout: Self.claudeInitializeTimeout,
                input: payload
            )
            let parsed = Self.parseClaudeInitializeModels(output)
            if !parsed.isEmpty {
                return parsed
            }
            guard Self.looksLikeUnknownOption(output) else {
                return nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if case SSHError.commandFailed(_, let stderr) = error {
                let parsed = Self.parseClaudeInitializeModels(stderr)
                if !parsed.isEmpty {
                    return parsed
                }
            }
            guard Self.shouldRetryClaudeInitializeWithFallbackFlags(after: error) else {
                return nil
            }
        }

        try Task.checkCancellation()
        do {
            let output = try await ssh.run(
                Self.claudeInitializeCommand(flags: Self.claudeInitializeFallbackFlags, kind: kind),
                cwd: workdir,
                timeout: Self.claudeInitializeTimeout,
                input: payload
            )
            let parsed = Self.parseClaudeInitializeModels(output)
            return parsed.isEmpty ? nil : parsed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if case SSHError.commandFailed(_, let stderr) = error {
                let parsed = Self.parseClaudeInitializeModels(stderr)
                if !parsed.isEmpty {
                    return parsed
                }
            }
            return nil
        }
    }

    private func runCLI(_ command: String) async throws -> String {
        let suffix = await ssh.shellKind == .powershell ? Self.powerShellExitSuffix : ""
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
        guard let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return id
        }
        return trimmed
    }
}
