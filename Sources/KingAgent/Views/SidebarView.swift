import SwiftUI

/// Sidebar: Host → Project → Conversation
/// Rows are flattened; only conversation rows are selectable. Host/project rows expand/collapse.
struct SidebarView: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @ObservedObject var root: AppRoot

    @State private var renamingProjectID: UUID?
    @State private var renameProjectText = ""
    /// Collapses the whole host section from the「主机」header row.
    @State private var hostsSectionExpanded = true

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
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                brandHeader
                hostsSectionHeader
            }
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

    /// Bundled app icon, loaded once. `resizable()` scales it; the source is 1024px.
    private static let appIcon: NSImage? = {
        guard let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    private var brandHeader: some View {
        HStack(spacing: 10) {
            if let icon = Self.appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 38, height: 38)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(AppInfo.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(AppInfo.versionString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    /// Section header above the host list: the title toggles the whole section,
    /// the trailing `+` is the only entry point for adding a host.
    private var hostsSectionHeader: some View {
        HStack(spacing: 6) {
            Button {
                hostsSectionExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text("主机")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 4)
                    Image(systemName: hostsSectionExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            Button {
                root.editingHost = HostProfile(name: "新主机", host: "", user: NSUserName())
                root.isAddingHost = true
                root.showHostEditor = true
            } label: {
                Image(systemName: "plus")
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
                    .sidebarHoverHighlight()
            }
            .buttonStyle(.plain)
            .help("新建主机")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private var visibleRows: [SidebarRow] {
        guard hostsSectionExpanded else { return [] }
        var rows: [SidebarRow] = []
        for host in store.hosts {
            let hostExpanded = store.expandedHostIDs.contains(host.id)
            rows.append(SidebarRow(payload: .host(host), depth: 0))
            guard hostExpanded else { continue }

            let projects = store.projects(hostID: host.id)
            if projects.isEmpty {
                rows.append(SidebarRow(payload: .emptyHostAction(host), depth: 1))
                continue
            }

            for project in projects {
                let projectExpanded = store.expandedProjectIDs.contains(project.id)
                rows.append(SidebarRow(payload: .project(project), depth: 1))
                guard projectExpanded else { continue }

                let convs = store.conversations(projectID: project.id)
                if convs.isEmpty {
                    rows.append(SidebarRow(payload: .emptyProjectAction(project), depth: 2))
                } else {
                    for conv in convs {
                        rows.append(SidebarRow(payload: .conversation(conv), depth: 2))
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
            hostLabel(host)
                // Host rows only expand/collapse; never change conversation selection.
                .selectionDisabled()
        case .project(let project):
            projectLabel(project)
                // Project rows only expand/collapse; never change conversation selection.
                .selectionDisabled()
                .padding(.leading, 24)
        case .conversation(let conv):
            conversationRow(conv)
                .tag(conv.id)
                .padding(.leading, 48)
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
    private func hostLabel(_ host: HostProfile) -> some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                // No chevron: the row itself toggles expansion on click.
                Image(systemName: "server.rack")
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                Text(host.name)
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 4)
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
                        // Set here rather than via openNewConversationSheet, so clear the
                        // project lock it may have left behind from a project-row open.
                        session.newConversationProjectFixed = false
                        session.showNewConversation = true
                    }
                    Button("编辑主机") {
                        root.editingHost = host
                        root.isAddingHost = false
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
    private func projectLabel(_ project: ProjectItem) -> some View {
        let isHovered = session.hoveredProjectID == project.id
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                // No chevron: the row itself toggles expansion on click.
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
                        .padding(.horizontal, 4)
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
        // The hover actions are 28pt tall; pinning the row to the same height stops
        // them from growing it and shifting every row below.
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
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
                .padding(.horizontal, 4)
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
    /// Adding a host starts on the `~/.ssh/config` list; editing goes straight
    /// to the form, since there is an existing host to change.
    private enum Mode {
        case pickFromConfig
        case manual
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: HostEditModel
    private let isAddingHost: Bool
    private let existingAliases: Set<String>
    private var onSave: (HostProfile) -> Void

    @State private var mode: Mode
    @State private var configHosts: [SSHConfigHost] = []
    @State private var selectedAlias: SSHConfigHost.ID?

    init(
        host: HostProfile,
        isAddingHost: Bool = false,
        existingAliases: Set<String> = [],
        onSave: @escaping (HostProfile) -> Void
    ) {
        self.model = HostEditModel(host: host)
        self.isAddingHost = isAddingHost
        self.existingAliases = existingAliases
        self._mode = State(initialValue: isAddingHost ? .pickFromConfig : .manual)
        self.onSave = onSave
    }

    var body: some View {
        Group {
            switch mode {
            case .pickFromConfig: picker
            case .manual: form
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    // MARK: - ssh config picker

    private var picker: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("添加 SSH 连接")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("关闭")
            }

            if configHosts.isEmpty {
                Text("未在 ~/.ssh/config 中找到主机")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 28)
            } else {
                hostList
            }

            HStack(spacing: 10) {
                Button {
                    reloadConfigHosts()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("重新读取 ~/.ssh/config")
                // The symbol's own accessibility name is「正在同步」, which
                // describes nothing here.
                .accessibilityLabel("重新读取 SSH 配置")

                Button("手动添加") {
                    mode = .manual
                }
                .buttonStyle(.borderless)

                Spacer()

                Button("添加") {
                    importSelectedHost()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedAlias == nil)
            }
        }
        .onAppear { reloadConfigHosts() }
    }

    private var hostList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(configHosts.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 {
                        Divider().padding(.leading, 44)
                    }
                    configHostRow(entry)
                }
            }
            .padding(.vertical, 4)
        }
        .frame(height: min(CGFloat(configHosts.count) * 52 + 8, 320))
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    @ViewBuilder
    private func configHostRow(_ entry: SSHConfigHost) -> some View {
        let isSelected = selectedAlias == entry.id
        // Already imported once; picking it again would just add a second,
        // identical host.
        let isAdded = existingAliases.contains(entry.alias)
        Button {
            selectedAlias = entry.id
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "display")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.alias)
                        .font(.callout.weight(.medium))
                    Text(entry.hostName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if isAdded {
                    Text("已添加")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: isSelected ? "circle.inset.filled" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(isSelected ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .contentShape(Rectangle())
            .opacity(isAdded ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isAdded)
    }

    private func reloadConfigHosts() {
        let hosts = SSHConfigReader.loadEntries()
        configHosts = hosts
        if let alias = selectedAlias, !hosts.contains(where: { $0.id == alias }) {
            selectedAlias = nil
        }
    }

    private func importSelectedHost() {
        guard let alias = selectedAlias,
              let entry = configHosts.first(where: { $0.id == alias }) else {
            return
        }
        var host = HostProfile(
            name: entry.alias,
            host: entry.hostName,
            user: entry.user,
            port: entry.port,
            identityFile: entry.identityFile
        )
        // Connecting by alias is what makes ProxyCommand and the rest of the
        // config entry take effect; the fields above are for display only.
        host.sshConfigAlias = entry.alias
        onSave(host)
        dismiss()
    }

    // MARK: - Manual form

    /// Non-empty only while the host connects through a `~/.ssh/config` alias,
    /// which is why the address fields below it are read-only.
    private var configAlias: String? {
        model.host.usesSSHConfigAlias ? model.host.sshConfigAlias : nil
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isAddingHost ? "添加主机" : "编辑主机")
                .font(.title2.weight(.semibold))

            Form {
                if let alias = configAlias {
                    LabeledContent("连接方式") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("~/.ssh/config 别名「\(alias)」")
                            Text("主机 / 用户 / 端口 / Identity 由该别名决定，仅用于显示。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("改用手填参数") {
                                model.host.sshConfigAlias = nil
                            }
                            .buttonStyle(.link)
                            .font(.callout)
                        }
                    }
                }
                TextField("名称", text: $model.host.name)
                TextField("主机 / IP", text: $model.host.host)
                    .disabled(configAlias != nil)
                TextField("用户", text: $model.host.user)
                    .disabled(configAlias != nil)
                TextField("端口", value: $model.host.port, format: .number)
                    .disabled(configAlias != nil)
                TextField("Identity 文件（可选）", text: $model.host.identityFile, prompt: Text("~/.ssh/id_ed25519"))
                    .disabled(configAlias != nil)
                TextField("默认项目路径", text: $model.host.remotePath, prompt: Text("~/projects/app"))
                TextField("备注", text: $model.host.notes)
            }
            .formStyle(.columns)

            HStack {
                Spacer()
                Button("取消") {
                    if isAddingHost {
                        mode = .pickFromConfig
                    } else {
                        dismiss()
                    }
                }
                Button("保存") {
                    onSave(model.host)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.host.name.isEmpty || model.host.host.isEmpty || model.host.user.isEmpty)
            }
        }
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
        if session.newConversationProjectFixed {
            agentChoices
        } else {
            scopeForm
        }
    }

    // MARK: - Project already decided

    /// Opened from a project row: host and project are fixed, so the only question left
    /// is which agent to run. Picking a card creates the conversation straight away.
    private var agentChoices: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("新建对话")
                    .font(.title2.weight(.semibold))
                Text(fixedScopeLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                ForEach(AgentKind.allCases) { kind in
                    AgentChoiceCard(kind: kind) {
                        session.newConversationAgentKind = kind
                        session.createConversation(store: store)
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    /// The fixed target, as "主机 · 项目"; either side may be missing.
    private var fixedScopeLabel: String {
        let hostName = session.newConversationHostID.flatMap { store.host(id: $0)?.name }
        let projectName = session.newConversationSelectedProjectID.flatMap { store.project(id: $0)?.name }
        return [hostName, projectName].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: - Host / project still to choose

    private var scopeForm: some View {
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

/// One agent as a clickable tile, for the sheet that has nothing else left to ask.
private struct AgentChoiceCard: View {
    let kind: AgentKind
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                AgentKindIcon(kind: kind, size: 26)
                Text(kind.displayName)
                    .font(.caption)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.10 : 0.05))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isHovered ? Color.accentColor : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            }
            .foregroundStyle(isHovered ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}
