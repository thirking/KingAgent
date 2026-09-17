import Foundation

/// 渠道使用的 API 协议。三家 Agent 各自的 wire 取值由它推导——
/// 同一个渠道在 Claude / Grok / Codex 上写法不同，映射集中在这里。
enum ChannelAPIFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case anthropicMessages
    case openAIResponses
    case openAIChat

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .anthropicMessages: return "Anthropic Messages (/v1/messages)"
        case .openAIResponses: return "OpenAI Responses (/v1/responses)"
        case .openAIChat: return "OpenAI Chat Completions (/v1/chat/completions)"
        }
    }

    /// Codex `[model_providers.*].wire_api`。Codex 只认 OpenAI 两种协议。
    var codexWireAPI: String? {
        switch self {
        case .anthropicMessages: return nil
        case .openAIResponses: return "responses"
        case .openAIChat: return "chat"
        }
    }

    /// Grok `[model.*].api_backend`。
    var grokAPIBackend: String {
        switch self {
        case .anthropicMessages: return "messages"
        case .openAIResponses: return "responses"
        case .openAIChat: return "chat_completions"
        }
    }

    var usableByClaude: Bool { self == .anthropicMessages }
    var usableByCodex: Bool { codexWireAPI != nil }
}

/// 三家 CLI 对 base URL 的约定不一样：Claude Code 自己在末尾拼 `/v1/messages`，
/// 所以 `ANTHROPIC_BASE_URL` 不能再带版本段；Grok / Codex 是把自己拿到的 base 直接
/// 接上 `/responses`、`/chat/completions`，必须由 base URL 带上 `/v1`。
/// 本面板只存一个基础地址，写入时按各自约定换算。
enum ChannelEndpoint {
    static func claudeBaseURL(_ raw: String) -> String {
        let url = trim(raw)
        return isVersionSegment(lastSegment(url)) ? dropLastSegment(url) : url
    }

    static func openAIBaseURL(_ raw: String) -> String {
        let url = trim(raw)
        return isVersionSegment(lastSegment(url)) ? url : url + "/v1"
    }

    /// 读进来的基础地址：去掉首尾空白与尾部斜杠。
    private static func trim(_ raw: String) -> String {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }

    private static func lastSegment(_ url: String) -> String {
        url.split(separator: "/").last.map(String.init) ?? ""
    }

    private static func isVersionSegment(_ segment: String) -> Bool {
        segment.range(of: #"^v\d+[a-z]*$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func dropLastSegment(_ url: String) -> String {
        guard let slash = url.range(of: "/", options: .backwards) else { return url }
        var head = String(url[url.startIndex..<slash.lowerBound])
        while head.hasSuffix("/") { head.removeLast() }
        return head
    }
}

enum ClaudeSlot: String, Codable, CaseIterable, Identifiable, Sendable {    case opus
    case sonnet
    case haiku

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .opus: return "Opus"
        case .sonnet: return "Sonnet"
        case .haiku: return "Haiku"
        }
    }

    /// `ANTHROPIC_DEFAULT_<SUFFIX>_MODEL`。
    var envSuffix: String { rawValue.uppercased() }
}

struct ChannelModel: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    /// 实际请求模型 ID（发给上游的那个名字）。
    var modelID: String = ""
    /// 菜单显示名；留空则等于 modelID。
    var displayName: String = ""
    var contextWindow: Int?
    /// 思考等级，如 ["low", "medium", "high", "xhigh", "max"]。
    var reasoningLevels: [String] = []

    var label: String { displayName.isEmpty ? modelID : displayName }
}

struct ModelChannel: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String = ""
    var baseURL: String = ""
    var apiFormat: ChannelAPIFormat = .anthropicMessages
    var apiKey: String = ""
    var enabled: Bool = true
    var models: [ChannelModel] = []

    func model(id: UUID?) -> ChannelModel? {
        guard let id else { return nil }
        return models.first { $0.id == id }
    }

    /// Grok 用固定段名，换渠道 / 换模型都改写同一段，不会留下孤儿配置。
    static let grokSectionKey = "kingagent"
    /// Codex 的 model_providers 段名与 catalog 文件名。
    static let codexProviderKey = "kingagent"
    static let codexCatalogFile = "kingagent-model-catalog.json"
}

// MARK: - 每个 Agent 的渠道选择 / 映射

struct ClaudeChannelConfig: Codable, Hashable, Sendable {
    var channelID: UUID?
    /// 槽位 rawValue → 渠道模型 id。用 String 键，落盘是普通 JSON 对象。
    var slotModelIDs: [String: UUID] = [:]

    func modelID(for slot: ClaudeSlot) -> UUID? { slotModelIDs[slot.rawValue] }

    mutating func setModelID(_ id: UUID?, for slot: ClaudeSlot) {
        slotModelIDs[slot.rawValue] = id
    }
}

struct CodexChannelConfig: Codable, Hashable, Sendable {
    var channelID: UUID?
    /// 暴露给 Codex `/model` 的渠道模型。
    var exposedModelIDs: Set<UUID> = []
    var defaultModelID: UUID?
}

struct GrokChannelConfig: Codable, Hashable, Sendable {
    var channelID: UUID?
    var modelID: UUID?
    /// 协议覆盖；nil 表示跟随渠道声明的 API 格式。
    /// 一个渠道地址常常同时支持三种协议，而各家（尤其自建中转站）的实现完整度差别很大，
    /// 所以留一个 per-agent 的口子，不用为此复制渠道。
    var apiFormatOverride: ChannelAPIFormat?
}

struct AgentChannelSettings: Codable, Hashable, Sendable {
    var claude = ClaudeChannelConfig()
    var codex = CodexChannelConfig()
    var grok = GrokChannelConfig()
}

// MARK: - 应用计划（由 Store 解析，交给 ModelConfigService 写远端）

/// Claude：渠道提供 base URL / Key，模型映射写到 `~/.claude/settings.json` 的 env。
struct ClaudeChannelPlan: Sendable {
    struct Mapping: Sendable {
        let slot: ClaudeSlot
        let modelID: String
        let displayName: String
    }
    let channelName: String
    let baseURL: String
    let apiKey: String
    let mappings: [Mapping]
}

/// Codex：渠道写成 `[model_providers.kingagent]`，模型映射写成 catalog 文件。
struct CodexChannelPlan: Sendable {
    struct CatalogModel: Sendable {
        let modelID: String
        let displayName: String
        let contextWindow: Int?
        let reasoningLevels: [String]
    }
    let channelName: String
    let baseURL: String
    let apiKey: String
    let wireAPI: String
    let defaultModelID: String
    let models: [CatalogModel]
}

/// Grok：渠道 + 单个模型写成 `[models].default` 与 `[model.kingagent]`。
struct GrokChannelPlan: Sendable {
    let channelName: String
    let baseURL: String
    let apiKey: String
    let apiBackend: String
    let modelID: String
    let displayName: String
    let contextWindow: Int?
}
