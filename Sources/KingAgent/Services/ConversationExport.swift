import Foundation
import UniformTypeIdentifiers

/// 把一段对话写成 Markdown 或 JSON。JSON 是内存里的完整 `ConversationItem`，Markdown 给人读。
enum ConversationExport {
    enum Format: Equatable, Sendable {
        case markdown
        case json

        var pathExtension: String {
            switch self {
            case .markdown: return "md"
            case .json: return "json"
            }
        }

        var contentType: UTType {
            switch self {
            case .markdown: return UTType(filenameExtension: "md") ?? .plainText
            case .json: return .json
            }
        }
    }

    static func suggestedFilename(for conversation: ConversationItem, format: Format) -> String {
        let trimmed = conversation.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "对话" : trimmed
        let safe = String(base.map { character -> Character in
            switch character {
            case "/", ":", "\\", "?", "*", "\"", "<", ">", "|":
                return "-"
            default:
                return character
            }
        }.prefix(80))
        return "\(safe).\(format.pathExtension)"
    }

    static func markdown(_ conversation: ConversationItem) -> String {
        var lines: [String] = ["# \(conversation.title)", ""]
        lines.append("- Agent：\(conversation.agentKind.displayName)")
        if let model = conversation.magpieModelID, !model.isEmpty {
            lines.append("- 模型：\(model)")
        }
        if let effort = conversation.thinkingEffort {
            lines.append("- 思考：\(effort.title)")
        }
        if conversation.agentKind == .codex {
            let policy = conversation.codexSandbox ?? .defaultPolicy
            lines.append("- 沙箱：\(policy.title)")
        }
        lines.append("- 创建：\(stamp(conversation.createdAt))")
        lines.append("- 更新：\(stamp(conversation.updatedAt))")
        if let recap = conversation.recap, !recap.isEmpty {
            lines.append("")
            lines.append("## 摘要")
            lines.append("")
            lines.append(recap)
        }
        lines.append("")
        for message in conversation.messages {
            lines.append(contentsOf: messageLines(message))
            lines.append("")
        }
        if let runs = conversation.subagents, !runs.isEmpty {
            lines.append("## 子代理")
            lines.append("")
            for run in runs {
                lines.append("### \(run.name)")
                lines.append("")
                if !run.prompt.isEmpty {
                    lines.append(run.prompt)
                    lines.append("")
                }
                for message in run.messages {
                    lines.append(contentsOf: messageLines(message))
                    lines.append("")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func jsonData(_ conversation: ConversationItem) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(conversation)
    }

    static func write(_ conversation: ConversationItem, format: Format, to url: URL) throws {
        let data: Data
        switch format {
        case .markdown:
            data = Data(markdown(conversation).utf8)
        case .json:
            data = try jsonData(conversation)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func messageLines(_ message: StoredChatMessage) -> [String] {
        var lines = ["### \(roleTitle(message.role))"]
        if let created = message.createdAt {
            lines.append("")
            lines.append(stamp(created))
        }
        if !message.text.isEmpty {
            lines.append("")
            lines.append(message.text)
        }
        if !message.thinking.isEmpty {
            lines.append("")
            lines.append("**思考**")
            lines.append("")
            lines.append(message.thinking)
        }
        let tools = message.toolCalls.isEmpty && message.toolName.isEmpty
            ? []
            : (message.toolCalls.isEmpty
                ? [StoredToolCall(name: message.toolName, input: message.toolInput, output: message.toolOutput)]
                : message.toolCalls)
        for tool in tools where !tool.name.isEmpty || !tool.input.isEmpty || !tool.output.isEmpty {
            lines.append("")
            lines.append("**工具 \(tool.name.isEmpty ? "调用" : tool.name)**")
            if !tool.input.isEmpty {
                lines.append("")
                lines.append("```")
                lines.append(tool.input)
                lines.append("```")
            }
            if !tool.output.isEmpty {
                lines.append("")
                lines.append("```")
                lines.append(tool.output)
                lines.append("```")
            }
        }
        if message.imageCount > 0 {
            lines.append("")
            lines.append("（\(message.imageCount) 张图片未写入导出）")
        }
        return lines
    }

    private static func roleTitle(_ role: ChatRole) -> String {
        switch role {
        case .user: return "用户"
        case .assistant: return "助手"
        case .system: return "系统"
        case .tool: return "工具"
        case .subagent: return "子代理"
        }
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
