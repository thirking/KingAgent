import SwiftUI

/// 面板的行高统一在这里定。内容区 24pt，加上下各 5pt 内边距，可点行的整块点击区是 34pt。
private enum PanelMetrics {
    static let rowHeight: CGFloat = 24
    static let rowVerticalPadding: CGFloat = 5
}

/// 聊天区右上角的悬浮环境信息面板：远端项目目录的 git 状态，加上 Agent 的任务清单。
///
/// 「环境」指的是**远端项目目录**——这个应用驱动的是远端 Agent，改的也是远端工作区，
/// 所以变更统计、分支、提交推送全部落在远端项目根目录上，与 Agent 的 cwd 一致。
/// 任务清单只在 Agent 报过 `TodoWrite` 时出现（grok / codex 不报，于是整块消失）。
struct EnvironmentPanelView: View {
    @ObservedObject var session: SessionController

    /// popover 里不再套一层卡片：popover 自带背景和箭头，再叠圆角描边加阴影就是「卡片里的卡片」。
    var isEmbedded = false
    /// popover 形态下头部那个「收起」按钮换成「关闭」，由外层负责收起 popover。
    var onClose: (() -> Void)? = nil

    @State private var isCollapsed = false
    @State private var showRemoteDetail = false
    /// 分支菜单的弹出态。
    @State private var showBranchMenu = false
    @State private var showCommit = false
    @State private var showTodos = true
    @State private var commitMessage = ""
    @State private var includeUnstaged = true

    /// 窄档下由顶栏 popover 承载时，外层给的宽度就按这个来。
    static var panelWidth: CGFloat { DetailLayout.sidePanelWidth }

    private var status: RemoteGitStatus? {
        if case .ready(let value) = session.gitState { return value }
        return nil
    }

    private var unavailableReason: String? {
        if case .unavailable(let reason) = session.gitState { return reason }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if !isCollapsed {
                gitSection

                if !session.todos.isEmpty {
                    Divider().padding(.horizontal, 12)
                    todoSection
                }
            }
        }
        .frame(width: isEmbedded ? nil : Self.panelWidth)
        // 用显式表面色，不用 Material：Material 是 `NSVisualEffectView` 的 vibrancy 混合，
        // 它会把背后的底色往中间灰调校——白底上叠出来是一张灰卡，而且卡片底下压着聊天正文
        // 时字也会透出来。`windowBackgroundColor` 与仓库其余面板（SubagentView）一致，
        // 浅色 #FFFFFF / 深色 #1E1E1E，浮起来这件事交给描边和阴影。
        .background {
            if !isEmbedded {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(nsColor: .windowBackgroundColor))
            }
        }
        .overlay {
            if !isEmbedded {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            }
        }
        .shadow(color: .black.opacity(isEmbedded ? 0 : 0.18), radius: 12, y: 4)
        // 切对话时把输入态清干净：否则上一条对话里打的提交信息会留在框里，
        // 而下面的「提交」按钮现在指向另一个项目的工作区。
        .onChange(of: session.selectedConversationID) { _, _ in
            commitMessage = ""
            showCommit = false
            showRemoteDetail = false
            showBranchMenu = false

            // 切回对话时数据来自旧快照，得重读一次。两种形态都要：常驻面板靠这里，
            // popover 开着时在侧栏切对话也走这里（`.task` 那时不会再跑）。
            // 和 `selectConversation` 里那次并发，由节流挡掉重复。
            Task { await session.refreshGitThrottled() }
        }
        // popover 每次打开都是一个新视图，`.task` 落在「面板刚出现」这件事上——
        // 打开的瞬间就该是最新的，而不是等你切一次对话。常驻形态一直挂在树上，
        // 这个 `.task` 只在首次出现时跑，之后由上面的 onChange 负责。
        .task {
            await session.refreshGitThrottled()
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 4) {
            Text("环境信息")
                .font(.system(size: 13, weight: .semibold))

            Spacer(minLength: 6)

            PanelGlyphButton(systemImage: "arrow.clockwise", help: "重新读取远端状态") {
                Task { await session.refreshGit() }
            }
            if let onClose {
                PanelGlyphButton(systemImage: "xmark", help: "关闭", action: onClose)
            } else {
                PanelGlyphButton(
                    systemImage: isCollapsed ? "chevron.down" : "chevron.up",
                    help: isCollapsed ? "展开" : "收起"
                ) {
                    withAnimation(.easeInOut(duration: 0.15)) { isCollapsed.toggle() }
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.top, 9)
        .padding(.bottom, isCollapsed ? 9 : 4)
    }

    // MARK: - git

    @ViewBuilder
    private var gitSection: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let status {
                gitRows(status)
            } else if let unavailableReason {
                gitSectionNote(unavailableReason)
            } else if session.ssh == nil {
                // 没连主机时不会有结果回来，转圈会一直转下去。
                gitSectionNote("未连接主机")
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("读取远端状态…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
    }

    private func gitSectionNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
    }

    @ViewBuilder
    private func gitRows(_ status: RemoteGitStatus) -> some View {
        EnvRow(icon: "plus.forwardslash.minus", title: "变更") {
            HStack(spacing: 8) {
                Text("+" + status.additions.formatted())
                    .foregroundStyle(status.additions > 0 ? Color.green : Color.secondary)
                Text("-" + status.deletions.formatted())
                    .foregroundStyle(status.deletions > 0 ? Color.red : Color.secondary)
            }
            .font(.system(size: 12).monospacedDigit())
        }

        EnvRow(
            icon: "globe",
            title: "远程",
            isExpanded: showRemoteDetail,
            action: { withAnimation(.easeInOut(duration: 0.12)) { showRemoteDetail.toggle() } }
        ) {
            EnvValue(status.remoteName.isEmpty ? "未配置" : status.remoteName)
        }
        if showRemoteDetail {
            EnvDetail(status.remoteURL.isEmpty ? "没有远端地址" : status.remoteURL)
        }

        EnvRow(
            icon: "arrow.triangle.branch",
            title: "分支",
            isExpanded: showBranchMenu,
            action: { showBranchMenu.toggle() }
        ) {
            EnvValue(status.branch.isEmpty ? "未知" : status.branch)
        }
        .popover(isPresented: $showBranchMenu, arrowEdge: .leading) {
            BranchMenuView(session: session) { showBranchMenu = false }
        }
        EnvRow(
            icon: "arrow.triangle.pull",
            title: "提交或推送",
            isExpanded: showCommit,
            action: { withAnimation(.easeInOut(duration: 0.12)) { showCommit.toggle() } }
        ) {
            EmptyView()
        }
        if showCommit {
            commitForm(status)
        }
    }

    private func commitForm(_ status: RemoteGitStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("提交信息（留空将自动生成）…", text: $commitMessage, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .lineLimit(3...5)
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                }

            Toggle(isOn: $includeUnstaged) {
                HStack(spacing: 8) {
                    Text("包含未暂存的更改")
                        .font(.system(size: 12))
                    Spacer(minLength: 8)
                    HStack(spacing: 5) {
                        Text("+" + status.unstagedAdditions.formatted())
                            .foregroundStyle(status.unstagedAdditions > 0 ? Color.green : Color.secondary)
                        Text("-" + status.unstagedDeletions.formatted())
                            .foregroundStyle(status.unstagedDeletions > 0 ? Color.red : Color.secondary)
                    }
                    .font(.system(size: 12).monospacedDigit())
                }
            }
            .toggleStyle(.checkbox)

            // 让 Agent 写提交信息要好几秒，期间得让用户看到它在干活，而不是按钮变灰。
            if let status = session.gitActionStatus {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            let canCommit = status.hasSomethingToCommit(includeUnstaged: includeUnstaged)
                && !session.gitActionInFlight

            VStack(alignment: .leading, spacing: 1) {
                EnvActionRow(
                    icon: "arrow.triangle.merge",
                    title: "提交",
                    hint: "⌘↩",
                    isEnabled: canCommit,
                    shortcut: KeyboardShortcut(.return, modifiers: .command)
                ) {
                    runCommit(alsoPush: false)
                }

                EnvActionRow(
                    icon: "arrow.up.circle",
                    title: "提交并推送",
                    isEnabled: canCommit
                ) {
                    runCommit(alsoPush: true)
                }

                EnvActionRow(
                    icon: "arrow.up.circle",
                    title: "推送",
                    isEnabled: status.canPush && !session.gitActionInFlight
                ) {
                    Task { await session.pushProject() }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private func runCommit(alsoPush: Bool) {
        let message = commitMessage
        let include = includeUnstaged
        Task {
            await session.commitProject(message: message, includeUnstaged: include, alsoPush: alsoPush)
            commitMessage = ""
        }
    }

    // MARK: - 任务清单

    private var completedCount: Int {
        session.todos.filter { $0.status == .completed }.count
    }

    private var todoSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.12)) { showTodos.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("任务清单")
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(showTodos ? 90 : 0))
                    Spacer(minLength: 6)
                    Text("\(completedCount)/\(session.todos.count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.green)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.14)))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showTodos {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(session.todos.enumerated()), id: \.offset) { _, item in
                        todoRow(item)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func todoRow(_ item: TodoItem) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: Self.todoIcon(item.status))
                .font(.system(size: 12))
                .foregroundStyle(Self.todoTint(item.status))
                .frame(width: 14)

            Text(item.content)
                .font(.system(size: 12))
                .foregroundStyle(item.status == .completed ? Color.secondary : Color.primary)
                .strikethrough(item.status == .completed, color: .secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        // minHeight 而不是固定高度：清单项可能折成两三行，固定高度会把文字裁掉。
        .frame(minHeight: PanelMetrics.rowHeight)
        .opacity(item.status == .pending ? 0.75 : 1)
    }

    private static func todoIcon(_ status: TodoStatus) -> String {
        switch status {
        case .completed: return "checkmark.circle.fill"
        case .inProgress: return "circle.lefthalf.filled"
        case .pending: return "circle"
        }
    }

    private static func todoTint(_ status: TodoStatus) -> Color {
        switch status {
        case .completed: return .green
        case .inProgress: return .accentColor
        case .pending: return .secondary
        }
    }
}

// MARK: - 行组件

/// 面板里的一行：图标 + 标题 + 右侧内容，可选展开箭头。给了 `action` 才可点。
private struct EnvRow<Trailing: View>: View {
    private let icon: String
    private let title: String
    private let isExpanded: Bool?
    private let action: (() -> Void)?
    private let trailing: Trailing
    @State private var isHovered = false

    init(
        icon: String,
        title: String,
        isExpanded: Bool? = nil,
        action: (() -> Void)? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.icon = icon
        self.title = title
        self.isExpanded = isExpanded
        self.action = action
        self.trailing = trailing()
    }

    var body: some View {
        if let action {
            Button(action: action) { content }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)

            Text(title)
                .font(.system(size: 12))

            Spacer(minLength: 8)

            trailing

            if let isExpanded {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
        }
        // 先撑内容区再补内边距：反过来的话 frame 会把内边距压掉，行反而变矮。
        .frame(height: PanelMetrics.rowHeight)
        .padding(.horizontal, 6)
        .padding(.vertical, PanelMetrics.rowVerticalPadding)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.primary.opacity(isHovered && action != nil ? 0.07 : 0))
        }
        .contentShape(Rectangle())
    }
}

/// 展开后挂在行下面的一行说明，缩进到与标题对齐。
private struct EnvDetail: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .truncationMode(.middle)
            .padding(.all, 6)
    }
}

private struct EnvValue: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

/// 提交 / 推送这类动作行。
private struct EnvActionRow: View {
    let icon: String
    let title: String
    var hint: String? = nil
    var isEnabled: Bool = true
    /// 挂在内部 Button 上而不是外层包装视图：`.keyboardShortcut` 只有落在真正的按钮上才生效。
    var shortcut: KeyboardShortcut? = nil
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        button
    }

    @ViewBuilder
    private var button: some View {
        let base = Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12))
                Spacer(minLength: 8)
                if let hint {
                    Text(hint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
                }
            }
            .frame(height: PanelMetrics.rowHeight)
            .padding(.horizontal, 6)
            .padding(.vertical, PanelMetrics.rowVerticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { isHovered = $0 }
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.primary.opacity(isHovered && isEnabled ? 0.08 : 0))
        }

        if let shortcut {
            base.keyboardShortcut(shortcut)
        } else {
            base
        }
    }
}

/// 面板头部的小图标按钮；`glassEffect` 只在 macOS 26 上可用，更早的系统只留 hover 底色。
private struct PanelGlyphButton: View {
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
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .background {
                    Circle().fill(Color.primary.opacity(isHovered ? 0.10 : 0))
                }
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 分支菜单

/// 「分支」行点开的浮层：搜索 + 分支列表 + 创建并检出。
///
/// 打开时现读一次分支列表——分支会被 Agent 或别的终端改动，缓存一份旧的会让用户切到
/// 一个已经不存在的分支。列表本身跟着 workspace 走，所以重开菜单时先用旧值渲染再刷新。
struct BranchMenuView: View {
    @ObservedObject var session: SessionController
    var onDismiss: () -> Void

    @State private var query = ""
    @State private var isCreating = false
    @State private var newBranchName = ""
    /// 打开时是否已经读过一次。用来区分「还没读过」和「读到了空列表」。
    @State private var hasLoaded = false
    @FocusState private var searchFocused: Bool

    private var canSwitch: Bool {
        guard case .ready(let status) = session.gitState else { return false }
        return !status.hasStagedChanges && !status.hasUnstagedChanges
    }

    private var dirtyMessage: String? {
        guard case .ready(let status) = session.gitState else { return nil }
        return (status.hasStagedChanges || status.hasUnstagedChanges)
            ? "工作区有未提交的改动，请先提交后再切换分支"
            : nil
    }

    /// 搜索框里打进去的内容。按名字过滤，同时作为「新建」的默认名字。
    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filtered: [RemoteBranch] {
        guard !trimmedQuery.isEmpty else { return session.branches }
        return session.branches.filter {
            $0.name.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.shortName.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var localBranches: [RemoteBranch] { filtered.filter { !$0.isRemote } }
    private var remoteBranches: [RemoteBranch] { filtered.filter(\.isRemote) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField

            Divider().padding(.top, 6)

            if let dirtyMessage {
                noticeRow(icon: "exclamationmark.triangle", text: dirtyMessage)
            }
            if let branchError = session.branchError {
                noticeRow(icon: "xmark.circle", text: branchError)
            }
            upstreamNote

            branchList

            Divider()

            createRow
        }
        .frame(width: 300)
        .task {
            // 每次打开都重读，且读之前先清掉上次的错误——那个错误说的是上一次操作。
            await session.loadBranches()
            hasLoaded = true
        }
    }

    // MARK: - 搜索

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: Self.menuIconSize))
                .foregroundStyle(.secondary)

            TextField("搜索分支", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: Self.menuFontSize))
                .focused($searchFocused)
        }
        .padding(.horizontal, 13)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .onAppear { searchFocused = true }
    }

    /// 列表区的高度区间。只设上限的话，分支只有一两条时菜单会缩成一条窄缝，看着不像
    /// 一个菜单；下限保证任何分支数量下都有一块像样的列表区域。
    private static let listMinHeight: CGFloat = 200
    private static let listMaxHeight: CGFloat = 360

    /// 菜单里的行比面板正文更舒展：这是个独立浮层，不必迁就面板那套紧凑度量。
    private static let menuRowHeight: CGFloat = 30
    private static let menuIconSize: CGFloat = 13
    private static let menuFontSize: CGFloat = 13.5

    // MARK: - 列表

    @ViewBuilder
    private var branchList: some View {
        if session.branches.isEmpty && !hasLoaded {
            loadingRow
        } else if filtered.isEmpty {
            emptyRow
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !localBranches.isEmpty {
                        sectionHeader("分支")
                        ForEach(localBranches) { branchRow($0) }
                    }
                    if !remoteBranches.isEmpty {
                        sectionHeader("远程分支")
                        ForEach(remoteBranches) { branchRow($0) }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                // 撑满滚动区：分支少时列表靠上排，剩下的留白在下面，而不是把菜单压扁。
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .frame(minHeight: Self.listMinHeight, maxHeight: Self.listMaxHeight)
        }
    }

    private var loadingRow: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text("读取分支…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 13)
        .padding(.vertical, 12)
    }

    private var emptyRow: some View {
        Text(trimmedQuery.isEmpty ? "没有读到分支" : "没有匹配的分支")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 13)
            .padding(.vertical, 12)
    }

    private func noticeRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 5)
    }

    /// 当前分支的上游与待推送数。原来挂在面板的「分支」行下面，改成菜单后挪进来——
    /// 切分支前最该知道的就是当前这条分支落后/领先上游多少。
    @ViewBuilder
    private var upstreamNote: some View {
        if case .ready(let status) = session.gitState {
            Text(status.upstream.isEmpty
                 ? "当前分支没有上游"
                 : "上游 \(status.upstream) · 待推送 \(status.ahead)")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 13)
                .padding(.vertical, 5)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.top, 8)
            .padding(.bottom, 3)
    }

    private func branchRow(_ branch: RemoteBranch) -> some View {
        Button {
            guard !branch.isCurrent else { return }
            Task {
                await session.switchBranch(to: branch)
                if session.branchError == nil { onDismiss() }
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: Self.menuIconSize))
                    .foregroundStyle(.secondary)
                    .frame(width: 17)

                Text(branch.name)
                    .font(.system(size: Self.menuFontSize))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                if branch.isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else if branch.isRemote {
                    Text("远程")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
            }
            .frame(height: Self.menuRowHeight)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(BranchRowButtonStyle(
            isEnabled: canSwitch && !session.branchActionInFlight
        ))
        .help(branch.isRemote ? "检出 \(branch.shortName) 并跟踪 \(branch.name)" : branch.name)
    }

    // MARK: - 新建

    @ViewBuilder
    private var createRow: some View {
        if isCreating {
            newBranchForm
        } else {
            Button {
                newBranchName = trimmedQuery
                isCreating = true
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "plus")
                        .font(.system(size: Self.menuIconSize))
                        .frame(width: 17)
                    Text("创建并检出…")
                        .font(.system(size: Self.menuFontSize))
                    Spacer(minLength: 8)
                }
                .frame(height: Self.menuRowHeight)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(BranchRowButtonStyle(isEnabled: canSwitch))
        }
    }

    private var newBranchForm: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextField("新分支名…", text: $newBranchName)
                .textFieldStyle(.plain)
                .font(.system(size: Self.menuFontSize))
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                }
                .onSubmit { submitNewBranch() }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("取消") { isCreating = false }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Button("创建") { submitNewBranch() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || session.branchActionInFlight)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private func submitNewBranch() {
        let name = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        Task {
            await session.switchBranch(to: RemoteBranch(name: name, isRemote: false), createNew: true, newName: name)
            if session.branchError == nil { onDismiss() }
        }
    }
}

/// 分支行的 hover / 选中底色。`ButtonStyle` 而不是 `.background`：列表在 `ScrollView` 里
/// 逐行挂 `@State` 会每行一份 hover 状态，样式集中在这里更省。
private struct BranchRowButtonStyle: ButtonStyle {
    let isEnabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        RowBody(configuration: configuration, isEnabled: isEnabled)
    }

    private struct RowBody: View {
        let configuration: Configuration
        let isEnabled: Bool
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(isHovered && isEnabled ? 0.07 : 0))
                }
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { isHovered = $0 }
        }
    }
}
