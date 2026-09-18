import Foundation

/// Grok Build ACP (`grok agent stdio`) wire helpers.
///
/// Headless `grok --single` is a non-interactive session: `ask_user_question` is
/// registered then immediately fails. Bidirectional questions arrive as a JSON-RPC
/// reverse-request `_x.ai/ask_user_question` on the ACP transport.
enum GrokACP {
    static func jsonRPCId(_ value: Any?) -> String? {
        switch value {
        case let i as Int: return String(i)
        case let i as Int64: return String(i)
        case let u as UInt64: return String(u)
        case let d as Double where d == d.rounded(): return String(Int(d))
        case let n as NSNumber: return n.stringValue
        case let s as String: return s
        default: return nil
        }
    }

    /// Echo the id with the same JSON type the agent used. Numeric strings stay numbers —
    /// Grok's ask reverse-request uses `id: 0`.
    static func jsonRPCIdWire(_ s: String) -> Any {
        if let n = Int(s) { return n }
        return s
    }

    static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let i as Int: return i
        case let i as Int64: return Int(i)
        case let u as UInt64: return Int(u)
        case let d as Double: return Int(d)
        case let n as NSNumber: return n.intValue
        default: return nil
        }
    }

    static func isAskUserQuestionMethod(_ method: String) -> Bool {
        let bare = method.hasPrefix("_") ? String(method.dropFirst()) : method
        return bare == "x.ai/ask_user_question"
            || bare == "ask_user_question"
            || method.hasSuffix("ask_user_question")
    }

    static func isExitPlanModeMethod(_ method: String) -> Bool {
        let bare = method.hasPrefix("_") ? String(method.dropFirst()) : method
        return bare == "x.ai/exit_plan_mode" || method.hasSuffix("exit_plan_mode")
    }

    static func errorMessage(from obj: [String: Any]) -> String {
        if let err = obj["error"] as? [String: Any] {
            let msg = err["message"] as? String ?? ""
            let data = err["data"] as? String ?? ""
            if !msg.isEmpty, !data.isEmpty { return "\(msg): \(data)" }
            if !msg.isEmpty { return msg }
            if !data.isEmpty { return data }
            return stringify(err)
        }
        if let msg = obj["message"] as? String, !msg.isEmpty { return msg }
        return "Grok ACP 请求失败"
    }

    /// Occupancy from ACP `_meta.totalTokens` (session/update params or prompt result).
    /// This is the context-window fill, not the billing aggregate on `usage`.
    static func occupancyTokens(from obj: [String: Any]) -> Int? {
        if let meta = obj["_meta"] as? [String: Any], let n = intValue(meta["totalTokens"]) {
            return n
        }
        if let params = obj["params"] as? [String: Any],
           let meta = params["_meta"] as? [String: Any],
           let n = intValue(meta["totalTokens"]) {
            return n
        }
        if let result = obj["result"] as? [String: Any] {
            if let meta = result["_meta"] as? [String: Any], let n = intValue(meta["totalTokens"]) {
                return n
            }
            if let n = intValue(result["totalTokens"]) { return n }
        }
        return nil
    }

    static func contextWindow(fromSessionNew result: [String: Any]) -> Int? {
        let models = result["models"] as? [String: Any]
        let current = models?["currentModelId"] as? String
        let list = models?["availableModels"] as? [[String: Any]] ?? []
        if let current,
           let row = list.first(where: { $0["modelId"] as? String == current }),
           let window = intValue((row["_meta"] as? [String: Any])?["totalContextTokens"]) {
            return window
        }
        var best = 0
        for row in list {
            if let window = intValue((row["_meta"] as? [String: Any])?["totalContextTokens"]) {
                best = max(best, window)
            }
        }
        return best > 0 ? best : nil
    }

    static func parseSessionUpdate(_ obj: [String: Any]) -> ParsedAgentLine {
        let params = obj["params"] as? [String: Any]
        let update = params?["update"] as? [String: Any] ?? [:]
        let kind = update["sessionUpdate"] as? String ?? update["type"] as? String ?? ""
        let occupancy = occupancyTokens(from: obj)

        switch kind {
        case "agent_message_chunk", "agent_message":
            if let text = contentText(update), !text.isEmpty {
                return ParsedAgentLine(
                    events: [.assistantText(text)],
                    callPromptTokens: occupancy,
                    finalizesCall: occupancy != nil,
                    streamedChars: text.count
                )
            }
        case "agent_thought_chunk", "agent_thought":
            if let text = contentText(update), !text.isEmpty {
                return ParsedAgentLine(
                    events: [.thinking(text)],
                    callPromptTokens: occupancy,
                    finalizesCall: occupancy != nil,
                    streamedChars: text.count
                )
            }
        case "tool_call":
            let name = toolName(from: update)
            if isAskTool(name) {
                return ParsedAgentLine(callPromptTokens: occupancy, finalizesCall: occupancy != nil, isProtocol: true)
            }
            let id = (update["toolCallId"] as? String) ?? ""
            let input = update["rawInput"].map { stringifyAny($0) } ?? ""
            return ParsedAgentLine(
                events: [.toolStart(id: id, name: name, input: input)],
                callPromptTokens: occupancy,
                finalizesCall: occupancy != nil
            )
        case "tool_call_update":
            let name = toolName(from: update)
            if isAskTool(name) {
                return ParsedAgentLine(callPromptTokens: occupancy, finalizesCall: occupancy != nil, isProtocol: true)
            }
            let status = update["status"] as? String ?? ""
            guard status == "completed" || status == "failed" else {
                return ParsedAgentLine(callPromptTokens: occupancy, finalizesCall: occupancy != nil, isProtocol: true)
            }
            let id = (update["toolCallId"] as? String) ?? ""
            let output = update["rawOutput"].map { stringifyAny($0) } ?? contentText(update) ?? ""
            return ParsedAgentLine(
                events: [.toolEnd(id: id, name: name, input: "", output: output, isError: status == "failed")],
                callPromptTokens: occupancy,
                finalizesCall: occupancy != nil,
                streamedChars: output.count
            )
        default:
            break
        }
        if occupancy != nil {
            return ParsedAgentLine(callPromptTokens: occupancy, finalizesCall: true, isProtocol: true)
        }
        return ParsedAgentLine(isProtocol: true)
    }

    private static func isAskTool(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "ask_user_question" || lower == "askuserquestion" || lower.hasPrefix("ask:")
    }

    private static func toolName(from update: [String: Any]) -> String {
        if let meta = update["_meta"] as? [String: Any] {
            if let tool = meta["x.ai/tool"] as? [String: Any],
               let name = tool["name"] as? String, !name.isEmpty {
                return name
            }
            if let tool = meta["tool"] as? [String: Any],
               let name = tool["name"] as? String, !name.isEmpty {
                return name
            }
        }
        if let name = update["name"] as? String, !name.isEmpty { return name }
        if let title = update["title"] as? String, !title.isEmpty { return title }
        if let name = update["toolName"] as? String, !name.isEmpty { return name }
        return "tool"
    }

    private static func contentText(_ update: [String: Any]) -> String? {
        if let content = update["content"] as? [String: Any],
           let text = content["text"] as? String {
            return text
        }
        if let text = update["text"] as? String { return text }
        if let content = update["content"] as? String { return content }
        return nil
    }

    private static func stringifyAny(_ value: Any) -> String {
        if let dict = value as? [String: Any] { return stringify(dict) }
        if let s = value as? String { return s }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "\(value)"
    }

    private static func stringify(_ dict: [String: Any]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .prettyPrinted]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "\(dict)"
    }
}
