import SwiftUI

/// Sidebar: Host → Project → Conversation
struct SidebarView: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @ObservedObject var root: AppRoot

    var body: some View {
        List(selection: Binding(
            get: { session.selectedConversationID },
            set: { newValue in
                session.selectConversation(id: newValue, store: store)
            }
        )) {
            ForEach(store.hosts) { host in
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { store.expandedHostIDs.contains(host.id) },
                        set: { expanded in
                            if expanded {
                                store.expandedHostIDs.insert(host.id)
                            } else {
                                store.expandedHostIDs.remove(host.id)
                            }
                        }
                    )
                ) {
                    hostContent(host)
                } label: {
                    hostLabel(host)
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
        .onAppear {
            // Expand path to current conversation
            if let cid = session.selectedConversationID,
               let conv = store.conversation(id: cid) {
                store.expandedHostIDs.insert(conv.hostID)
                store.expandedProjectIDs.insert(conv.projectID)
            }
        }
    }

    @ViewBuilder
    private func hostLabel(_ host: HostProfile) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(hostStatusColor(host))
                .frame(width: 8, height: 8)
            Image(systemName: "server.rack")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name)
                    .font(.body.weight(.medium))
                Text(host.displayTarget)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("新建对话") {
                    session.openNewConversationSheet(hostID: host.id)
                }
                Button("添加项目") {
                    root.editingProject = ProjectItem(hostID: host.id, name: "", remotePath: "")
                    // reuse conversation sheet path via openNewConversation
                    session.newConversationHostID = host.id
                    session.newConversationUseExistingProject = false
                    session.newConversationProjectName = ""
                    session.newConversationProjectPath = host.remotePath
                    session.showNewConversation = true
                }
                Button("编辑主机") {
                    root.editingHost = host
                    root.showHostEditor = true
                }
                Divider()
                Button("删除主机", role: .destructive) {
                    session.removeHost(id: host.id, store: store)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
        }
    }

    @ViewBuilder
    private func hostContent(_ host: HostProfile) -> some View {
        let projects = store.projects(hostID: host.id)
        if projects.isEmpty {
            Button("新建对话") {
                session.openNewConversationSheet(hostID: host.id)
            }
            .buttonStyle(.borderless)
            .padding(.leading, 8)
            .padding(.vertical, 4)
        } else {
            ForEach(projects) { project in
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { store.expandedProjectIDs.contains(project.id) },
                        set: { expanded in
                            if expanded {
                                store.expandedProjectIDs.insert(project.id)
                            } else {
                                store.expandedProjectIDs.remove(project.id)
                            }
                        }
                    )
                ) {
                    projectContent(project)
                } label: {
                    projectLabel(project)
                }
            }
        }
    }

    @ViewBuilder
    private func projectLabel(_ project: ProjectItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(project.name)
                    .font(.callout.weight(.medium))
                Text(project.remotePath)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Menu {
                Button("在此项目新建对话") {
                    session.newConversationHostID = project.hostID
                    session.newConversationUseExistingProject = true
                    session.newConversationSelectedProjectID = project.id
                    session.newConversationProjectName = project.name
                    session.newConversationProjectPath = project.remotePath
                    session.showNewConversation = true
                }
                Button("删除项目", role: .destructive) {
                    session.removeProject(id: project.id, store: store)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
        }
    }

    @ViewBuilder
    private func projectContent(_ project: ProjectItem) -> some View {
        let convs = store.conversations(projectID: project.id)
        if convs.isEmpty {
            Button("新建对话") {
                session.newConversationHostID = project.hostID
                session.newConversationUseExistingProject = true
                session.newConversationSelectedProjectID = project.id
                session.newConversationProjectName = project.name
                session.newConversationProjectPath = project.remotePath
                session.showNewConversation = true
            }
            .buttonStyle(.borderless)
            .padding(.leading, 12)
            .padding(.vertical, 4)
        } else {
            ForEach(convs) { conv in
                conversationRow(conv)
                    .tag(conv.id)
                    .contextMenu {
                        Button("重命名") {
                            store.renameConversation(id: conv.id, title: conv.title + " *")
                        }
                        Button("删除对话", role: .destructive) {
                            session.removeConversation(id: conv.id, store: store)
                        }
                    }
            }
        }
    }

    @ViewBuilder
    private func conversationRow(_ conv: ConversationItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "bubble.left")
                .foregroundStyle(session.selectedConversationID == conv.id ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(conv.title)
                    .font(.callout)
                    .lineLimit(1)
                Text(conv.agentKind.displayName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func hostStatusColor(_ host: HostProfile) -> Color {
        guard session.selectedHostID == host.id else {
            return hostSSHAlive(host) ? .green : Color.secondary.opacity(0.4)
        }
        switch session.status {
        case .connected: return .green
        case .connecting: return .yellow
        case .failed: return .red
        case .idle: return .orange
        }
    }

    private func hostSSHAlive(_ host: HostProfile) -> Bool {
        // cheap UI hint: any conversation workspace of this host is connected
        session.status == .connected && session.selectedHostID == host.id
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
                TextField("默认项目路径", text: $model.host.remotePath, prompt: Text("~/projects/app"))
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

struct NewConversationSheet: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("新建对话")
                .font(.title2.weight(.semibold))
            Text("选择主机与项目目录后创建对话")
                .font(.caption)
                .foregroundStyle(.secondary)

            Form {
                Picker("主机", selection: Binding(
                    get: { session.newConversationHostID },
                    set: { session.newConversationHostID = $0 }
                )) {
                    Text("请选择").tag(UUID?.none)
                    ForEach(store.hosts) { host in
                        Text(host.name + " - " + host.displayTarget).tag(Optional(host.id))
                    }
                }

                if let hostID = session.newConversationHostID {
                    Picker("项目", selection: Binding(
                        get: { session.newConversationUseExistingProject },
                        set: { session.newConversationUseExistingProject = $0 }
                    )) {
                        Text("已有项目").tag(true)
                        Text("新项目目录").tag(false)
                    }
                    .pickerStyle(.segmented)

                    if session.newConversationUseExistingProject {
                        Picker("选择项目", selection: Binding(
                            get: { session.newConversationSelectedProjectID },
                            set: { id in
                                session.newConversationSelectedProjectID = id
                                if let id, let p = store.project(id: id) {
                                    session.newConversationProjectName = p.name
                                    session.newConversationProjectPath = p.remotePath
                                }
                            }
                        )) {
                            Text("请选择").tag(UUID?.none)
                            ForEach(store.projects(hostID: hostID)) { p in
                                Text("\(p.name) — \(p.remotePath)").tag(Optional(p.id))
                            }
                        }
                    } else {
                        TextField("项目名称", text: $session.newConversationProjectName, prompt: Text("my-app"))
                        TextField("远程目录", text: $session.newConversationProjectPath, prompt: Text("~/projects/my-app"))
                    }
                }
            }
            .formStyle(.columns)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("创建对话") {
                    session.createConversation(store: store)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    private var canCreate: Bool {
        guard session.newConversationHostID != nil else { return false }
        if session.newConversationUseExistingProject {
            return session.newConversationSelectedProjectID != nil
        }
        return !session.newConversationProjectPath.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
