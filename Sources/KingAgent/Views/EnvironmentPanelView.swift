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
    @State private var showBranchDetail = false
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
            showBranchDetail = false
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
            isExpanded: showBranchDetail,
            action: { withAnimation(.easeInOut(duration: 0.12)) { showBranchDetail.toggle() } }
        ) {
            EnvValue(status.branch.isEmpty ? "未知" : status.branch)
        }
        if showBranchDetail {
            EnvDetail(
                status.upstream.isEmpty
                    ? "没有上游分支"
                    : "上游 \(status.upstream) · 待推送 \(status.ahead)"
            )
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
            .padding(.leading, 30)
            .padding(.trailing, 6)
            .padding(.bottom, 3)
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
