import Foundation

/// 通过远端 Magpie 网关生成一行提交摘要。
struct CommitMessageGenerator {
    let ssh: SSHClient

    func generate(digest: String, agent: AgentKind) async throws -> String {
        let magpie = Magpie(ssh: ssh)
        let defaults = try await magpie.agentDefaults(for: agent)
        var model = defaults.model
        if agent == .grok, model.hasPrefix("magpie/") {
            model.removeFirst("magpie/".count)
        }
        if agent == .claude, model.hasSuffix("[1m]") {
            model.removeLast("[1m]".count)
        }
        guard model.split(separator: "/").count >= 2 else {
            throw SSHError.processFailed("请在 Magpie 中为 \(agent.displayName) 选择网关模型")
        }
        let url = try await magpie.localGateway().appending(path: "v1/chat/completions")
        let payload = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "stream": false,
            "messages": [
                ["role": "system", "content": Self.systemPrompt],
                ["role": "user", "content": "为下面的改动生成一条提交信息。\n\n\(digest)"],
            ],
        ])
        let options = "--noproxy '*' -sS --max-time 25 --data-binary '@-' -H 'Content-Type: application/json' "
            + "-H 'Authorization: Bearer magpie-kingagent'"
        let command: String
        switch await ssh.shellKind {
        case .unix:
            command = "curl \(options) \(ShellQuoting.quote(url.absoluteString))"
        case .powershell:
            command = "& curl.exe \(options) \(ShellQuoting.psQuote(url.absoluteString)); exit $LASTEXITCODE"
        }
        let response = try await ssh.run(command, input: payload)
        let reply = try? JSONDecoder().decode(Reply.self, from: Data(response.utf8))
        if let content = reply?.choices?.first?.message.content, let title = Self.sanitize(content) {
            return title
        }
        throw SSHError.processFailed(reply?.error?.message ?? "Magpie 没有返回提交信息")
    }

    private struct Reply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message
        }

        struct APIError: Decodable {
            let message: String
        }

        let choices: [Choice]?
        let error: APIError?
    }

    private static let systemPrompt = """
    你是一个 git 提交信息生成器。你只输出一条提交信息的标题行，不要输出任何其他内容。

    规则：
    - 只输出一行，不超过 72 个字符，不要解释，结尾不要句号。
    - 改动类型明确时用 conventional commit 风格（feat:/fix:/docs:/chore:/refactor:），否则用一句祈使句概括。
    - 在最有意义的层面概括「改了什么」，不要逐个文件罗列。
    - 技术术语、文件名、标识符保持原样，不要翻译。
    - 始终用中文输出。
    - 永远不要抱怨输入内容。无论输入是什么，都要输出一条有意义的信息。
    """

    /// 剥掉思考块、代码块和引号，取第一行非空内容。
    private static func sanitize(_ raw: String) -> String? {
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
