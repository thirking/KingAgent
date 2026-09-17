import SwiftUI

/// 独立的渠道管理面板：新增 / 编辑渠道。不涉及某个 Agent 的模型映射，
/// 那部分留在 ModelPanelView。模型设置弹窗和系统设置 tab 都会打开它。
struct ChannelManagerView: View {
    @ObservedObject var settings: ModelSettingsStore
    /// 独立弹窗呈现时显示右上角关闭；嵌在设置 tab 里时关闭由外层负责。
    var showsCloseButton = false

    @Environment(\.dismiss) private var dismiss
    @State private var editingChannel: ModelChannel?
    @State private var isNewChannel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("渠道管理")
                    .font(.headline)
                Spacer()
                if showsCloseButton {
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
        .sheet(item: $editingChannel) { channel in
            ChannelEditSheet(channel: channel, isNew: isNewChannel) { saved in
                settings.upsert(saved)
            }
        }
    }

    private func channelRow(_ channel: ModelChannel) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(channel.enabled ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(channel.name.isEmpty ? "未命名渠道" : channel.name)
                    .font(.callout)
                    .lineLimit(1)
                Text("\(channel.models.count) 个模型")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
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
    }
}

// MARK: - 渠道编辑

struct ChannelEditSheet: View {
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
                Text("上下文窗口与思考等级会用于 Codex 的模型目录；单行字段粘贴多行时只取第一行")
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
