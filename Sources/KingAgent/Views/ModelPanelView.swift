import SwiftUI

/// 顶栏 `cpu` 打开的模型设置面板：按当前对话的 Agent 变形。渠道本身在「渠道管理」面板里维护。
struct ModelPanelView: View {
    @ObservedObject var session: SessionController
    @ObservedObject var settings: ModelSettingsStore

    @Environment(\.dismiss) private var dismiss
    @State private var showChannels = false
    @State private var showRestoreConfirm = false
    @State private var showGrokLogoutConfirm = false

    private var kind: AgentKind { session.selectedAgentKind }

    /// 登录面板由 phase 驱动：开始登录即弹，点关闭即清。真值变化时会结束还在等待的远端进程。
    private var loginSheetPresented: Binding<Bool> {
        Binding(
            get: { session.grokLoginPhase != nil },
            set: { if !$0 { session.cancelGrokLogin() } }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            configPane
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            Divider()
            footer
        }
        .sheet(isPresented: $showChannels) {
            ChannelPanelView(settings: settings)
                .frame(width: 880, height: 600)
        }
        .sheet(isPresented: loginSheetPresented) {
            GrokLoginSheet(phase: session.grokLoginPhase) { session.cancelGrokLogin() }
        }
        .confirmationDialog(
            "退出 Grok 官方账号？",
            isPresented: $showGrokLogoutConfirm,
            titleVisibility: .visible
        ) {
            Button("退出登录", role: .destructive) {
                Task { await session.logoutGrok() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(logoutMessage)
        }
        .onAppear { Task { await session.refreshModel() } }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("模型设置")
                    .font(.title2.weight(.semibold))
                Text("\(kind.displayName) · 应用到当前对话所在的主机")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showChannels = true
            } label: {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("渠道管理")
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
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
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

    // MARK: - 右：按 Agent 变形的配置区

    private var configPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if kind == .grok, selectedChannel == nil {
                    // 官方模式：不写远端配置，但登录与代理都只在这时才用得上。
                    // 一个渠道都没有时就没有可挑的，直接进官方面板。
                    if !settings.channels.isEmpty {
                        channelPicker
                        Text("未选渠道，使用 Grok 官方端点与官方登录凭据。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Divider()
                    }
                    grokAuthSection
                    Divider()
                    officialGrokProxySection
                } else if settings.channels.isEmpty {
                    Text("还没有渠道。点右上角的渠道管理，先加一个渠道（Base URL + API Key + 模型列表）。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if let channel = selectedChannel {
                    channelPicker
                    channelSummary(channel)
                    Divider()
                    mappingSection(channel)
                } else {
                    channelPicker
                    Text("选一个渠道，然后配置模型映射。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(18)
        }
    }

    /// 渠道选择：只列当前 Agent 能用（API 格式兼容）的渠道。
    private var channelPicker: some View {
        HStack(spacing: 10) {
            Text("渠道")
                .font(.callout)
                .frame(width: 40, alignment: .leading)
            Menu {
                // grok 的官方模式是一等状态（登录与代理都只在这时用得上），必须能选回去；
                // 其余 Agent 的官方态由底部「恢复官方渠道」负责，不在这里占一项。
                if kind == .grok {
                    Button {
                        settings.agents.grok.channelID = nil
                        settings.agents.grok.modelID = nil
                        settings.save()
                    } label: {
                        if selectedChannelID == nil {
                            Label("官方渠道（不使用渠道）", systemImage: "checkmark")
                        } else {
                            Text("官方渠道（不使用渠道）")
                        }
                    }
                }
                ForEach(settings.channels) { channel in
                    Button {
                        select(channel)
                    } label: {
                        if channel.id == selectedChannelID {
                            Label(channel.name.isEmpty ? "未命名渠道" : channel.name, systemImage: "checkmark")
                        } else {
                            Text(channel.name.isEmpty ? "未命名渠道" : channel.name)
                        }
                    }
                    .disabled(!isUsable(channel))
                }
            } label: {
                Text(selectedChannel.map { $0.name.isEmpty ? "未命名渠道" : $0.name }
                     ?? (kind == .grok ? "官方渠道" : "（选择渠道）"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 240)
            Spacer()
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

                    Toggle("1M", isOn: Binding(
                        get: { settings.agents.claude.uses1M(slot) },
                        set: { on in
                            settings.agents.claude.set1M(on, for: slot)
                            settings.save()
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .help("在模型名后加 [1M] 标记，让 Claude Code 对这条映射启用 1M 上下文（真正发请求时会去掉标记）")

                    Text(ClaudeChannelPlan.claudeModelID(current?.modelID ?? "—",
                                                         oneMillion: settings.agents.claude.uses1M(slot)))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: Grok：一个渠道 + 一个模型

    /// grok 的官方身份在 `~/.grok/auth.json`，和写进 config.toml 的渠道是两回事：
    /// 用渠道时模型级 api_key 优先，官方登录掉了也照样能跑，只有恢复官方渠道后才会暴露。
    @ViewBuilder
    private var grokAuthSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(
                "官方登录",
                hint: "读远端 ~/.grok/auth.json。用渠道时不依赖它，恢复官方渠道后才会用到。"
            )
            HStack(spacing: 10) {
                Text("状态")
                    .font(.callout)
                    .frame(width: 64, alignment: .leading)
                if let auth = session.grokAuthStatus {
                    Label(authLabel(auth), systemImage: authIcon(auth))
                        .font(.callout)
                        .foregroundStyle(authColor(auth))
                    if let email = auth.email {
                        Text(email)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("未检测")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let state = session.grokAuthStatus?.state,
                   state == .valid || state == .refreshable {
                    Button("登出") { showGrokLogoutConfirm = true }
                        .disabled(session.status != .connected)
                        .help("删除远端 ~/.grok/auth.json；渠道配置不动")
                }
                Button("登录") { session.startGrokLogin() }
                    .disabled(session.status != .connected)
                    .help("在远端执行 grok login --device-auth，把设备码显示在这里")
            }
            if let auth = session.grokAuthStatus, auth.state != .valid {
                Text(auth.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            grokBillingRow
        }
    }

    /// 官方账号额度。登录成功后才有数字；渠道模式不影响展示——身份在 auth.json，与渠道无关。
    @ViewBuilder
    private var grokBillingRow: some View {
        let state = session.grokAuthStatus?.state
        if state == .valid || state == .refreshable {
            HStack(spacing: 10) {
                Text("用量")
                    .font(.callout)
                    .frame(width: 64, alignment: .leading)
                if let usage = session.grokBillingUsage, let pct = usage.creditUsagePercent {
                    Text("额度已用 \(Int(pct.rounded()))%")
                        .font(.callout)
                    if let start = usage.periodStart, let end = usage.periodEnd {
                        Text(Self.billingPeriodLabel(start: start, end: end))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let usage = session.grokBillingUsage, !usage.detail.isEmpty {
                    Text(usage.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("未查询")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("刷新") { Task { await session.refreshGrokBilling() } }
                    .disabled(session.status != .connected)
                    .help("重新请求官方账号额度（/billing?format=credits）")
            }
        }
    }

    private static func billingPeriodLabel(start: Date, end: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "M月d日"
        return "\(fmt.string(from: start)) ~ \(fmt.string(from: end))"
    }

    /// 官方渠道专用的代理：注入到远端 grok 命令前（HTTPS_PROXY/ALL_PROXY），
    /// 不写任何远端配置文件，所以没有「应用」这一步，填了就生效。
    private var officialGrokProxySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(
                "代理",
                hint: "官方端点（auth.x.ai / cli-chat-proxy.grok.com）需要代理才能访问的网络里必填；地址必须从远端主机可达"
            )
            HStack(spacing: 10) {
                Text("代理地址")
                    .font(.callout)
                    .frame(width: 64, alignment: .leading)
                TextField("如 http://192.168.1.10:7897", text: officialProxyBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                Text("留空 = 直连。发送消息时即时生效，无需应用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 改完即存：清洗成单行（粘贴多行时框里看不出、值里却留着换行），空串存 nil。
    private var officialProxyBinding: Binding<String> {
        Binding(
            get: {
                settings.agents.grok.officialProxyURL ?? ""
            },
            set: { raw in
                let cleaned = ChannelFieldSanitizer.singleLine(raw)
                settings.agents.grok.officialProxyURL = cleaned.isEmpty ? nil : cleaned
                settings.save()
            }
        )
    }

    private func authLabel(_ auth: GrokAuthStatus) -> String {
        switch auth.state {
        case .valid: return "已登录"
        case .refreshable: return "凭据已过期，可自动续期"
        case .loginRequired: return "未登录"
        case .unknown: return "检测失败"
        }
    }

    private func authIcon(_ auth: GrokAuthStatus) -> String {
        switch auth.state {
        case .valid: return "checkmark.circle.fill"
        case .refreshable: return "clock.arrow.circlepath"
        case .loginRequired: return "exclamationmark.triangle.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private func authColor(_ auth: GrokAuthStatus) -> Color {
        switch auth.state {
        case .valid: return .green
        case .refreshable: return .orange
        case .loginRequired: return .red
        case .unknown: return .secondary
        }
    }

    private func grokMapping(_ channel: ModelChannel) -> some View {
        let resolved = settings.grokAPIFormat(channel)
        return VStack(alignment: .leading, spacing: 10) {
            grokAuthSection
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
                Text("这个渠道还没有模型，先在渠道管理里给它添加模型。")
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
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func apply() {
        do {
            // codex 的档位写进 config.toml 的 model_reasoning_effort，所以要把当前选择带进 plan。
            let plan = try settings.plan(for: kind, effort: session.thinkingEffort)
            Task { await session.applyChannelSettings(plan) }
        } catch {
            session.modelError = error.localizedDescription
            session.modelStatus = "未应用"
        }
    }

    private var logoutMessage: String {
        """
        会删除当前主机上的 ~/.grok/auth.json，也就是 Grok 的官方登录凭据。\
        渠道配置（~/.grok/config.toml）不动——如果 [models].default 仍指向渠道，\
        Grok 依然会用渠道运行，只有切回官方模型时才会因为没凭据而需要重新登录。
        """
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
