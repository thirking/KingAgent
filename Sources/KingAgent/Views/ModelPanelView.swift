import SwiftUI

/// 顶栏 `cpu` 打开的模型设置面板：左边是全局渠道，右边按当前对话的 Agent 变形。
struct ModelPanelView: View {
    @ObservedObject var session: SessionController
    @ObservedObject var settings: ModelSettingsStore

    @Environment(\.dismiss) private var dismiss
    @State private var editingChannel: ModelChannel?
    @State private var isNewChannel = false
    @State private var showRestoreConfirm = false

    private var kind: AgentKind { session.selectedAgentKind }

    var body: some View {
        HStack(spacing: 0) {
            channelList
                .frame(width: 240)
            Divider()
            configPane
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay(alignment: .topTrailing) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("关闭")
            .padding(10)
        }
        .padding(12)
        .sheet(item: $editingChannel) { channel in
            ChannelEditSheet(channel: channel, isNew: isNewChannel) { saved in
                settings.upsert(saved)
                if selectedChannelID == nil {
                    select(saved)
                }
            }
        }
        .onAppear { Task { await session.refreshModel() } }
    }

    // MARK: - 当前 Agent 选中的渠道

    private var selectedChannelID: UUID? {
        switch kind {
        case .claude: return settings.agents.claude.channelID
        case .grok: return settings.agents.grok.channelID
        case .codex: return settings.agents.codex.channelID
        }
    }

    private var selectedChannel: ModelChannel? {
        settings.channel(id: selectedChannelID)
    }

    private func select(_ channel: ModelChannel) {
        switch kind {
        case .claude: settings.agents.claude.channelID = channel.id
        case .grok:
            settings.agents.grok.channelID = channel.id
            if channel.model(id: settings.agents.grok.modelID) == nil {
                settings.agents.grok.modelID = nil
            }
        case .codex:
            settings.agents.codex.channelID = channel.id
            settings.agents.codex.exposedModelIDs = settings.agents.codex.exposedModelIDs
                .intersection(channel.models.map(\.id))
            if channel.model(id: settings.agents.codex.defaultModelID) == nil {
                settings.agents.codex.defaultModelID = nil
            }
        }
        settings.save()
    }

    private func isUsable(_ channel: ModelChannel) -> Bool {
        switch kind {
        case .claude: return channel.apiFormat.usableByClaude
        case .grok: return true
        case .codex: return channel.apiFormat.usableByCodex
        }
    }

    // MARK: - 左：渠道列表

    private var channelList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("渠道")
                    .font(.headline)
                Spacer()
                Button {
                    isNewChannel = true
                    editingChannel = ModelChannel()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .help("添加渠道")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if settings.channels.isEmpty {
                Text("还没有渠道")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(settings.channels) { channel in
                            channelRow(channel)
                        }
                    }
                    .padding(6)
                }
            }

            Divider()

            Button {
                isNewChannel = true
                editingChannel = ModelChannel()
            } label: {
                Label("添加渠道", systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private func channelRow(_ channel: ModelChannel) -> some View {
        let usable = isUsable(channel)
        let isSelected = selectedChannelID == channel.id
        HStack(spacing: 8) {
            Button {
                select(channel)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(channel.enabled ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(channel.name.isEmpty ? "未命名渠道" : channel.name)
                            .font(.callout)
                            .lineLimit(1)
                        Text(usable ? "\(channel.models.count) 个模型" : "不支持 \(kind.displayName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!usable)

            Button {
                isNewChannel = false
                editingChannel = channel
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("编辑渠道")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        }
        .opacity(usable ? 1 : 0.5)
    }

    // MARK: - 右：按 Agent 变形的配置区

    private var configPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(kind.displayName) 模型设置")
                    .font(.title3.weight(.semibold))

                if settings.channels.isEmpty {
                    Text("先在左侧添加一个渠道（Base URL + API Key + 模型列表），再回来配置模型映射。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if let channel = selectedChannel {
                    channelSummary(channel)
                    Divider()
                    mappingSection(channel)
                } else {
                    Text("在左侧选择一个渠道，然后配置模型映射。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Divider()
                footer
            }
            .padding(16)
        }
    }

    private func channelSummary(_ channel: ModelChannel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(channel.name.isEmpty ? "未命名渠道" : channel.name)
                    .font(.headline)
                Text(channel.apiFormat.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !isUsable(channel) {
                    Text("\(kind.displayName) 不支持该 API 格式")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.trailing, 24)
                }
            }
            Text(channel.baseURL.isEmpty ? "（未填 Base URL）" : channel.baseURL)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if !channel.baseURL.isEmpty {
                Text("写入 \(kind.displayName)：\(effectiveBaseURL(channel))")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    /// 三家 CLI 对版本段的约定不同，这里按当前 Agent 换算成真正会写下去的那个地址。
    private func effectiveBaseURL(_ channel: ModelChannel) -> String {
        switch kind {
        case .claude: return ChannelEndpoint.claudeBaseURL(channel.baseURL)
        case .grok, .codex: return ChannelEndpoint.openAIBaseURL(channel.baseURL)
        }
    }

    @ViewBuilder
    private func mappingSection(_ channel: ModelChannel) -> some View {
        switch kind {
        case .claude: claudeMapping(channel)
        case .grok: grokMapping(channel)
        case .codex: codexMapping(channel)
        }
    }

    // MARK: Claude：三个槽位各映射一个渠道模型

    private func claudeMapping(_ channel: ModelChannel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                "模型映射",
                hint: "写入 ~/.claude/settings.json 的 ANTHROPIC_DEFAULT_*_MODEL，并清掉 ANTHROPIC_MODEL / SMALL_FAST / SUBAGENT 等旧模型指定——它们会盖过这里的映射"
            )
            ForEach(ClaudeSlot.allCases) { slot in
                let current = channel.model(id: settings.agents.claude.modelID(for: slot))
                HStack(spacing: 10) {
                    Text(slot.displayName)
                        .font(.callout)
                        .frame(width: 64, alignment: .leading)
                    Menu {
                        Button("（未设置）") {
                            settings.agents.claude.setModelID(nil, for: slot)
                            settings.save()
                        }
                        ForEach(channel.models) { model in
                            Button(model.label) {
                                settings.agents.claude.setModelID(model.id, for: slot)
                                settings.save()
                            }
                        }
                    } label: {
                        Text(current?.label ?? "（未设置）")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(width: 220)

                    Text(current?.modelID ?? "—")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: Grok：一个渠道 + 一个模型

    private func grokMapping(_ channel: ModelChannel) -> some View {
        let resolved = settings.grokAPIFormat(channel)
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeader("模型", hint: "写入 ~/.grok/config.toml 的 [models].default 与 [model.kingagent]")
            HStack(spacing: 10) {
                Text("默认模型")
                    .font(.callout)
                    .frame(width: 64, alignment: .leading)
                Menu {
                    Button("（未设置）") {
                        settings.agents.grok.modelID = nil
                        settings.save()
                    }
                    ForEach(channel.models) { model in
                        Button(model.label) {
                            settings.agents.grok.modelID = model.id
                            settings.save()
                        }
                    }
                } label: {
                    Text(channel.model(id: settings.agents.grok.modelID)?.label ?? "（未设置）")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 220)

                Text(channel.model(id: settings.agents.grok.modelID)?.modelID ?? "—")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Text("协议")
                    .font(.callout)
                    .frame(width: 64, alignment: .leading)
                Menu {
                    Button("跟随渠道（\(channel.apiFormat.displayName)）") {
                        settings.agents.grok.apiFormatOverride = nil
                        settings.save()
                    }
                    ForEach(ChannelAPIFormat.allCases) { format in
                        Button(format.displayName) {
                            settings.agents.grok.apiFormatOverride = format
                            settings.save()
                        }
                    }
                } label: {
                    Text(resolved.displayName)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 220)

                Text("api_backend = \"\(resolved.grokAPIBackend)\"")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            if resolved == .openAIResponses {
                Text("自建中转站的 Responses 实现常缺字段（如 output_tokens_details、summary），会报 serialization error；换另外两种协议通常可用。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: Codex：挑出要暴露给 /model 的模型 + 默认项

    private func codexMapping(_ channel: ModelChannel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                "模型映射",
                hint: "勾选的模型会写进 \(ModelChannel.codexCatalogFile)，让 Codex 的 /model 列出它们"
            )

            if channel.models.isEmpty {
                Text("这个渠道还没有模型，先在左侧编辑渠道添加。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    codexHeaderRow
                    Divider()
                    ForEach(channel.models) { model in
                        codexRow(model)
                        Divider()
                    }
                }
                .background {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.04))
                }

                HStack(spacing: 10) {
                    Text("默认模型")
                        .font(.callout)
                    Menu {
                        let exposed = channel.models.filter { settings.agents.codex.exposedModelIDs.contains($0.id) }
                        if exposed.isEmpty {
                            Text("先勾选模型")
                        } else {
                            ForEach(exposed) { model in
                                Button(model.label) {
                                    settings.agents.codex.defaultModelID = model.id
                                    settings.save()
                                }
                            }
                        }
                    } label: {
                        Text(defaultCodexModel(channel)?.label ?? "（自动取第一个）")
                    }
                    .frame(width: 220)
                    Spacer()
                }
            }
        }
    }

    private func defaultCodexModel(_ channel: ModelChannel) -> ChannelModel? {
        if let model = channel.model(id: settings.agents.codex.defaultModelID) { return model }
        return channel.models.first { settings.agents.codex.exposedModelIDs.contains($0.id) }
    }

    private var codexHeaderRow: some View {
        HStack(spacing: 8) {
            Text("加入 /model")
                .frame(width: 84, alignment: .leading)
            Text("菜单显示名")
                .frame(width: 150, alignment: .leading)
            Text("实际请求模型")
                .frame(width: 150, alignment: .leading)
            Text("上下文窗口")
                .frame(width: 90, alignment: .leading)
            Text("思考等级")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func codexRow(_ model: ChannelModel) -> some View {
        let binding = Binding<Bool>(
            get: { settings.agents.codex.exposedModelIDs.contains(model.id) },
            set: { on in
                if on {
                    settings.agents.codex.exposedModelIDs.insert(model.id)
                } else {
                    settings.agents.codex.exposedModelIDs.remove(model.id)
                    if settings.agents.codex.defaultModelID == model.id {
                        settings.agents.codex.defaultModelID = nil
                    }
                }
                settings.save()
            }
        )
        return HStack(spacing: 8) {
            Toggle("", isOn: binding)
                .labelsHidden()
                .frame(width: 84, alignment: .leading)
            Text(model.label)
                .frame(width: 150, alignment: .leading)
                .lineLimit(1)
            Text(model.modelID)
                .font(.system(.caption, design: .monospaced))
                .frame(width: 150, alignment: .leading)
                .lineLimit(1)
            Text(model.contextWindow.map(String.init) ?? "—")
                .frame(width: 90, alignment: .leading)
            Text(model.reasoningLevels.isEmpty ? "—" : model.reasoningLevels.joined(separator: ", "))
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(1)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func sectionHeader(_ title: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 底部：应用 / 状态

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("应用到远端主机") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedChannel == nil || session.status != .connected)
                Button("重新读取远端") {
                    Task { await session.refreshModel() }
                }
                Spacer()
                Button("恢复官方渠道") { showRestoreConfirm = true }
                    .disabled(session.status != .connected)
                    .help("删除本面板写进远端配置的渠道信息")
            }
            .confirmationDialog(
                "恢复官方渠道？",
                isPresented: $showRestoreConfirm,
                titleVisibility: .visible
            ) {
                Button("恢复官方渠道", role: .destructive) {
                    Task { await session.restoreOfficialChannel() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(restoreMessage)
            }

            if !session.modelStatus.isEmpty {
                Text(session.modelStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let err = session.modelError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text("应用会写入当前对话所在主机上 \(kind.displayName) 的配置文件。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func apply() {
        do {
            let plan = try settings.plan(for: kind)
            Task { await session.applyChannelSettings(plan) }
        } catch {
            session.modelError = error.localizedDescription
            session.modelStatus = "未应用"
        }
    }

    private var restoreMessage: String {
        let target: String
        switch kind {
        case .claude:
            target = """
            会从当前主机的 ~/.claude/settings.json 删除 ANTHROPIC_BASE_URL、ANTHROPIC_AUTH_TOKEN、\
            全部 ANTHROPIC_DEFAULT_* 别名默认值，以及 ANTHROPIC_MODEL / ANTHROPIC_SMALL_FAST_MODEL / \
            CLAUDE_CODE_SUBAGENT_MODEL 这类模型指定，Claude Code 回到官方端点与默认模型。
            """
        case .grok:
            target = """
            会从当前主机的 ~/.grok/config.toml 删除 [model.kingagent] 段与 [models].default，\
            Grok 回到内置默认模型。
            """
        case .codex:
            target = """
            会从当前主机的 ~/.codex/config.toml 删除 model_provider、model、model_catalog_json \
            与 [model_providers.kingagent] 段，并删除 kingagent-model-catalog.json，Codex 回到官方模型列表。
            """
        }
        return target + " 只删本面板写过的键，这些键被覆盖前的原值不会自动还原。"
    }
}

// MARK: - 渠道编辑

private struct ChannelEditSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var draft: ModelChannel
    @State private var revealKey = false
    private let isNew: Bool
    private let onSave: (ModelChannel) -> Void

    init(channel: ModelChannel, isNew: Bool, onSave: @escaping (ModelChannel) -> Void) {
        self._draft = State(initialValue: channel)
        self.isNew = isNew
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "添加渠道" : "编辑渠道")
                .font(.title2.weight(.semibold))

            Form {
                TextField("名称", text: $draft.name, prompt: Text("火山"))
                TextField("Base URL", text: $draft.baseURL, prompt: Text("https://ark.cn-beijing.volces.com/api/coding"))
                Picker("API 格式", selection: $draft.apiFormat) {
                    ForEach(ChannelAPIFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                Toggle("启用", isOn: $draft.enabled)
                if revealKey {
                    TextField("API Key", text: $draft.apiKey)
                        .font(.system(.body, design: .monospaced))
                } else {
                    SecureField("API Key", text: $draft.apiKey)
                }
                Toggle("明文显示 API Key", isOn: $revealKey)
            }
            .formStyle(.columns)

            Text("填基础地址即可，版本段由本面板按各 CLI 的约定拼：Claude Code 自己接 /v1/messages，Grok / Codex 的 base URL 会补上 /v1。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            HStack {
                Text("模型列表").font(.headline)
                Spacer()
                Text("上下文窗口与思考等级会用于 Codex 的模型目录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                VStack(spacing: 6) {
                    ForEach($draft.models) { $model in
                        modelRow($model)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 180)

            Button {
                draft.models.append(ChannelModel())
            } label: {
                Label("添加模型", systemImage: "plus")
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    onSave(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 680)
    }

    private func modelRow(_ model: Binding<ChannelModel>) -> some View {
        HStack(spacing: 6) {
            TextField("模型 ID", text: model.modelID, prompt: Text("glm-5.2"))
                .font(.system(.body, design: .monospaced))
            TextField("显示名", text: model.displayName, prompt: Text("同模型 ID"))
                .frame(width: 130)
            TextField("上下文窗口", text: contextText(model), prompt: Text("128000"))
                .frame(width: 96)
            TextField("思考等级", text: levelsText(model), prompt: Text("low, medium, high"))
                .frame(width: 170)
            Button {
                draft.models.removeAll { $0.id == model.wrappedValue.id }
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func contextText(_ model: Binding<ChannelModel>) -> Binding<String> {
        Binding(
            get: { model.wrappedValue.contextWindow.map(String.init) ?? "" },
            set: { model.wrappedValue.contextWindow = Int($0.trimmingCharacters(in: .whitespaces)) }
        )
    }

    private func levelsText(_ model: Binding<ChannelModel>) -> Binding<String> {
        Binding(
            get: { model.wrappedValue.reasoningLevels.joined(separator: ", ") },
            set: {
                model.wrappedValue.reasoningLevels = $0
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
        )
    }
}
