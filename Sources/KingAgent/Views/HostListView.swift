import SwiftUI

struct HostListView: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @ObservedObject var root: AppRoot

    var body: some View {
        List(selection: Binding(
            get: { session.selectedHostID },
            set: { session.selectedHostID = $0 }
        )) {
            Section("主机") {
                ForEach(store.hosts) { host in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Circle()
                                .fill(session.selectedHostID == host.id ? statusColor : Color.secondary.opacity(0.35))
                                .frame(width: 8, height: 8)
                            Text(host.name)
                                .font(.body.weight(.medium))
                            Spacer()
                            if session.selectedHostID == host.id {
                                Menu {
                                    Button("编辑") {
                                        root.editingHost = host
                                        root.showHostEditor = true
                                    }
                                    Button("连接") {
                                        session.rememberAgent(host.agentKind)
                                        Task { await session.connect(host: host) }
                                    }
                                    Divider()
                                    Button("删除", role: .destructive) {
                                        store.remove(id: host.id)
                                        session.removeHostWorkspace(id: host.id)
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .foregroundStyle(.secondary)
                                }
                                .menuStyle(.borderlessButton)
                                .frame(width: 28)
                            }
                        }
                        Text(host.displayTarget)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(host.agentKind.displayName)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.vertical, 4)
                    .tag(host.id)
                    .contextMenu {
                        Button("编辑") {
                            root.editingHost = host
                            root.showHostEditor = true
                        }
                        Button("删除", role: .destructive) {
                            store.remove(id: host.id)
                            session.removeHostWorkspace(id: host.id)
                        }
                    }
                }
                .onDelete { indexSet in
                    let ids = indexSet.map { store.hosts[$0].id }
                    store.hosts.remove(atOffsets: indexSet)
                    store.save()
                    for id in ids {
                        session.removeHostWorkspace(id: id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button {
                    root.editingHost = HostProfile(name: "新主机", host: "", user: NSUserName())
                    root.showHostEditor = true
                } label: {
                    Label("添加主机", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(10)
        }
        .onChange(of: session.selectedHostID) { _, newValue in
            let host = store.hosts.first { $0.id == newValue }
            session.selectHost(host)
        }
    }

    private var statusColor: Color {
        switch session.status {
        case .connected: return .green
        case .connecting: return .yellow
        case .failed: return .red
        case .idle: return .orange
        }
    }
}

@MainActor
final class HostEditModel: ObservableObject {
    @Published var host: HostProfile
    init(host: HostProfile) {
        self.host = host
    }
}

struct HostEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: HostEditModel
    var onSave: (HostProfile) -> Void

    init(host: HostProfile, onSave: @escaping (HostProfile) -> Void) {
        self.model = HostEditModel(host: host)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.host.name.isEmpty ? "添加主机" : "编辑主机")
                .font(.title2.weight(.semibold))

            Form {
                TextField("名称", text: $model.host.name)
                TextField("主机 / IP", text: $model.host.host)
                TextField("用户", text: $model.host.user)
                TextField("端口", value: $model.host.port, format: .number)
                TextField("Identity 文件（可选）", text: $model.host.identityFile, prompt: Text("~/.ssh/id_ed25519"))
                TextField("远程项目路径", text: $model.host.remotePath, prompt: Text("~/projects/app"))
                Picker("远程 Agent", selection: $model.host.agentKind) {
                    ForEach(AgentKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                TextField("备注", text: $model.host.notes)
            }
            .formStyle(.columns)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    onSave(model.host)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.host.name.isEmpty || model.host.host.isEmpty || model.host.user.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}
