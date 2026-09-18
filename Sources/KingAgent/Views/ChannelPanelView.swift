import SwiftUI

/// 渠道管理：左边挑渠道，右边直接编辑当前渠道（改完即存）。
/// 同时被模型设置弹窗的图标按钮和系统设置面板的「渠道管理」tab 使用。
struct ChannelPanelView: View {
    @ObservedObject var settings: ModelSettingsStore

    @State private var selectedID: UUID?
    @State private var pendingDelete: ModelChannel?
    @State private var revealKey = false

    var body: some View {
        HStack(spacing: 0) {
            list
                .frame(width: 220)
            Divider()
            editor
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .onAppear(perform: selectFirstIfNeeded)
        .onChange(of: settings.channels.map(\.id)) { _, ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = ids.first }
        }
        .confirmationDialog(
            "删除渠道「\(pendingDelete?.name ?? "")」？",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let channel = pendingDelete {
                    settings.removeChannel(id: channel.id)
                    selectedID = settings.channels.first?.id
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("会同时清掉各 Agent 里指向这个渠道的选择与映射，但不会改动远端主机上已经写好的配置。")
        }
    }

    // MARK: - 左：列表

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("渠道")
                    .font(.headline)
                Spacer()
                Button {
                    let fresh = ModelChannel()
                    settings.upsert(fresh)
                    selectedID = fresh.id
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .help("添加渠道")
            }
            .padding(.horizontal, 8)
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
                            row(channel)
                        }
                    }
                    .padding(6)
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ channel: ModelChannel) -> some View {
        let isSelected = channel.id == selectedID
        Button {
            selectedID = channel.id
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(channel.enabled ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(channel.name.isEmpty ? "未命名渠道" : channel.name)
                        .font(.callout)
                        .lineLimit(1)
                    Text(channel.models.isEmpty ? "没有模型" : "\(channel.models.count) 个模型")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        }
    }

    // MARK: - 右：编辑

    @ViewBuilder
    private var editor: some View {
        if let channel = settings.channels.first(where: { $0.id == selectedID }) {
            let b = binding(for: channel.id)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(channel.name.isEmpty ? "未命名渠道" : channel.name)
                            .font(.title3.weight(.semibold))
                        Spacer()
                        Button {
                            pendingDelete = channel
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }

                    Form {
                        TextField("名称", text: b.name, prompt: Text("火山"))
                        TextField("Base URL", text: b.baseURL, prompt: Text("https://ark.cn-beijing.volces.com/api/coding"))
                        Picker("API 格式", selection: b.apiFormat) {
                            ForEach(ChannelAPIFormat.allCases) { format in
                                Text(format.displayName).tag(format)
                            }
                        }
                        Toggle("启用", isOn: b.enabled)
                        if revealKey {
                            TextField("API Key", text: b.apiKey)
                                .font(.system(.body, design: .monospaced))
                        } else {
                            SecureField("API Key", text: b.apiKey)
                        }
                        TextField("代理", text: proxyText(b), prompt: Text("http://192.168.1.10:7897"))
                            .font(.system(.body, design: .monospaced))
                        Toggle("明文显示 API Key", isOn: $revealKey)
                    }
                    .formStyle(.columns)

                    Text("填基础地址即可，版本段由本面板按各 CLI 的约定拼：Claude Code 自己接 /v1/messages，Grok / Codex 的 base URL 会补上 /v1。代理当前只对 Grok 生效：访问该渠道时注入 HTTPS_PROXY/ALL_PROXY，留空直连；地址必须从远端主机可达。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider()

                    HStack {
                        Text("模型列表").font(.headline)
                        Spacer()
                        Text("上下文窗口与思考等级用于 Codex 的模型目录；思考等级用逗号分隔")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 6) {
                        ForEach(b.models) { $model in
                            modelRow($model, channel: b)
                        }
                    }

                    Button {
                        var next = b.wrappedValue
                        next.models.append(ChannelModel())
                        settings.upsert(next)
                    } label: {
                        Label("添加模型", systemImage: "plus")
                    }
                }
                .padding(16)
            }
        } else {
            Text("左边选一个渠道，或点「+」新建。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func modelRow(_ model: Binding<ChannelModel>, channel: Binding<ModelChannel>) -> some View {
        HStack(spacing: 6) {
            TextField("模型 ID", text: model.modelID, prompt: Text("glm-5.2"))
                .font(.system(.body, design: .monospaced))
            TextField("显示名", text: model.displayName, prompt: Text("同模型 ID"))
                .frame(width: 120)
            TextField("上下文窗口", text: contextText(model), prompt: Text("128000"))
                .frame(width: 92)
            TextField("思考等级", text: levelsText(model), prompt: Text("low, medium, high"))
                .frame(width: 160)
            Button {
                var next = channel.wrappedValue
                next.models.removeAll { $0.id == model.wrappedValue.id }
                settings.upsert(next)
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 辅助

    /// 选中的渠道走「改完即存」：所有输入都写回 store（`upsert` 里会清洗单行字段）。
    private func binding(for id: UUID) -> Binding<ModelChannel> {
        Binding(
            get: { settings.channels.first { $0.id == id } ?? ModelChannel(id: id) },
            set: { settings.upsert($0) }
        )
    }

    private func selectFirstIfNeeded() {
        if selectedID == nil || !settings.channels.contains(where: { $0.id == selectedID }) {
            selectedID = settings.channels.first?.id
        }
    }

    private func contextText(_ model: Binding<ChannelModel>) -> Binding<String> {
        Binding(
            get: { model.wrappedValue.contextWindow.map(String.init) ?? "" },
            set: { model.wrappedValue.contextWindow = Int($0.trimmingCharacters(in: .whitespaces)) }
        )
    }

    /// 代理是 optional 字段，界面按「空串 = 未设置」换算。
    private func proxyText(_ channel: Binding<ModelChannel>) -> Binding<String> {
        Binding(
            get: { channel.wrappedValue.proxyURL ?? "" },
            set: {
                let cleaned = $0.trimmingCharacters(in: .whitespaces)
                channel.wrappedValue.proxyURL = cleaned.isEmpty ? nil : cleaned
            }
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
