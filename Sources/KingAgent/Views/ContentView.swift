import SwiftUI
import AppKit

@MainActor
final class AppRoot: ObservableObject {
    static let shared = AppRoot()
    let store = HostStore()
    let session = SessionController()
    let modelSettings = ModelSettingsStore()
    @Published var showHostEditor = false
    @Published var editingHost: HostProfile?
    /// `showHostEditor` opened from the「主机」header's「新建主机」button rather than
    /// 「编辑主机」, which is what selects the ssh config picker over the blank form.
    @Published var isAddingHost = false
    @Published var showProjectEditor = false
    @Published var editingProject: ProjectItem?
    /// `showProjectEditor` opened from「添加项目」rather than「编辑项目」, which is what
    /// decides between creating a project and renaming an existing one.
    @Published var isAddingProject = false
    /// 侧边栏底部「设置」打开的系统设置面板。
    @Published var showSystemSettings = false
}

struct ContentView: View {
    @ObservedObject private var root = AppRoot.shared
    @ObservedObject private var store = AppRoot.shared.store
    @ObservedObject private var session = AppRoot.shared.session
    @State private var showTerminal = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    private var selectedHost: HostProfile? {
        store.hosts.first { $0.id == session.selectedHostID }
    }

    private var selectedConversation: ConversationItem? {
        session.selectedConversationID.flatMap { store.conversation(id: $0) }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(store: store, session: session, root: root)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
        } detail: {
            detail
        }
        .inspector(isPresented: $session.showSubagentPanel) {
            SubagentPanelView(session: session)
                .inspectorColumnWidth(min: 320, ideal: 420, max: 720)
        }
        .sheet(isPresented: $root.showHostEditor) {
            if let host = root.editingHost {
                HostEditSheet(
                    host: host,
                    isAddingHost: root.isAddingHost,
                    existingAliases: Set(store.hosts.compactMap(\.sshConfigAlias))
                ) { updated in
                    store.upsert(updated)
                }
            }
        }
        .sheet(isPresented: $session.showNewConversation) {
            NewConversationSheet(store: store, session: session)
        }
        .sheet(isPresented: $root.showProjectEditor) {
            if let project = root.editingProject, let host = store.host(id: project.hostID) {
                ProjectEditSheet(
                    host: host,
                    store: store,
                    project: project,
                    isAdding: root.isAddingProject
                )
                .id("\(project.id)-\(root.isAddingProject)")
            }
        }
        .sheet(isPresented: $session.showRenameConversation) {
            RenameConversationSheet(store: store, session: session)
        }
        .sheet(isPresented: $root.showSystemSettings) {
            SettingsPanelView(settings: root.modelSettings)
        }
        .onAppear {
            session.bind(store: store)
            session.attach(root.modelSettings)
        }
    }

    @ViewBuilder
    private var detail: some View {
        VStack(spacing: 0) {
            if let host = selectedHost, let conv = selectedConversation {
                HeaderView(
                    title: conv.title,
                    subtitle: "\(host.name) · \(host.displayTarget)",
                    isSidebarCollapsed: columnVisibility == .detailOnly,
                    store: store,
                    session: session,
                    modelSettings: root.modelSettings,
                    showTerminal: $showTerminal
                )

                ChatView(
                    session: session,
                    modelSettings: root.modelSettings,
                    projectName: store.project(id: conv.projectID)?.name ?? ""
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // 悬浮面板：只占自己那一块，聊天区其余部分照常可点可滚。
                    .overlay(alignment: .topTrailing) {
                        EnvironmentPanelView(session: session)
                            .padding(.top, 12)
                            .padding(.trailing, 24)
                    }

                if showTerminal {
                    Divider()
                    TerminalView(session: session)
                        .frame(height: 300)
                }
            } else {
                ContentUnavailableView(
                    "选择一个对话",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("左侧选择主机下的项目对话，或新建对话")
                )
                // Must fill the pane, otherwise the stack shrinks to this view's
                // intrinsic size and the `.background` below paints a small opaque
                // rectangle instead of covering the whole detail column.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// macOS 26 Liquid Glass circle, Finder-style, with an explicit hover tint —
/// `Glass.interactive()` alone never registered hover behind a `.plain` button,
/// so the fill is driven by `onHover`. Older systems get the tint without the glass.
private struct HeaderIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        if #available(macOS 26.0, *) {
            button.glassEffect(.regular.interactive(), in: Circle())
        } else {
            button
        }
    }

    private var button: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
                .background {
                    Circle()
                        .fill(Color.primary.opacity(isHovered ? 0.12 : 0))
                }
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

struct HeaderView: View {
    let title: String
    let subtitle: String
    let isSidebarCollapsed: Bool

    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @ObservedObject var modelSettings: ModelSettingsStore
    @Binding var showTerminal: Bool
    @State private var showModel = false

    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @State private var editingConversationID: UUID?
    @State private var clickMonitor: Any?
    @FocusState private var titleFocused: Bool

    /// 侧边栏收起后详情栏从窗口左缘起，系统红绿灯（到 79pt）和浮动在标题栏带里的
    /// 侧边栏按钮（100–148pt，macOS 26 实测）会压住顶栏文字；留到 156pt 让开它们。
    private static let collapsedLeadingInset: CGFloat = 156

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                titleRow

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 12)

            HeaderIconButton(
                systemImage: showTerminal ? "terminal.fill" : "terminal",
                help: showTerminal ? "收起终端" : "展开终端"
            ) {
                withAnimation(.easeInOut(duration: 0.15)) { showTerminal.toggle() }
            }
            .foregroundStyle(showTerminal ? Color.accentColor : Color.secondary)

            HeaderIconButton(systemImage: "cpu", help: "远程模型配置") {
                showModel.toggle()
            }
            .sheet(isPresented: $showModel) {
                ModelPanelView(session: session, settings: modelSettings)
                    .frame(width: 780, height: 620)
            }
        }
        .padding(.leading, isSidebarCollapsed ? Self.collapsedLeadingInset : 16)
        .padding(.trailing, 16)
        .frame(height: 56)
        // 编辑中切走对话时收尾；鼠标点击已在事件监听里提交，这里是键盘切换等路径的兜底。
        .onChange(of: session.selectedConversationID) { _, _ in
            endTitleEdit()
        }
        .onDisappear { removeClickMonitor() }
    }

    @ViewBuilder
    private var titleRow: some View {
        if isEditingTitle {
            TextField("对话名称", text: $titleDraft)
                .textFieldStyle(.plain)
                .font(.headline)
                .focused($titleFocused)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.06))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
                }
                .frame(maxWidth: 420, alignment: .leading)
                .onSubmit { commitTitle() }
                .onChange(of: titleFocused) { _, focused in
                    if !focused { commitTitle() }
                }
                .onAppear { titleFocused = true }
                // 这里没有真的「取消」按钮可以挂 Esc，用零尺寸按钮承载 cancelAction 快捷键。
                .background {
                    Button("", action: cancelTitleEdit)
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                }
        } else {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture { beginTitleEdit() }
                .help("点击修改标题")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func beginTitleEdit() {
        editingConversationID = session.selectedConversationID
        titleDraft = title
        isEditingTitle = true
        installClickMonitor()
    }

    /// 回车、点框外（含失焦、切对话）都算保存；空标题原样放弃。
    private func commitTitle() {
        guard let id = editingConversationID, id == session.selectedConversationID else { return }
        let name = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        endTitleEdit()
        guard !name.isEmpty, name != title else { return }
        store.renameConversation(id: id, title: name)
    }

    private func cancelTitleEdit() {
        endTitleEdit()
    }

    private func endTitleEdit() {
        editingConversationID = nil
        isEditingTitle = false
    }

    /// macOS 上点到不可聚焦的空白处不会让文本框失焦，所以用它补上「点框外 = 提交」。
    /// 监听只旁观事件不改写，因此不影响窗口拖拽、聊天选取和终端输入。
    /// 编辑结束时不在这里移除：避免在回调内部移除自身监听。非编辑状态下它只是一次
    /// 会被 guard 挡掉的空调用，改由下次编辑重装、视图消失时释放。
    private func installClickMonitor() {
        removeClickMonitor()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            MainActor.assumeIsolated {
                if !clickLandsOnTextEditor(event) { commitTitle() }
            }
            return event
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    /// 命中测试落在文本编辑器上就是框内（判断不出来时一律当作框内，宁可漏提交也不误提交）。
    private func clickLandsOnTextEditor(_ event: NSEvent) -> Bool {
        guard let content = event.window?.contentView else { return true }
        return content.hitTest(content.convert(event.locationInWindow, from: nil)) is NSTextView
    }
}
