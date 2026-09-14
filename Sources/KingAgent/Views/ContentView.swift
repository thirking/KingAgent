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
                    session: session,
                    host: host,
                    conversation: conv
                )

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
            } else if let projectID = session.selectedProjectID,
                      let project = store.project(id: projectID) {
                ContentUnavailableView {
                    Label(project.name, systemImage: "folder")
                } description: {
                    Text("已选中项目")
                } actions: {
                    Button("新建对话") {
                        session.createConversationInProject(projectID: project.id, store: store)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                ContentUnavailableView(
                    "选择一个对话",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("左侧选择主机下的项目对话，或新建对话")
                )
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct HeaderView: View {
    let title: String
    let subtitle: String

    @ObservedObject var session: SessionController
    let host: HostProfile
    let conversation: ConversationItem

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
            .fixedSize()

            ConnectionControls(
                session: session,
                host: host,
                conversation: conversation
            )
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
    }
}

/// 标题栏右侧：状态点 + 连接/断开
struct ConnectionControls: View {
    @ObservedObject var session: SessionController
    let host: HostProfile
    let conversation: ConversationItem

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)

            switch session.status {
            case .connected:
                Button {
                    Task {
                        await session.disconnectCurrentHost()
                    }
                } label: {
                    Text("断开")
                }

            case .connecting:
                ProgressView()
                    .controlSize(.small)

            default:
                Button {
                    session.rememberAgent(host.agentKind)
                    session.selectConversation(
                        id: conversation.id,
                        store: AppRoot.shared.store
                    )
                } label: {
                    Text("连接")
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 8)
    }

    private var statusDotColor: Color {
        switch session.status {
        case .connected:
            return .green
        case .connecting:
            return .yellow
        case .failed:
            return .red
        case .idle:
            return Color.secondary.opacity(0.5)
        }
    }
}
