import Foundation

/// 用一次非流式补全写提交信息。
///
/// 与让 Agent 读仓库再回答的区别：素材（改动清单 + diff）由 `RemoteGit.changesDigest` 在
/// 远端 shell 里一轮取齐，模型只做「读文本 → 出一行标题」这一件事，没有工具调用、没有
/// Agent 回合，round-trip 从多次降到一次。这是生成速度的关键。
///
/// 请求走远端的 `curl` 而不是本机：项目目录在远端，素材也在远端，本机未必装 curl / 能连
/// 上那条渠道地址；把请求放在远端，网络可达性与 Agent CLI 的渠道配置完全一致。
struct CommitMessageGenerator {
    let ssh: SSHClient

    /// 渠道的接入参数。nil 表示当前没有可用渠道，调用方直接走兜底。
    struct Endpoint: Sendable {
        let baseURL: String
        let apiKey: String
        let modelID: String
        let apiFormat: ChannelAPIFormat
        let proxyURL: String?
    }

    /// 生成失败 / 超时返回 nil，由调用方决定兜底文案。
    func generate(digest: String, endpoint: Endpoint, kind: RemoteShellKind) async -> String? {
        let body = Self.requestBody(model: endpoint.modelID, digest: digest, format: endpoint.apiFormat)
        let script = Self.curlScript(endpoint: endpoint, body: body, kind: kind)
        guard let raw = try? await ssh.run(script, timeout: 30) else { return nil }
        return Self.extractMessage(from: raw, format: endpoint.apiFormat)
    }

    // MARK: - 请求体

    /// 提示词照搬「只要一行标题」的思路：约束越硬，模型越不会写前言或解释。
    private static let systemPrompt = """
    You are a git commit message generator. You output ONLY a commit message subject line. Nothing else.

    Rules:
    - A single line, no more than 72 characters, no explanations, no trailing period.
    - Use conventional commit style when the change type is clear (feat:/fix:/docs:/chore:/refactor:), otherwise a plain imperative summary.
    - Summarize WHAT changed at the highest meaningful level, not file-by-file.
    - Keep exact: technical terms, filenames, identifiers.
    - Use the dominant language of the code comments/paths if obvious, otherwise English.
    - NEVER complain about the input. Always output something meaningful.
    """

    static func userPrompt(digest: String) -> String {
        """
        Generate a commit message for these changes.

        Changes:
        \(digest)
        """
    }

    /// 三种渠道协议各拼一份最小请求体（非流式，只要第一条回复的正文）。
    static func requestBody(model: String, digest: String, format: ChannelAPIFormat) -> String {
        let prompt = userPrompt(digest: digest)
        switch format {
        case .anthropicMessages:
            return jsonString([
                "model": model,
                "max_tokens": 256,
                "system": systemPrompt,
                "messages": [["role": "user", "content": prompt]],
            ])
        case .openAIResponses:
            return jsonString([
                "model": model,
                "input": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": prompt],
                ],
            ])
        case .openAIChat:
            return jsonString([
                "model": model,
                "max_tokens": 256,
                "stream": false,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": prompt],
                ],
            ])
        }
    }

    private static func jsonString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    // MARK: - 远端命令

    /// 请求地址：base 已由 `ChannelEndpoint` 归一（Anthropic 不含 `/v1`，OpenAI 含）。
    /// 这里只负责补上协议自己的那一段，不做二次归一，避免拼出 `/v1/v1/...`。
    static func requestURL(base: String, format: ChannelAPIFormat) -> String {
        var url = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        switch format {
        case .anthropicMessages: return url + "/v1/messages"
        case .openAIResponses: return url + "/responses"
        case .openAIChat: return url + "/chat/completions"
        }
    }

    /// 认证头按协议区分，见 `headerPair`。
    private static func curlScript(endpoint: Endpoint, body: String, kind: RemoteShellKind) -> String {
        let quote = kind == .powershell ? ShellQuoting.psQuote : ShellQuoting.quote
        let url = requestURL(base: endpoint.baseURL, format: endpoint.apiFormat)
        let proxy = ShellQuoting.proxyPrefix(endpoint.proxyURL, kind: kind)
        var pairs = [
            ("Content-Type", "application/json"),
            headerPair(apiKey: endpoint.apiKey, format: endpoint.apiFormat),
        ]
        // `anthropic-version` 只有 Messages API 认；OpenAI 系端点不需要。
        if endpoint.apiFormat == .anthropicMessages {
            pairs.append(("anthropic-version", "2023-06-01"))
        }
        let head = pairs
            .map { "\($0.0): \($0.1)" }
            .map { "-H " + quote($0) }
            .joined(separator: " ")
        let payload = quote(body)
        switch kind {
        case .unix:
            return "\(proxy)curl -sS --max-time 20 \(head) -d \(payload) \(quote(url))"
        case .powershell:
            // Windows 上 curl 可能是 Invoke-WebRequest 的别名，强制走真正的 curl.exe。
            return "\(proxy)& curl.exe -sS --max-time 20 \(head) --data-raw \(payload) \(quote(url)) | Out-String"
        }
    }

    /// 认证头拆成 key/value：给 `curlScript` 统一套平台引号，不必再对整串做二次处理。
    private static func headerPair(apiKey: String, format: ChannelAPIFormat) -> (String, String) {
        switch format {
        case .anthropicMessages: return ("x-api-key", apiKey)
        case .openAIResponses, .openAIChat: return ("Authorization", "Bearer \(apiKey)")
        }
    }

    // MARK: - 取回复

    /// 从三种协议的 JSON 里抠出正文，再清洗成一行的提交信息。
    static func extractMessage(from raw: String, format: ChannelAPIFormat) -> String? {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let text: String?
        switch format {
        case .anthropicMessages:
            let content = object["content"] as? [[String: Any]]
            text = content?.first { $0["type"] as? String == "text" }?["text"] as? String
        case .openAIResponses:
            // 标准形状是 output[].content[].text；部分网关直接给 output_text 便捷字段。
            if let direct = object["output_text"] as? String, !direct.isEmpty {
                text = direct
            } else {
                let output = object["output"] as? [[String: Any]]
                let parts = output?
                    .compactMap { $0["content"] as? [[String: Any]] }
                    .flatMap { $0 }
                    .filter { $0["type"] as? String == "output_text" }
                    .compactMap { $0["text"] as? String }
                text = parts?.first
            }
        case .openAIChat:
            let choices = object["choices"] as? [[String: Any]]
            text = (choices?.first?["message"] as? [String: Any])?["content"] as? String
        }
        guard let text else { return nil }
        return sanitize(text)
    }

    /// 剥掉思考块、代码块、引号，取第一行非空内容，限长。与 MiMo 的清洗同一思路。
    static func sanitize(_ raw: String) -> String? {
        var text = raw.replacingOccurrences(
            of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            if let closing = text.range(of: "```", options: .backwards) {
                text = String(text[text.startIndex..<closing.lowerBound])
            }
        }
        let line = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”「」`"))
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(200))
    }
}
