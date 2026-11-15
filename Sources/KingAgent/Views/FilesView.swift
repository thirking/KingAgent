import SwiftUI

@MainActor
final class FilesUIState: ObservableObject {
    @Published var isLoading = false
    @Published var saveFlash: String?
}

struct FilesView: View {
    @ObservedObject var session: SessionController
    @StateObject private var ui = FilesUIState()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("远程文件", systemImage: "folder")
                    .font(.headline)
                Spacer()
                Button {
                    session.toggleFilesPanel()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("收起远程文件")
                .accessibilityLabel("收起远程文件")
            }
            .padding(.horizontal, 12)
            .frame(height: HeaderView.titleBarHeight)
            .background { WindowTitleBar() }
            Divider()

            if session.selectedFilePath == nil {
                sidebar
            } else {
                VSplitView {
                    sidebar
                        .frame(minHeight: 140, idealHeight: 240)
                    editor
                        .frame(minHeight: 200)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if session.status == .connected, session.files.isEmpty, !session.remotePath.isEmpty {
                Task { await reload() }
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    session.goParent()
                    Task { await reload() }
                } label: {
                    Image(systemName: "chevron.up")
                }
                .help("上级目录")

                TextField("路径", text: $session.remotePath)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .onSubmit { Task { await reload() } }

                Button {
                    Task { await reload() }
                } label: {
                    if ui.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(ui.isLoading)
                .help("刷新")
            }
            .padding(8)

            if let err = session.fileError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
            }

            if session.status != .connected {
                ContentUnavailableView(
                    "未连接",
                    systemImage: "wifi.slash",
                    description: Text("连接主机后即可浏览远程文件")
                )
            } else if session.files.isEmpty && !ui.isLoading && session.fileError == nil {
                ContentUnavailableView(
                    "空目录",
                    systemImage: "folder",
                    description: Text(session.remotePath)
                )
            } else {
                List(session.files) { entry in
                    row(entry)
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func row(_ entry: RemoteFileEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                if !entry.isDirectory {
                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            open(entry)
        }
        .onTapGesture {
            if entry.isDirectory {
                open(entry)
            }
        }
        .contextMenu {
            if entry.isDirectory {
                Button("打开目录") { open(entry) }
            } else {
                Button("打开文件") { open(entry) }
            }
        }
    }

    private func open(_ entry: RemoteFileEntry) {
        if entry.isDirectory {
            session.remotePath = entry.path
            Task { await reload() }
        } else {
            Task { await session.openFile(entry) }
        }
    }

    private func reload() async {
        ui.isLoading = true
        await session.refreshFiles()
        ui.isLoading = false
    }

    private var editor: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.selectedFilePath ?? "未打开文件")
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let flash = ui.saveFlash {
                        Text(flash)
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                }
                Spacer()
                if session.selectedFilePath != nil {
                    if session.editorText != session.editorOriginal {
                        Text("未保存")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button("保存") {
                        Task {
                            let conversationID = session.selectedConversationID
                            let path = session.selectedFilePath
                            await session.saveFile()
                            guard session.selectedConversationID == conversationID,
                                  session.selectedFilePath == path else { return }
                            if session.fileError == nil {
                                ui.saveFlash = "已保存"
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                ui.saveFlash = nil
                            }
                        }
                    }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(session.editorText == session.editorOriginal)
                }
            }
            .padding(8)
            .background(.bar)

            TextEditor(text: $session.editorText)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.visible)
                .padding(4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
