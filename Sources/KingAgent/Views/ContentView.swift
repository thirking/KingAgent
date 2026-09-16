import SwiftUI

@MainActor
final class AppRoot: ObservableObject {
    static let shared = AppRoot()
    let store = HostStore()
    let session = SessionController()
    @Published var showHostEditor = false
    @Published var editingHost: HostProfile?
    /// `showHostEditor` opened from the「主机」header's「新建主机」button rather than
    /// 「编辑主机」, which is what selects the ssh config picker over the blank form.
    @Published var isAddingHost = false
    @Published var showProjectEditor = false
    @Published var editingProject: ProjectItem?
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
        .sheet(isPresented: $session.showRenameConversation) {
            RenameConversationSheet(store: store, session: session)
        }
        .onAppear {
            session.bind(store: store)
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
                    session: session,
                    showTerminal: $showTerminal
                )

                ChatView(session: session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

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

    @ObservedObject var session: SessionController
    @Binding var showTerminal: Bool
    @State private var showModel = false

    /// 侧边栏收起后详情栏从窗口左缘起，系统红绿灯（到 79pt）和浮动在标题栏带里的
    /// 侧边栏按钮（100–148pt，macOS 26 实测）会压住顶栏文字；留到 156pt 让开它们。
    private static let collapsedLeadingInset: CGFloat = 156

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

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
                VStack(spacing: 0) {
                    ModelPanelView(session: session)
                    Divider()
                    HStack {
                        Spacer()
                        Button("完成") { showModel = false }
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(12)
                }
                .frame(width: 480, height: 560)
            }
        }
        .padding(.leading, isSidebarCollapsed ? Self.collapsedLeadingInset : 16)
        .padding(.trailing, 16)
        .frame(height: 56)
    }
}
