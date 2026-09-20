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

/// Claude Code 的模型别名槽位，对应它的 `ANTHROPIC_DEFAULT_<别名>_MODEL`。
/// 顺序与 Claude Code `/model` 菜单一致（2.1.270 起是四个别名）。
enum ClaudeSlot: String, Codable, CaseIterable, Identifiable, Sendable {
    case opus
    case fable
    case sonnet
    case haiku

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .opus: return "Opus"
        case .fable: return "Fable"
        case .sonnet: return "Sonnet"
        case .haiku: return "Haiku"
        }
    }

    /// `ANTHROPIC_DEFAULT_<SUFFIX>_MODEL`。
    var envSuffix: String { rawValue.uppercased() }
}

/// 聊天区模型菜单的一条候选，结构对齐 Claude Code 自己的 `/model`：
/// 标题是模型名，说明它对应哪个别名。
struct ComposerModel: Hashable, Identifiable, Sendable {
    /// 菜单项标识（槽位 rawValue / default / 具体模型名）。
    let id: String
    /// 写进远端配置的值；nil 表示清掉 model 键（不指定，跟随 CLI 自己的默认）。
    let value: String?
    let label: String
    let detail: String
}

/// 渠道里的单行字段（渠道名 / Base URL / API Key / 代理 / 模型 ID / 显示名）。
///
/// 把这些字段做成单行是有意的，但单行输入框粘贴多行文本时**框里只显示第一行、值里却留着换行**，
/// 用户看不出问题，写进配置后 CLI 会把它当成一个带换行的、不存在的模型名。所以落盘与读盘
/// 都只取第一行，顺带去掉控制字符。
enum ChannelFieldSanitizer {
    static func singleLine(_ raw: String) -> String {
        let firstLine = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let scalars = firstLine.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    static func sanitize(_ channel: ModelChannel) -> ModelChannel {
        var out = channel
        out.name = singleLine(out.name)
        out.baseURL = singleLine(out.baseURL)
        out.apiKey = singleLine(out.apiKey)
        out.proxyURL = out.proxyURL.map(singleLine).flatMap { $0.isEmpty ? nil : $0 }
        out.models = out.models.map { model in
            var cleaned = model
            cleaned.modelID = singleLine(cleaned.modelID)
            cleaned.displayName = singleLine(cleaned.displayName)
            cleaned.reasoningLevels = cleaned.reasoningLevels.map(singleLine).filter { !$0.isEmpty }
            return cleaned
        }
        return out
    }
}

struct ChannelModel: Codable, Identifiable, Hashable, Sendable {    var id = UUID()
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
    /// 访问该渠道 Base URL 时走的代理（HTTPS_PROXY/ALL_PROXY），nil = 直连。
    /// 当前只对 Grok 生效；地址必须从远端主机可达。
    ///
    /// 必须是 optional：合成 Codable 对有默认值的非 optional 字段仍要求键存在，
    /// 而 `ModelSettingsStore.load()` 用 `try?` 整体吞错——旧 models.json 没有这个键
    /// 时渠道列表会被静默清空（`HostProfile.environment` 记录过同款陷阱）。
    var proxyURL: String? = nil
    var enabled: Bool = true
    var models: [ChannelModel] = []

    func model(id: UUID?) -> ChannelModel? {
        guard let id else { return nil }
        return models.first { $0.id == id }
    }

    /// Grok 用固定段名，换渠道 / 换模型都改写同一段，不会留下孤儿配置。
    static let grokSectionKey = "kingagent"
    /// 记录被本面板覆盖之前的 `[models].default`，恢复官方渠道时还原。
    /// 放在远端 `~/.grok/` 下：渠道是全局数据，但每台主机的 config.toml 各不相同，
    /// 快照必须跟着主机走，不能塞进本地的 models.json。
    static let grokStateFile = ".kingagent-state.json"
    /// Codex 的 model_providers 段名与 catalog 文件名。
    static let codexProviderKey = "kingagent"
    static let codexCatalogFile = "kingagent-model-catalog.json"
}

// MARK: - 每个 Agent 的渠道选择 / 映射

struct ClaudeChannelConfig: Codable, Hashable, Sendable {
    var channelID: UUID?
    /// 槽位 rawValue → 渠道模型 id。用 String 键，落盘是普通 JSON 对象。
    var slotModelIDs: [String: UUID] = [:]
    /// 开了 1M 上下文的槽位：写 `ANTHROPIC_DEFAULT_<槽位>_MODEL` 时在模型名后加 `[1M]`，
    /// Claude Code 据此启用 1M 上下文（发请求时会把标记去掉）。
    /// 可选，避免旧 models.json 缺这个键时解码失败。
    var oneMillionSlots: Set<String>? = nil

    func modelID(for slot: ClaudeSlot) -> UUID? { slotModelIDs[slot.rawValue] }

    mutating func setModelID(_ id: UUID?, for slot: ClaudeSlot) {
        slotModelIDs[slot.rawValue] = id
    }

    func uses1M(_ slot: ClaudeSlot) -> Bool {
        oneMillionSlots?.contains(slot.rawValue) ?? false
    }

    mutating func set1M(_ on: Bool, for slot: ClaudeSlot) {
        var slots = oneMillionSlots ?? []
        if on {
            slots.insert(slot.rawValue)
        } else {
            slots.remove(slot.rawValue)
        }
        oneMillionSlots = slots.isEmpty ? nil : slots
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
    /// 官方渠道（channelID 为空）专用的代理，与渠道自己的 `ModelChannel.proxyURL` 分别设置：
    /// 官方端点 auth.x.ai / cli-chat-proxy.grok.com 在部分网络必须代理才可达。
    /// 也要覆盖登录流程——登录只与官方端点打交道。地址必须从远端主机可达。
    var officialProxyURL: String? = nil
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

    /// Claude Code 用模型名后面的 `[1M]` 标记开启 1M 上下文（真正发请求时会去掉标记）。
    static func claudeModelID(_ modelID: String, oneMillion: Bool) -> String {
        oneMillion ? modelID + "[1M]" : modelID
    }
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
    /// 选中的思考档位，写进 config.toml 顶层的 `model_reasoning_effort`；nil = 不指定，
    /// 回到 catalog 里该模型的 `default_reasoning_level`。
    let defaultEffort: String?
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
