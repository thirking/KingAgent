import SwiftUI

/// Sidebar: Host → Project → Conversation
/// Rows are flattened; only conversation rows are selectable. Host/project rows expand/collapse.
struct SidebarView: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @ObservedObject var root: AppRoot

    @State private var renamingProjectID: UUID?
    @State private var renameProjectText = ""

    var body: some View {
        List(selection: Binding(
            get: { session.selectedConversationID },
            set: { newValue in
                guard let newValue else {
                    session.selectedConversationID = nil
                    return
                }
                if store.conversation(id: newValue) != nil {
                    session.selectConversation(id: newValue, store: store)
                }
            }
        )) {
            ForEach(visibleRows) { row in
                rowView(row)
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
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .sidebarHoverHighlight()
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

    private var visibleRows: [SidebarRow] {
        var rows: [SidebarRow] = []
        for host in store.hosts {
            let hostExpanded = store.expandedHostIDs.contains(host.id)
            rows.append(SidebarRow(payload: .host(host), isExpanded: hostExpanded, depth: 0))
            guard hostExpanded else { continue }

            let projects = store.projects(hostID: host.id)
            if projects.isEmpty {
                rows.append(SidebarRow(payload: .emptyHostAction(host), isExpanded: false, depth: 1))
                continue
            }

            for project in projects {
                let projectExpanded = store.expandedProjectIDs.contains(project.id)
                rows.append(SidebarRow(payload: .project(project), isExpanded: projectExpanded, depth: 1))
                guard projectExpanded else { continue }

                let convs = store.conversations(projectID: project.id)
                if convs.isEmpty {
                    rows.append(SidebarRow(payload: .emptyProjectAction(project), isExpanded: false, depth: 2))
                } else {
                    for conv in convs {
                        rows.append(SidebarRow(payload: .conversation(conv), isExpanded: false, depth: 2))
                    }
                }
            }
        }
        return rows
    }

    @ViewBuilder
    private func rowView(_ row: SidebarRow) -> some View {
        switch row.payload {
        case .host(let host):
            hostLabel(host, isExpanded: row.isExpanded)
                // Host rows only expand/collapse; never change conversation selection.
                .selectionDisabled()
        case .project(let project):
            projectLabel(project, isExpanded: row.isExpanded)
                // Project rows only expand/collapse; never change conversation selection.
                .selectionDisabled()
                .padding(.leading, 12)
        case .conversation(let conv):
            conversationRow(conv)
                .tag(conv.id)
                .padding(.leading, 34)
                .contextMenu {
                    Button("重命名") {
                        session.renamingConversationID = conv.id
                        session.renameConversationTitle = conv.title
                        session.showRenameConversation = true
                    }
                    Button("删除对话", role: .destructive) {
                        session.removeConversation(id: conv.id, store: store)
                    }
                }
        case .emptyHostAction(let host):
            Button {
                session.openNewConversationSheet(hostID: host.id)
            } label: {
                Text("新建对话")
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .sidebarHoverHighlight()
            }
            .buttonStyle(.borderless)
            .padding(.leading, 28)
            .selectionDisabled()
        case .emptyProjectAction(let project):
            Button {
                session.openNewConversationSheet(hostID: project.hostID, projectID: project.id)
            } label: {
                Text("新建对话")
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .sidebarHoverHighlight()
            }
            .buttonStyle(.borderless)
            .padding(.leading, 28)
            .selectionDisabled()
        }
    }

    @ViewBuilder
    private func hostLabel(_ host: HostProfile, isExpanded: Bool) -> some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                // Chevron is visual-only; the whole title area toggles expansion.
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 32)
                Image(systemName: "server.rack")
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                Text(host.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                toggleHost(host.id)
            }
            SidebarStatusOrMenu(
                statusColor: hostStatusColor(host),
                isHovered: session.hoveredHostID == host.id,
                onHoverChange: { hovering in
                    if hovering {
                        session.hoveredHostID = host.id
                    } else if session.hoveredHostID == host.id {
                        session.hoveredHostID = nil
                    }
                }
            ) {
                SidebarRowMenu {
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
                }
            }
        }
    }

    @ViewBuilder
    private func projectLabel(_ project: ProjectItem, isExpanded: Bool) -> some View {
        let isHovered = session.hoveredProjectID == project.id
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                // Chevron is visual-only; the whole title area toggles expansion.
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 32)
                Image(systemName: "folder")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 16, height: 16)
                if renamingProjectID == project.id {
                    TextField("项目名称", text: $renameProjectText)
                        .textFieldStyle(.plain)
                        .font(.callout.weight(.medium))
                        .onSubmit { commitProjectRename(project.id) }
                        .onExitCommand { renamingProjectID = nil }
                } else {
                    Text(project.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                if renamingProjectID != project.id {
                    toggleProject(project.id)
                }
            }
            Spacer(minLength: 0)

            if isHovered || renamingProjectID == project.id {
                Button {
                    session.openNewConversationSheet(hostID: project.hostID, projectID: project.id)
                } label: {
                    Image(systemName: "plus")
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                        .sidebarHoverHighlight()
                }
                .buttonStyle(.plain)
                .help("在此项目新建对话")

                SidebarRowMenu {
                    Button("重命名") {
                        renamingProjectID = project.id
                        renameProjectText = project.name
                    }
                    Button("删除项目", role: .destructive) {
                        session.removeProject(id: project.id, store: store)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onHover { hovering in
            if hovering {
                session.hoveredProjectID = project.id
            } else if session.hoveredProjectID == project.id {
                session.hoveredProjectID = nil
            }
        }
    }

    private func commitProjectRename(_ id: UUID) {
        let name = renameProjectText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            store.renameProject(id: id, name: name)
        }
        renamingProjectID = nil
    }

    @ViewBuilder
    private func conversationRow(_ conv: ConversationItem) -> some View {
        HStack(alignment: .center, spacing: 6) {
            AgentKindIcon(kind: conv.agentKind)
                .foregroundStyle(session.selectedConversationID == conv.id ? Color.accentColor : .secondary)
            Text(conv.title)
                .font(.callout)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if session.busyConversationIDs.contains(conv.id) {
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func toggleHost(_ id: UUID) {
        if store.expandedHostIDs.contains(id) {
            store.expandedHostIDs.remove(id)
        } else {
            store.expandedHostIDs.insert(id)
        }
    }

    private func toggleProject(_ id: UUID) {
        if store.expandedProjectIDs.contains(id) {
            store.expandedProjectIDs.remove(id)
        } else {
            store.expandedProjectIDs.insert(id)
        }
    }

    private func hostStatusColor(_ host: HostProfile) -> Color {
        switch session.connectionStatus(hostID: host.id) {
        case .connected: return .green
        case .connecting: return .yellow
        case .failed: return .red
        case .idle: return Color.secondary.opacity(0.4)
        }
    }
}

/// One flattened visible sidebar row.
private struct SidebarRow: Identifiable {
    enum Payload {
        case host(HostProfile)
        case project(ProjectItem)
        case conversation(ConversationItem)
        case emptyHostAction(HostProfile)
        case emptyProjectAction(ProjectItem)
    }

    let payload: Payload
    let isExpanded: Bool
    let depth: Int

    var id: String {
        switch payload {
        case .host(let h): return "h-\(h.id.uuidString)"
        case .project(let p): return "p-\(p.id.uuidString)"
        case .conversation(let c): return "c-\(c.id.uuidString)"
        case .emptyHostAction(let h): return "eh-\(h.id.uuidString)"
        case .emptyProjectAction(let p): return "ep-\(p.id.uuidString)"
        }
    }
}

/// Host trailing slot: status dot by default, menu on hover.
private struct SidebarStatusOrMenu<MenuContent: View>: View {
    let statusColor: Color
    let isHovered: Bool
    let onHoverChange: (Bool) -> Void
    @ViewBuilder var menu: MenuContent

    var body: some View {
        ZStack {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .opacity(isHovered ? 0 : 1)
            menu
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
        }
        .frame(width: 28, height: 28)
        .contentShape(Rectangle())
        .onHover(perform: onHoverChange)
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

/// Row trailing menu: ellipsis only, no system chevron overlapping it.
private struct SidebarRowMenu<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: "ellipsis")
                // AppKit adaptive color — borderless menus ignore SwiftUI secondary in dark mode.
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .sidebarHoverHighlight()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// Tinted fill for sidebar action controls, matching `HeaderIconButton`.
/// `.plain` / `.borderless` labels never report hover on their own, so an
/// explicit `onHover` drives the fill.
private struct SidebarHoverHighlight: ViewModifier {
    var cornerRadius: CGFloat = 6
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.12 : 0))
            }
            .onHover { isHovered = $0 }
            .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

private extension View {
    func sidebarHoverHighlight(cornerRadius: CGFloat = 6) -> some View {
        modifier(SidebarHoverHighlight(cornerRadius: cornerRadius))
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

struct RenameConversationSheet: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @Environment(\.dismiss) private var dismiss
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("重命名对话")
                .font(.title2.weight(.semibold))

            TextField("对话名称", text: $session.renameConversationTitle)
                .textFieldStyle(.roundedBorder)
                .focused($titleFocused)
                .onSubmit { commit() }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedTitle.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 400)
        .onAppear { titleFocused = true }
    }

    private var trimmedTitle: String {
        session.renameConversationTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit() {
        let title = trimmedTitle
        guard !title.isEmpty, let id = session.renamingConversationID else {
            dismiss()
            return
        }
        store.renameConversation(id: id, title: title)
        dismiss()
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
            Text("选择主机、项目与 Agent 后创建对话")
                .font(.caption)
                .foregroundStyle(.secondary)

            Form {
                Picker("Agent", selection: $session.newConversationAgentKind) {
                    ForEach(AgentKind.allCases) { kind in
                        Label {
                            Text(kind.displayName)
                        } icon: {
                            AgentKindIcon(kind: kind, size: 14)
                        }
                        .tag(kind)
                    }
                }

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
