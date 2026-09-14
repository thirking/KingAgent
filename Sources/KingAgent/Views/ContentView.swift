import SwiftUI

@MainActor
final class AppRoot: ObservableObject {
    static let shared = AppRoot()
    let store = HostStore()
    let session = SessionController()
    @Published var showHostEditor = false
    @Published var editingHost: HostProfile?
}

struct ContentView: View {
    @ObservedObject private var root = AppRoot.shared
    @ObservedObject private var store = AppRoot.shared.store
    @ObservedObject private var session = AppRoot.shared.session

    private var selectedHost: HostProfile? {
        store.hosts.first { $0.id == session.selectedHostID }
    }

    var body: some View {
        NavigationSplitView {
            HostListView(store: store, session: session, root: root)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
        } detail: {
            detail
        }
        .sheet(isPresented: $root.showHostEditor) {
            if let host = root.editingHost {
                HostEditSheet(host: host) { updated in
                    store.upsert(updated)
                    session.hostProfileUpdated(updated)
                }
            }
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
            if let host = selectedHost {
                HostHeaderView(session: session, host: host)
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
                    "选择或添加主机",
                    systemImage: "server.rack",
                    description: Text("通过 SSH 连接远程项目，在桌面上驱动远程编码 Agent。")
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

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name)
                    .font(.headline)
                Text("\(host.displayTarget)  ·  \(host.remotePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            switch session.status {
            case .connected:
                Button("断开") {
                    Task { await session.disconnect() }
                }
            case .connecting:
                ProgressView()
                    .controlSize(.small)
            default:
                Button("连接") {
                    session.rememberAgent(host.agentKind)
                    Task { await session.connect(host: host) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }
}
