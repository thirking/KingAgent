import SwiftUI

@MainActor
final class AppRoot: ObservableObject {
    static let shared = AppRoot()
    let store = HostStore()
    let session = SessionController()
    @Published var showHostEditor = false
    @Published var editingHost: HostProfile?
    @Published var showProjectEditor = false
    @Published var editingProject: ProjectItem?
}

struct ContentView: View {
    @ObservedObject private var root = AppRoot.shared
    @ObservedObject private var store = AppRoot.shared.store
    @ObservedObject private var session = AppRoot.shared.session

    private var selectedHost: HostProfile? {
        store.hosts.first { $0.id == session.selectedHostID }
    }

    private var selectedConversation: ConversationItem? {
        session.selectedConversationID.flatMap { store.conversation(id: $0) }
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store, session: session, root: root)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
        } detail: {
            detail
        }
        .sheet(isPresented: $root.showHostEditor) {
            if let host = root.editingHost {
                HostEditSheet(host: host) { updated in
                    store.upsert(updated)
                }
            }
        }
        .sheet(isPresented: $session.showNewConversation) {
            NewConversationSheet(store: store, session: session)
        }
        .onAppear {
            session.bind(store: store)
        }
        .toolbar {
            ToolbarItem(placement: .status) {
                statusChip
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        VStack(spacing: 0) {
            if let host = selectedHost, let conv = selectedConversation {
                HostHeaderView(session: session, host: host, conversation: conv)
                Divider()
                Picker("", selection: Binding(
                    get: { session.activeTab },
                    set: { session.activeTab = $0 }
                )) {
                    ForEach(WorkspaceTab.allCases) { tab in
                        Label(tab.rawValue, systemImage: tab.systemImage)
                            .tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(12)

                Group {
                    switch session.activeTab {
                    case .agent:
                        ChatView(session: session, host: host)
                    case .files:
                        FilesView(session: session)
                    case .terminal:
                        TerminalView(session: session, host: host)
                    case .model:
                        ModelPanelView(session: session, host: host)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "选择一个对话",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("左侧选择主机下的项目对话，或新建对话")
                )
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var statusChip: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(session.status.label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        switch session.status {
        case .connected: return .green
        case .connecting: return .yellow
        case .failed: return .red
        case .idle: return Color.secondary.opacity(0.5)
        }
    }
}

struct HostHeaderView: View {
    @ObservedObject var session: SessionController
    let host: HostProfile
    let conversation: ConversationItem

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("\(host.name) · \(host.displayTarget)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            switch session.status {
            case .connected:
                Button("断开") {
                    Task { await session.disconnectCurrentHost() }
                }
            case .connecting:
                ProgressView()
                    .controlSize(.small)
            default:
                Button("连接") {
                    session.rememberAgent(host.agentKind)
                    session.selectConversation(id: conversation.id, store: AppRoot.shared.store)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }
}
