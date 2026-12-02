import AppKit
import SwiftUI

/// Sidebar: Host → Project → Conversation
/// Nested tree so expand can height-clip; conversation rows are the only selection.
/// 搜索按标题和消息内容过滤全部项目；查询非空时强制展开命中路径，不改用户自己的折叠状态。
struct SidebarView: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @ObservedObject var root: AppRoot
    @Environment(\.openSettings) private var openSettings

    /// Collapses the whole host section from the「主机」header row.
    @State private var hostsSectionExpanded = true
    @State private var searchText = ""
    private static let expandAnimation = Animation.easeInOut(duration: 0.22)
    fileprivate static let rowHeight: CGFloat = 32
    /// Matches the「主机」header's 12pt inset minus the 4pt label pad, so icons
    /// sit on the same column as the section title. Extra List insets stacked
    /// on this and made every row look over-padded.
    private static let edgeInset: CGFloat = 8

    var body: some View {
        let matching = searchHits
        VStack(spacing: 0) {
            brandHeader
            searchField(matching: matching)
            hostsSectionHeader
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if isSearching, matching.isEmpty {
                        Text("没有匹配的对话")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.top, 8)
                    } else if store.hosts.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("还没有主机")
                                .font(.callout)
                            Text("在右侧添加第一台")
                                .font(.caption)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                    } else {
                        ForEach(visibleHosts(matching: matching)) { host in
                            hostSubtree(host, matching: matching)
                        }
                    }
                }
                .padding(.horizontal, Self.edgeInset)
                .padding(.bottom, 8)
                .containerRelativeFrame(.horizontal, alignment: .topLeading)
                .clipReveal(isExpanded: hostsSectionExpanded || isSearching)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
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
        guard let url = AppResources.bundle.url(forResource: "AppIcon", withExtension: "png") else { return nil }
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
            Button {
                openSettings()
            } label: {
                Image(systemName: "gearshape")
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
                    .sidebarHoverHighlight()
            }
            .buttonStyle(.plain)
            .help("通知设置")
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }

    /// Section header above the host list: the title toggles the whole section,
    /// the trailing `+` is the only entry point for adding a host.
    private var hostsSectionHeader: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(Self.expandAnimation) {
                    hostsSectionExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Text("主机")
                        .font(.system(size: 14, weight: .medium))
                        .padding(.horizontal, 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10))
                        .rotationEffect(.degrees((hostsSectionExpanded || isSearching) ? 90 : 0))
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
        .padding(.trailing, 4)
    }

    @ViewBuilder
    private func hostSubtree(_ host: HostProfile, matching: [UUID: ConversationSearch.Hit]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            hostLabel(host)
            VStack(alignment: .leading, spacing: 0) {
                let projects = visibleProjects(hostID: host.id, matching: matching)
                if projects.isEmpty {
                    newConversationButton(leading: 28) {
                        session.openNewConversationSheet(hostID: host.id)
                    }
                } else {
                    ForEach(projects) { project in
                        projectSubtree(project, matching: matching)
                    }
                }
            }
            .clipReveal(isExpanded: hostIsOpen(host.id))
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func projectSubtree(_ project: ProjectItem, matching: [UUID: ConversationSearch.Hit]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            projectLabel(project)
                .padding(.leading, 24)
            VStack(alignment: .leading, spacing: 0) {
                let convs = visibleConversations(projectID: project.id, matching: matching)
                if convs.isEmpty {
                    newConversationButton(leading: 28) {
                        session.openNewConversationSheet(hostID: project.hostID, projectID: project.id)
                    }
                } else {
                    ForEach(convs) { conv in
                        conversationItem(conv, snippet: isSearching ? matching[conv.id]?.snippet : nil)
                    }
                }
            }
            .clipReveal(isExpanded: projectIsOpen(project.id))
        }
    }

    private func newConversationButton(leading: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("新建对话")
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .sidebarHoverHighlight()
        }
        .buttonStyle(.borderless)
        .padding(.leading, leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func conversationItem(_ conv: ConversationItem, snippet: String?) -> some View {
        SidebarConversationRow(
            conversationID: conv.id,
            hostID: conv.hostID,
            projectID: conv.projectID,
            title: conv.title,
            agentKind: conv.agentKind,
            isFork: conv.forkParentID != nil,
            selected: session.selectedConversationID == conv.id,
            snippet: snippet,
            attention: session.sidebarAttention(for: conv.id),
            busy: session.busyConversationIDs.contains(conv.id),
            expandsOnSelect: isSearching,
            store: store,
            session: session
        )
        .equatable()
    }

    @ViewBuilder
    private func hostLabel(_ host: HostProfile) -> some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                // No chevron: the row itself toggles expansion on click.
                HostOSIcon(os: host.remoteOS)
                    .foregroundStyle(.secondary)
                Text(host.name)
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 4)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                toggleHost(host.id)
            }
            SidebarStatusOrMenu(
                statusColor: hostStatusColor(host),
                help: session.connectionStatus(hostID: host.id).label,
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
                    if case .failed = session.connectionStatus(hostID: host.id) {
                        Button("重新连接") {
                            Task { await session.reconnect(hostID: host.id) }
                        }
                    }
                    Button("新建对话") {
                        session.openNewConversationSheet(hostID: host.id)
                    }
                    Button("添加项目") {
                        root.editingProject = ProjectItem(hostID: host.id, name: "", remotePath: host.remotePath)
                        root.isAddingProject = true
                        root.showProjectEditor = true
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
        .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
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
                Text(project.name)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 4)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                toggleProject(project.id)
            }
            Spacer(minLength: 0)

            if isHovered {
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
                    Button("编辑项目") {
                        root.editingProject = project
                        root.isAddingProject = false
                        root.showProjectEditor = true
                    }
                    Button("删除项目", role: .destructive) {
                        session.removeProject(id: project.id, store: store)
                    }
                }
            }
        }
        // The hover actions are 28pt tall; pinning the row to the same height stops
        // them from growing it and shifting every row below.
        .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
        .onHover { hovering in
            if hovering {
                session.hoveredProjectID = project.id
            } else if session.hoveredProjectID == project.id {
                session.hoveredProjectID = nil
            }
        }
    }


    private func toggleHost(_ id: UUID) {
        withAnimation(Self.expandAnimation) {
            if store.expandedHostIDs.contains(id) {
                store.expandedHostIDs.remove(id)
            } else {
                store.expandedHostIDs.insert(id)
            }
        }
    }

    private func toggleProject(_ id: UUID) {
        withAnimation(Self.expandAnimation) {
            if store.expandedProjectIDs.contains(id) {
                store.expandedProjectIDs.remove(id)
            } else {
                store.expandedProjectIDs.insert(id)
            }
        }
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedQuery.isEmpty }

    private var searchHits: [UUID: ConversationSearch.Hit] {
        guard isSearching else { return [:] }
        let hits = ConversationSearch.hits(
            conversations: store.conversations,
            hosts: store.hosts,
            projects: store.projects,
            query: trimmedQuery,
            live: ConversationSearch.liveCorpus(from: session)
        )
        return Dictionary(uniqueKeysWithValues: hits.map { ($0.id, $0) })
    }

    private func searchField(matching: [UUID: ConversationSearch.Hit]) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            TextField("搜索对话", text: $searchText)
                .textFieldStyle(.plain)
                .onSubmit { selectFirstMatch(matching: matching) }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .help("按标题或消息内容搜索全部分对话")
    }

    private func visibleHosts(matching: [UUID: ConversationSearch.Hit]) -> [HostProfile] {
        guard isSearching else { return store.hosts }
        let projectIDs = Set(store.conversations.compactMap { matching[$0.id] != nil ? $0.projectID : nil })
        let hostIDs = Set(store.projects.filter { projectIDs.contains($0.id) }.map(\.hostID))
        return store.hosts.filter { hostIDs.contains($0.id) }
    }

    private func visibleProjects(hostID: UUID, matching: [UUID: ConversationSearch.Hit]) -> [ProjectItem] {
        let projects = store.projects(hostID: hostID)
        guard isSearching else { return projects }
        return projects.filter { project in
            store.conversations(projectID: project.id).contains { matching[$0.id] != nil }
        }
    }

    private func visibleConversations(projectID: UUID, matching: [UUID: ConversationSearch.Hit]) -> [ConversationItem] {
        let conversations = store.conversations(projectID: projectID)
        guard isSearching else { return conversations }
        return conversations.filter { matching[$0.id] != nil }
    }

    private func hostIsOpen(_ id: UUID) -> Bool {
        isSearching || store.expandedHostIDs.contains(id)
    }

    private func projectIsOpen(_ id: UUID) -> Bool {
        isSearching || store.expandedProjectIDs.contains(id)
    }

    private func selectFirstMatch(matching: [UUID: ConversationSearch.Hit]) {
        for host in store.hosts {
            for project in store.projects(hostID: host.id) {
                guard let conv = store.conversations(projectID: project.id).first(where: { matching[$0.id] != nil }) else { continue }
                store.expandedHostIDs.insert(host.id)
                store.expandedProjectIDs.insert(project.id)
                session.selectConversation(id: conv.id, store: store)
                return
            }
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

/// 对话行只在标题、选中、忙、角标这些侧边栏看得见的字段变化时重绘。
/// 流式输出会不断改 `messages`，父视图因此每个 token 都重跑；若按钮跟着重建，
/// 键盘焦点会从输入框被拽走。动作里按 id 现查对话，不把整段正文放进视图相等判断。
private struct SidebarConversationRow: View, Equatable {
    let conversationID: UUID
    let hostID: UUID
    let projectID: UUID
    let title: String
    let agentKind: AgentKind
    let isFork: Bool
    let selected: Bool
    let snippet: String?
    let attention: ConversationAttention?
    let busy: Bool
    let expandsOnSelect: Bool
    /// 不参与相等判断。同一个对象，点击时再读最新正文。
    var store: HostStore
    var session: SessionController

    nonisolated static func == (lhs: SidebarConversationRow, rhs: SidebarConversationRow) -> Bool {
        lhs.conversationID == rhs.conversationID
            && lhs.hostID == rhs.hostID
            && lhs.projectID == rhs.projectID
            && lhs.title == rhs.title
            && lhs.agentKind.rawValue == rhs.agentKind.rawValue
            && lhs.isFork == rhs.isFork
            && lhs.selected == rhs.selected
            && lhs.snippet == rhs.snippet
            && lhs.attention == rhs.attention
            && lhs.busy == rhs.busy
            && lhs.expandsOnSelect == rhs.expandsOnSelect
    }

    var body: some View {
        Button {
            if expandsOnSelect {
                store.expandedHostIDs.insert(hostID)
                store.expandedProjectIDs.insert(projectID)
            }
            session.selectConversation(id: conversationID, store: store)
        } label: {
            label
                .padding(.leading, 48)
                .frame(maxWidth: .infinity, minHeight: SidebarView.rowHeight, alignment: .leading)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .selectedContentBackgroundColor))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 列表重排时这颗按钮不能变成第一响应者，否则正在输入的字会打到侧边栏上。
        .focusable(false)
        .contextMenu {
            Button("分叉对话") {
                session.forkConversation(id: conversationID, store: store)
            }
            .disabled(busy)
            Button("导出 Markdown…") { export(.markdown) }
            Button("导出 JSON…") { export(.json) }
            Divider()
            Button("重命名") {
                session.renamingConversationID = conversationID
                session.renameConversationTitle = store.conversation(id: conversationID)?.title ?? title
                session.showRenameConversation = true
            }
            Button("删除对话", role: .destructive) {
                session.removeConversation(id: conversationID, store: store)
            }
        }
    }

    private var label: some View {
        HStack(alignment: .center, spacing: 6) {
            AgentKindIcon(kind: agentKind)
                // Selected sidebar rows are accent-filled; blue-on-blue vanishes.
                // White is the system "on accent" contrast in both light and dark.
                .foregroundStyle(selected ? Color.white : .secondary)
            if isFork {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption)
                    .foregroundStyle(selected ? Color.white.opacity(0.9) : Color.secondary)
                    .help("从父对话分叉，与父对话共享工作目录")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .padding(.horizontal, 4)
                    .lineLimit(1)
                if let snippet, !snippet.isEmpty {
                    Text(snippet)
                        .font(.caption2)
                        .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                        .padding(.horizontal, 4)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let attention {
                ConversationAttentionMark(attention: attention)
            }
            if busy {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 28)
            }
        }
    }

    private func export(_ format: ConversationExport.Format) {
        guard let conversation = store.conversation(id: conversationID) else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = ConversationExport.suggestedFilename(for: conversation, format: format)
        panel.title = format == .markdown ? "导出 Markdown" : "导出 JSON"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ConversationExport.write(conversation, format: format, to: url)
        } catch {
            store.saveError = "导出失败：\(error.localizedDescription)"
        }
    }
}

/// 没在看的对话：完成是圆点，提问和出错用不同形状，不单靠颜色。
private struct ConversationAttentionMark: View {
    let attention: ConversationAttention

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: attention == .done ? 8 : 13, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 16, height: 16)
            .help(attention.label)
            .accessibilityLabel(attention.label)
    }

    private var symbol: String {
        switch attention {
        case .done: return "circle.fill"
        case .ask: return "questionmark.circle.fill"
        case .error: return "exclamationmark.circle.fill"
        }
    }

    private var color: Color {
        switch attention {
        case .done: return .accentColor
        case .ask: return .orange
        case .error: return .red
        }
    }
}

/// Host trailing slot: status dot by default, menu on hover.
private struct SidebarStatusOrMenu<MenuContent: View>: View {
    let statusColor: Color
    let help: String
    let isHovered: Bool
    let onHoverChange: (Bool) -> Void
    @ViewBuilder var menu: MenuContent

    var body: some View {
        ZStack {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .opacity(isHovered ? 0 : 1)
                .help(help)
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
                TextField("环境变量（可选）", text: $model.host.environmentText,
                          prompt: Text("HTTPS_PROXY=http://127.0.0.1:7897，多条用分号分隔"))
                    .help("注入到该主机上所有远端命令前。ssh 会话不会继承本机环境，需要代理时必须在这里写一遍。")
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
