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

    /// `session/load` 的重放标记。挂在 `params._meta.isReplay` 上；实测 33 条重放事件里
    /// 26 条带它，其余是 `available_commands_update` 这类本来就不出界面的通知。
    static func isReplay(_ params: [String: Any]?) -> Bool {
        let meta = params?["_meta"] as? [String: Any]
        if let b = meta?["isReplay"] as? Bool { return b }
        if let n = intValue(meta?["isReplay"]) { return n != 0 }
        return false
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

    static func contextWindow(fromSessionNew result: [String: Any], modelID: String? = nil) -> Int? {
        let models = result["models"] as? [String: Any]
        let current = modelID ?? models?["currentModelId"] as? String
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

    /// `_x.ai/session_notification` 上的会话摘要（recap）。
    ///
    /// 与 `session/update` 是**并列的另一种通知**，不是它的子类型——用 `method` 字段区分，
    /// 没有 `id`。正文形如
    /// `params.update = {"sessionUpdate":"session_recap","summary":"…","auto":false}`，
    /// 或者 `"session_recap_unavailable"`（会话太短 / 功能被关，没有 `summary`）。
    /// 返回 nil 表示这条通知不是 recap，调用方应按普通协议行处理。
    static func parseSessionNotification(_ obj: [String: Any]) -> ParsedAgentLine? {
        let params = obj["params"] as? [String: Any]
        guard let update = params?["update"] as? [String: Any] else { return nil }
        let kind = update["sessionUpdate"] as? String ?? update["type"] as? String ?? ""
        guard kind == "session_recap" || kind == "session_recap_unavailable" else { return nil }
        guard kind == "session_recap" else {
            // 没有正文可显示，但要告诉界面「这次请求落空了」，否则按钮会一直转。
            return ParsedAgentLine(events: [.recapUnavailable], isProtocol: true)
        }
        let summary = (update["summary"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return nil }
        return ParsedAgentLine(events: [.recap(summary: summary)], isProtocol: true)
    }

    /// 通知的 `params._meta.eventId`。实测「主动请求 recap」会把上一次生成的摘要按同一个
    /// eventId 重放一遍，调用方据此去重，否则旧摘要会盖掉新摘要。
    static func notificationEventID(_ obj: [String: Any]) -> String? {
        let params = obj["params"] as? [String: Any]
        let meta = params?["_meta"] as? [String: Any]
        guard let id = meta?["eventId"] as? String, !id.isEmpty else { return nil }
        return id
    }

    static func parseSessionUpdate(_ obj: [String: Any]) -> ParsedAgentLine {
        let params = obj["params"] as? [String: Any]
        let update = params?["update"] as? [String: Any] ?? [:]
        let kind = update["sessionUpdate"] as? String ?? update["type"] as? String ?? ""
        let occupancy = occupancyTokens(from: obj)
        // `session/load` 会把整个旧会话按原样重放一遍，每条都带 `_meta.isReplay: true`。
        // 那些内容界面上早就有了，放进来就是「上一轮又输出一遍」。整条丢弃，连用量一起——
        // 重放的 totalTokens 是历史值，拿它当当前占用会让上下文环跳回旧刻度。
        if isReplay(params) {
            return ParsedAgentLine(isProtocol: true)
        }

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
            let split = splitToolOutput(update)
            return ParsedAgentLine(
                events: [.toolEnd(
                    id: id,
                    name: name,
                    input: "",
                    output: split.text,
                    isError: status == "failed",
                    images: split.images
                )],
                callPromptTokens: occupancy,
                finalizesCall: occupancy != nil,
                streamedChars: split.text.count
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

    /// Split a tool result into text and any image it carries. Grok returns images as
    /// `{"ImageContent":{"data":"…"}}`; without this the base64 body is JSON-stringified
    /// straight into the transcript. Falls back to the old text handling for everything else.
    ///
    /// `content` repeats the image payload as a sibling of `rawOutput`, so it is read for
    /// text only — searching it too would collect the same image twice.
    private static func splitToolOutput(_ update: [String: Any]) -> (text: String, images: [AttachedImage]) {
        var texts: [String] = []
        var images: [AttachedImage] = []

        if let raw = update["rawOutput"] ?? update["output"] {
            if let dict = raw as? [String: Any] {
                if let image = ImagePayload.image(from: dict) {
                    images.append(image)
                } else {
                    texts.append(contentText(dict) ?? stringify(dict))
                }
            } else if let arr = raw as? [[String: Any]] {
                for block in arr {
                    if let image = ImagePayload.image(from: block) {
                        images.append(image)
                    } else {
                        texts.append(contentText(block) ?? stringify(block))
                    }
                }
            } else if let s = raw as? String {
                texts.append(s)
            } else {
                texts.append(stringifyAny(raw))
            }
        }

        if let content = update["content"] {
            if let arr = content as? [[String: Any]] {
                if !arr.contains(where: { ImagePayload.image(from: $0) != nil }) {
                    for block in arr {
                        if let text = contentText(block) { texts.append(text) }
                    }
                }
            } else if let dict = content as? [String: Any], let text = contentText(dict) {
                texts.append(text)
            } else if let s = content as? String {
                texts.append(s)
            }
        }

        let joined = texts.filter { !$0.isEmpty }.joined(separator: "\n")
        if joined.isEmpty, let title = update["title"] as? String, !title.isEmpty {
            // ACP results carry no prose — a read reports the file it opened through `title`,
            // and that is all a user has to read once the image itself is rendered. The
            // backticks Grok wraps the path in are dropped; the tool row supplies the verb.
            return (nameTitle(title), images)
        }
        return (joined, images)
    }

    /// `Read \`/tmp/x.png\`` → `/tmp/x.png`, leaving any other title untouched.
    private static func nameTitle(_ title: String) -> String {
        var text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space = text.firstIndex(of: " ") else { return text }
        let head = String(text[text.startIndex..<space]).lowercased()
        guard head == "read" || head == "view" || head == "ls" else { return text }
        text = String(text[text.index(after: space)...]).trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("`") { text.removeFirst() }
        if text.hasSuffix("`") { text.removeLast() }
        return text.isEmpty ? title : text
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
