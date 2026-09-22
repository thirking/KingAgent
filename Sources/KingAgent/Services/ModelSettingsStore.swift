import Foundation
import Combine

enum ChannelPlanError: LocalizedError {
    case noChannel
    case incompatible(agent: String, format: String)
    case noMapping(agent: String)
    case noModel

    var errorDescription: String? {
        switch self {
        case .noChannel:
            return "先为一个渠道配置模型"
        case .incompatible(let agent, let format):
            return "\(agent) 不支持 \(format) 渠道"
        case .noMapping(let agent):
            return "还没有为 \(agent) 配置模型映射"
        case .noModel:
            return "选择的渠道里没有这个模型"
        }
    }
}

enum ChannelPlan {
    case claude(ClaudeChannelPlan)
    case grok(GrokChannelPlan)
    case codex(CodexChannelPlan)
}

/// 渠道与各 Agent 的选择是全局数据：跨主机、跨对话共用，存在 `models.json`。
@MainActor
final class ModelSettingsStore: ObservableObject {
    private let url: URL

    @Published var channels: [ModelChannel] = []
    @Published var agents = AgentChannelSettings()

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("KingAgent", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("models.json")
        load()
    }

    // MARK: - 持久化

    private struct File: Codable {
        var channels: [ModelChannel]
        var agents: AgentChannelSettings

        init(channels: [ModelChannel], agents: AgentChannelSettings) {
            self.channels = channels
            self.agents = agents
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            channels = try c.decodeIfPresent([ModelChannel].self, forKey: .channels) ?? []
            agents = try c.decodeIfPresent(AgentChannelSettings.self, forKey: .agents) ?? AgentChannelSettings()
        }
    }

    func load() {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return }
        // 修掉历史数据里可能存在的多行字段（单行输入框粘贴多行的产物）。
        let cleaned = file.channels.map(ChannelFieldSanitizer.sanitize)
        channels = cleaned
        agents = file.agents
        if cleaned != file.channels { save() }
    }

    func save() {
        let file = File(channels: channels, agents: agents)
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - 渠道

    func channel(id: UUID?) -> ModelChannel? {
        guard let id else { return nil }
        return channels.first { $0.id == id }
    }

    // MARK: - Grok 代理

    /// grok 运行时实际注入的代理：选了渠道用渠道自己的，官方模式（channelID 为空）用
    /// 官方专用的——两处分别设置、互不影响。空串与 nil 等价于不代理。
    var grokEffectiveProxyURL: String? {
        let raw: String?
        if let channel = channel(id: agents.grok.channelID) {
            raw = channel.proxyURL
        } else {
            raw = agents.grok.officialProxyURL
        }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 登录流程专用：登录只与官方端点（auth.x.ai）打交道，不看渠道代理。
    var grokOfficialProxyURL: String? {
        let trimmed = (agents.grok.officialProxyURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func upsert(_ channel: ModelChannel) {
        let channel = ChannelFieldSanitizer.sanitize(channel)
        if let idx = channels.firstIndex(where: { $0.id == channel.id }) {
            channels[idx] = channel
        } else {
            channels.append(channel)
        }
        save()
    }

    func removeChannel(id: UUID) {
        channels.removeAll { $0.id == id }
        if agents.claude.channelID == id {
            agents.claude.channelID = nil
            agents.claude.slotModelIDs = [:]
        }
        if agents.codex.channelID == id {
            agents.codex.channelID = nil
            agents.codex.exposedModelIDs = []
            agents.codex.defaultModelID = nil
        }
        if agents.grok.channelID == id {
            agents.grok.channelID = nil
            agents.grok.modelID = nil
        }
        save()
    }

    // MARK: - 解析成写入计划

    func plan(for kind: AgentKind, effort: ThinkingEffort? = nil) throws -> ChannelPlan {
        switch kind {
        case .claude: return .claude(try claudePlan())
        case .grok: return .grok(try grokPlan())
        case .codex: return .codex(try codexPlan(effort: effort))
        }
    }

    private func requiredChannel(_ id: UUID?) throws -> ModelChannel {
        guard let channel = channel(id: id) else { throw ChannelPlanError.noChannel }
        return channel
    }

    private func claudePlan() throws -> ClaudeChannelPlan {
        let channel = try requiredChannel(agents.claude.channelID)
        guard channel.apiFormat.usableByClaude else {
            throw ChannelPlanError.incompatible(agent: "Claude Code", format: channel.apiFormat.displayName)
        }
        let mappings = ClaudeSlot.allCases.compactMap { slot -> ClaudeChannelPlan.Mapping? in
            guard let model = channel.model(id: agents.claude.modelID(for: slot)),
                  !model.modelID.isEmpty else { return nil }
            return ClaudeChannelPlan.Mapping(
                slot: slot,
                modelID: ClaudeChannelPlan.claudeModelID(model.modelID, oneMillion: agents.claude.uses1M(slot)),
                displayName: model.displayName
            )
        }
        guard !mappings.isEmpty else { throw ChannelPlanError.noMapping(agent: "Claude Code") }
        return ClaudeChannelPlan(
            channelName: channel.name,
            baseURL: ChannelEndpoint.claudeBaseURL(channel.baseURL),
            apiKey: channel.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            mappings: mappings
        )
    }

    private func grokPlan() throws -> GrokChannelPlan {
        let channel = try requiredChannel(agents.grok.channelID)
        guard let model = channel.model(id: agents.grok.modelID), !model.modelID.isEmpty else {
            throw ChannelPlanError.noMapping(agent: "Grok Build")
        }
        return GrokChannelPlan(
            channelName: channel.name,
            baseURL: ChannelEndpoint.openAIBaseURL(channel.baseURL),
            apiKey: channel.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            apiBackend: grokAPIBackend(channel),
            modelID: model.modelID,
            displayName: model.label,
            contextWindow: model.contextWindow
        )
    }

    /// Grok 实际采用的协议：agent 上有覆盖就用覆盖，否则跟随渠道声明。
    func grokAPIFormat(_ channel: ModelChannel) -> ChannelAPIFormat {
        agents.grok.apiFormatOverride ?? channel.apiFormat
    }

    // MARK: - 聊天区模型菜单

    /// Claude 的模型菜单，结构对齐 Claude Code 自己的 `/model`：一条「默认」，加上每个配了
    /// 映射的别名一条（同名模型会重复出现，靠说明区分），当前值不属于以上任何一条时再补一条。
    /// 一个映射都没配时返回空，调用方回落到内置列表。
    func claudeComposerModels(current: String) -> [ComposerModel] {
        guard let channel = channel(id: agents.claude.channelID) else { return [] }
        var choices: [ComposerModel] = [
            ComposerModel(id: "default", value: nil, label: "默认（推荐）", detail: ""),
        ]
        for slot in ClaudeSlot.allCases {
            guard let model = channel.model(id: agents.claude.modelID(for: slot)),
                  !model.modelID.isEmpty else { continue }
            choices.append(ComposerModel(
                id: slot.rawValue,
                value: slot.rawValue,
                label: model.label,
                detail: agents.claude.uses1M(slot)
                    ? "自定义 \(slot.displayName) 模型 · 1M"
                    : "自定义 \(slot.displayName) 模型"
            ))
        }
        guard choices.count > 1 else { return [] }
        let key = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty, ClaudeSlot(rawValue: key.lowercased()) == nil,
           !choices.contains(where: { $0.id == key }) {
            choices.append(ComposerModel(id: key, value: key, label: key, detail: "当前"))
        }
        return choices
    }

    /// Grok 配了渠道时，聊天区只列这个渠道里的模型。
    ///
    /// 不能拿 `grok models` 的官方目录来填：`grok-4.7` 这类名字官方也有，
    /// 选中后如果把 `[models].default` 写成这个名字，Grok 会命中内置模型、走官方渠道，
    /// 渠道段 `[model.kingagent]` 就被晾在一边。
    func grokComposerModels() -> [ComposerModel] {
        guard let channel = channel(id: agents.grok.channelID) else { return [] }
        return channel.models.compactMap { model in
            guard !model.modelID.isEmpty else { return nil }
            return ComposerModel(id: model.modelID, value: model.modelID, label: model.label, detail: channel.name)
        }
    }

    /// 渠道生效时 chip 显示渠道里的模型名，而不是配置里的段名 `kingagent`。
    func grokComposerLabel() -> String? {
        grokEffectiveModel()?.label
    }

    /// 聊天区 chip 上显示的名字：别名取渠道里配的模型名，未指定就是「默认」。
    func claudeComposerLabel(current: String) -> String {
        let key = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return "默认" }
        guard let slot = ClaudeSlot(rawValue: key.lowercased()),
              let channel = channel(id: agents.claude.channelID),
              let model = channel.model(id: agents.claude.modelID(for: slot)),
              !model.modelID.isEmpty else { return key }
        return model.label
    }

    // MARK: - 思考强度档位

    /// claude 当前解析到的模型：别名走槽位映射，具体模型名（或空 = 默认）原样返回。
    func claudeEffectiveModel(current: String) -> ChannelModel? {
        let key = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              let slot = ClaudeSlot(rawValue: key.lowercased()),
              let channel = channel(id: agents.claude.channelID) else { return nil }
        return channel.model(id: agents.claude.modelID(for: slot))
    }

    func grokEffectiveModel() -> ChannelModel? {
        guard let channel = channel(id: agents.grok.channelID) else { return nil }
        return channel.model(id: agents.grok.modelID)
    }

    /// 该模型声明的思考档位，按 CLI 取值域排列；认不出的档（渠道里手填的别的词）丢掉。
    ///
    /// 空数组的意思是「这个模型没说支持哪些档」，调用方据此**不传** `--effort`——这样既不
    /// 会在官方会话上塞一个用户没要求的参数，也不会让菜单显示一组模型其实不接受的档位。
    func effortLevels(for kind: AgentKind, current: String) -> [ThinkingEffort] {
        guard let declared = declaredLevels(for: kind, current: current) else { return [] }
        let known = Set(declared.map { $0.lowercased() })
        return ThinkingEffort.allCases.filter { known.contains($0.rawValue) }
    }

    private func declaredLevels(for kind: AgentKind, current: String) -> [String]? {
        switch kind {
        case .claude: return claudeEffectiveModel(current: current)?.reasoningLevels
        case .grok: return grokEffectiveModel()?.reasoningLevels
        case .codex: return nil
        }
    }

    private func grokAPIBackend(_ channel: ModelChannel) -> String {
        grokAPIFormat(channel).grokAPIBackend
    }

    private func codexPlan(effort: ThinkingEffort?) throws -> CodexChannelPlan {
        let channel = try requiredChannel(agents.codex.channelID)
        guard let wireAPI = channel.apiFormat.codexWireAPI else {
            throw ChannelPlanError.incompatible(agent: "Codex", format: channel.apiFormat.displayName)
        }
        let exposed = channel.models.filter {
            agents.codex.exposedModelIDs.contains($0.id) && !$0.modelID.isEmpty
        }
        guard !exposed.isEmpty else { throw ChannelPlanError.noMapping(agent: "Codex") }
        let defaultID = channel.model(id: agents.codex.defaultModelID)?.modelID
        let defaultModel = defaultID.flatMap { id in exposed.first { $0.modelID == id } } ?? exposed[0]
        // 选中的档位要在这个模型声明的档位里才写；否则留空，让 CLI 用它自己的默认。
        let usable = effort.flatMap { e in
            effLevelsMatch(defaultModel.reasoningLevels, e) ? e.rawValue : nil
        }
        return CodexChannelPlan(
            channelName: channel.name,
            baseURL: ChannelEndpoint.openAIBaseURL(channel.baseURL),
            apiKey: channel.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            wireAPI: wireAPI,
            defaultModelID: defaultModel.modelID,
            defaultEffort: usable,
            models: exposed.map {
                CodexChannelPlan.CatalogModel(
                    modelID: $0.modelID,
                    displayName: $0.label,
                    contextWindow: $0.contextWindow,
                    reasoningLevels: $0.reasoningLevels
                )
            }
        )
    }

    private func effLevelsMatch(_ declared: [String], _ effort: ThinkingEffort) -> Bool {
        declared.contains { $0.lowercased() == effort.rawValue }
    }
}
