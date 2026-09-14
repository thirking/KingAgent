import SwiftUI

struct ModelPanelView: View {
    @ObservedObject var session: SessionController
    let host: HostProfile

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("远程模型配置")
                            .font(.headline)
                        Text("直接读写远程主机上的 Agent 配置文件，切换该主机后续会话使用的模型。")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        LabeledContent("Agent") {
                            Text(host.agentKind.displayName)
                        }
                        LabeledContent("配置路径") {
                            Text(session.modelSnapshot?.configPath ?? "—")
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        LabeledContent("当前状态") {
                            Text(session.modelStatus)
                        }

                        if let err = session.modelError {
                            Text(err)
                                .foregroundStyle(.red)
                                .font(.caption)
                        }

                        Divider()

                        Picker("模型", selection: $session.selectedModel) {
                            Text("（选择模型）").tag("")
                            ForEach(session.modelSnapshot?.availableModels ?? [], id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }

                        HStack {
                            TextField("或输入自定义模型 ID", text: $session.selectedModel)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        }

                        HStack {
                            Button("刷新远程配置") {
                                session.rememberAgent(host.agentKind)
                                Task { await session.refreshModel() }
                            }
                            Button("应用到远程") {
                                Task { await session.applyRemoteModel() }
                            }
                            .keyboardShortcut(.defaultAction)
                            .disabled(session.selectedModel.trimmingCharacters(in: .whitespaces).isEmpty || session.status != .connected)
                            Spacer()
                        }
                    }
                    .padding(8)
                }

                if let snap = session.modelSnapshot, !snap.rawConfig.isEmpty {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("配置预览")
                                .font(.headline)
                            ScrollView {
                                Text(snap.rawConfig)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 280)
                        }
                        .padding(8)
                    }
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("支持的配置位置")
                            .font(.headline)
                        Text("Claude Code → ~/.claude/settings.json 的 model 字段")
                        Text("Grok Build → ~/.grok/config.toml 的 [models].default")
                        Text("Codex → ~/.codex/config.toml 的 model 字段")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                }
            }
            .padding(16)
        }
        .onAppear {
            session.rememberAgent(host.agentKind)
            Task { await session.refreshModel() }
        }
    }
}
