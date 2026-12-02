import SwiftUI
import AppKit

@MainActor
final class AppRoot: ObservableObject {
    static let shared = AppRoot()
    let store = HostStore()
    let session = SessionController()
    @Published var showHostEditor = false
    @Published var editingHost: HostProfile?
    /// `showHostEditor` opened from the「主机」header's「新建主机」button rather than
    /// 「编辑主机」, which is what selects the ssh config picker over the blank form.
    @Published var isAddingHost = false
    @Published var showProjectEditor = false
    @Published var editingProject: ProjectItem?
    /// `showProjectEditor` opened from「添加项目」rather than「编辑项目」, which is what
    /// decides between creating a project and renaming an existing one.
    @Published var isAddingProject = false
}

/// 详情栏里正文与环境信息面板的尺寸约定。
///
/// 环境面板是悬浮层，不能进 HStack：否则 ScrollView 被挤窄，滚动条会落在正文和面板中间。
/// 滚动容器始终铺满详情栏，正文列靠 `trailingReserve` 在「去掉面板占用后的轨道」里居中。
///
/// 窗口宽于 1800 时沿用旧布局：720 列在整栏居中，面板浮在右侧留白。
/// 缩到 1800 及以下才走三档（跟 Codex 同一套）：
/// - 中等：正文在「去掉面板占用后的轨道」里居中（轨道窄于 720 时跟着收缩），面板仍贴右
/// - 再窄到剩余轨道放不下可读正文：面板收进顶栏按钮的下拉
///
/// 面板宽度挂在这里而不是 `EnvironmentPanelView` 上：后者是 MainActor 隔离的视图类型，
/// 它的静态属性在非隔离上下文里读不到（Swift 6 严格并发），而这个常量要在布局计算里用。
enum DetailLayout {
    static let sidePanelWidth: CGFloat = 296
    static let sidePanelTrailingPadding: CGFloat = 24
    static let sidePanelTopPadding: CGFloat = 12
    /// 正文与面板之间、以及正文左侧，收起前各留这么多。
    static let sidePanelGap: CGFloat = 20
    /// 与 `MarkdownBody.maxContentWidth` 同步；那边是 MainActor 隔离，这里不能引用。
    static let contentColumnWidth: CGFloat = 720
    static let contentHorizontalPadding: CGFloat = 32
    /// 中等档正文会随剩余轨道收缩；低于这个宽度再并排，输入栏按钮会挤在一起。
    static let minContentWidth: CGFloat = 400

    /// 面板贴右时从详情栏右缘量起的占位：卡片宽度 + 右侧内边距。
    static let panelOccupancy: CGFloat = sidePanelWidth + sidePanelTrailingPadding

    /// 剩余轨道不够放下最小正文 + 内边距 + 两侧间隙时收起面板。
    static let collapseBelowWidth: CGFloat =
        minContentWidth + contentHorizontalPadding + panelOccupancy + sidePanelGap * 2

    /// 详情栏高于此值时，整栏居中的 720 列右侧留白已经够放下面板 + 间隙。
    /// 窗口虽宽、但 inspector / 侧栏把详情栏吃到这个值以下时，仍走剩余轨道以免重叠。
    static let centerInFullWidthAt: CGFloat =
        contentColumnWidth + contentHorizontalPadding + (panelOccupancy + sidePanelGap) * 2

    /// 窗口缩到此时起改走剩余轨道居中；更宽则沿用整栏居中的旧布局。
    static let compactLayoutAtWindowWidth: CGFloat = 1800

    enum Chrome: Equatable {
        /// 面板悬浮贴右。`trailingReserve` 为 0 时正文在整栏居中；为 `panelOccupancy`
        /// 时正文在剩余轨道里居中。
        case floating(trailingReserve: CGFloat)
        case collapsed

        var showsSidePanel: Bool {
            if case .floating = self { return true }
            return false
        }

        var isCollapsed: Bool {
            if case .collapsed = self { return true }
            return false
        }

        var trailingReserve: CGFloat {
            switch self {
            case .floating(let reserve): return reserve
            case .collapsed: return 0
            }
        }
    }

    static func chrome(windowWidth: CGFloat, detailWidth: CGFloat) -> Chrome {
        if detailWidth < collapseBelowWidth {
            return .collapsed
        }
        // 窗口仍宽、且详情栏本身也够放下整栏居中：沿用旧布局。
        if windowWidth > compactLayoutAtWindowWidth, detailWidth >= centerInFullWidthAt {
            return .floating(trailingReserve: 0)
        }
        return .floating(trailingReserve: panelOccupancy)
    }
}

struct ContentView: View {
    @ObservedObject private var root = AppRoot.shared
    @ObservedObject private var store = AppRoot.shared.store
    @ObservedObject private var session = AppRoot.shared.session
    @ObservedObject private var commands = AppCommandCenter.shared
    @State private var showTerminal = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// 环境信息展示档。默认按「很宽 / 旧布局」处理，避免首帧先闪收起按钮或把正文往左推。
    @State private var envChrome: DetailLayout.Chrome = .floating(trailingReserve: 0)
    /// 默认按宽窗，首帧量到真实尺寸前不误走中等档。
    @State private var windowWidth: CGFloat = DetailLayout.compactLayoutAtWindowWidth + 1
    @State private var detailWidth: CGFloat = DetailLayout.centerInFullWidthAt

    private var selectedHost: HostProfile? {
        store.hosts.first { $0.id == session.selectedHostID }
    }

    private var selectedConversation: ConversationItem? {
        session.selectedConversationID.flatMap { store.conversation(id: $0) }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(store: store, session: session, root: root)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
                .background {
                    GeometryReader { proxy in
                        WindowTitleBar()
                            .frame(height: proxy.safeAreaInsets.top)
                            .offset(y: -proxy.safeAreaInsets.top)
                    }
                }
        } detail: {
            detail
        }
        .inspector(isPresented: Binding(
            get: { session.showFilesPanel || session.showSubagentPanel },
            set: { presented in
                if !presented {
                    if session.showFilesPanel { session.toggleFilesPanel() }
                    session.closeSubagentPanel()
                }
            }
        )) {
            Group {
                if session.showFilesPanel {
                    FilesView(session: session)
                } else {
                    SubagentPanelView(session: session)
                }
            }
            .inspectorColumnWidth(min: 320, ideal: 420, max: 720)
        }
        .sheet(isPresented: $root.showHostEditor) {
            if let host = root.editingHost {
                HostEditSheet(
                    host: host,
                    isAddingHost: root.isAddingHost,
                    existingAliases: Set(store.hosts.compactMap(\.sshConfigAlias))
                ) { updated in
                    store.upsert(updated)
                }
            }
        }
        .sheet(isPresented: $session.showNewConversation) {
            NewConversationSheet(store: store, session: session)
        }
        .sheet(isPresented: $root.showProjectEditor) {
            if let project = root.editingProject, let host = store.host(id: project.hostID) {
                ProjectEditSheet(
                    host: host,
                    store: store,
                    project: project,
                    isAdding: root.isAddingProject
                )
                .id("\(project.id)-\(root.isAddingProject)")
            }
        }
        .sheet(isPresented: $session.showRenameConversation) {
            RenameConversationSheet(store: store, session: session)
        }
        .onAppear {
            session.bind(store: store)
            // 从别的应用切回来时远端可能已经被改过，面板要跟上。
            session.startObservingAppActivation()
            commands.sidebarCollapsed = columnVisibility == .detailOnly
        }
        .onChange(of: columnVisibility) { _, value in
            commands.sidebarCollapsed = value == .detailOnly
        }
        .onChange(of: commands.sidebarToggleNonce) { _, _ in
            withAnimation(.easeInOut(duration: 0.2)) {
                columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
            }
        }
        .overlay {
            if commands.quickSwitcherPresented {
                QuickSwitcher(store: store, session: session)
            } else if commands.cheatSheetPresented {
                ShortcutCheatSheet()
            }
        }
        // 窗口宽度（含侧栏、inspector）：>1800 走旧布局，缩到 1800 起走剩余轨道。
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: {
            windowWidth = $0
            envChrome = DetailLayout.chrome(windowWidth: $0, detailWidth: detailWidth)
        }
    }

    @ViewBuilder
    private var detail: some View {
        VStack(spacing: 0) {
            if store.hosts.isEmpty {
                FirstRunSetupView(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        WindowTitleBar().frame(height: HeaderView.titleBarHeight)
                    }
            } else if let host = selectedHost, let conv = selectedConversation {
                HeaderView(
                    title: conv.title,
                    subtitle: "\(host.name) · \(host.displayTarget)",
                    isSidebarCollapsed: columnVisibility == .detailOnly,
                    isEnvironmentCollapsed: envChrome.isCollapsed,
                    store: store,
                    session: session,
                    showTerminal: $showTerminal
                )

                if let saveError = store.saveError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("未能保存：\(saveError)")
                            .font(.callout)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("重试") { store.flushPendingSave() }
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                    .accessibilityElement(children: .combine)
                }

                ChatView(
                    session: session,
                    store: store,
                    projectName: store.project(id: conv.projectID)?.name ?? "",
                    trailingReserve: envChrome.trailingReserve,
                    focusComposerNonce: commands.focusComposerNonce
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 悬浮在滚动层之上：ScrollView 仍铺满详情栏，滚动条贴右缘。
                .overlay(alignment: .topTrailing) {
                    if envChrome.showsSidePanel {
                        EnvironmentPanelView(session: session)
                            .padding(.top, DetailLayout.sidePanelTopPadding)
                            .padding(.trailing, DetailLayout.sidePanelTrailingPadding)
                    }
                }

                if showTerminal {
                    Divider()
                    TerminalView(session: session)
                        .frame(height: 300)
                }
            } else {
                ContentUnavailableView(
                    "选择一个对话",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("左侧选择主机下的项目对话，或新建对话")
                )
                // Must fill the pane, otherwise the stack shrinks to this view's
                // intrinsic size and the `.background` below paints a small opaque
                // rectangle instead of covering the whole detail column.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    WindowTitleBar().frame(height: HeaderView.titleBarHeight)
                }
            }
        }
        // 详情栏自己的宽度：收起面板、以及窗口虽宽但侧栏/inspector 把栏吃窄时，
        // 仍按栏宽决定是否重叠。窗口尺寸、侧栏开合都会经过这里重新量。
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: {
            detailWidth = $0
            envChrome = DetailLayout.chrome(windowWidth: windowWidth, detailWidth: $0)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// macOS 26 Liquid Glass circle, Finder-style, with an explicit hover tint —
/// `Glass.interactive()` alone never registered hover behind a `.plain` button,
/// so the fill is driven by `onHover`. Older systems get the tint without the glass.
private struct HeaderIconButton: View {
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
                .frame(width: 30, height: 30)
                .contentShape(Circle())
                .background {
                    Circle()
                        .fill(Color.primary.opacity(isHovered ? 0.12 : 0))
                }
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

struct HeaderView: View {
    let title: String
    let subtitle: String
    let isSidebarCollapsed: Bool
    /// 详情栏放不下并排的环境面板时，环境信息改从这个按钮的下拉菜单里看。
    let isEnvironmentCollapsed: Bool

    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @Binding var showTerminal: Bool
    @State private var showEnvironment = false

    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @State private var editingConversationID: UUID?
    @State private var clickMonitor: Any?
    @FocusState private var titleFocused: Bool

    /// 侧边栏收起后详情栏从窗口左缘起，系统红绿灯（到 79pt）和浮动在标题栏带里的
    /// 侧边栏按钮（100–148pt，macOS 26 实测）会压住顶栏文字；留到 156pt 让开它们。
    private static let collapsedLeadingInset: CGFloat = 156

    /// 顶栏高度。顶栏自己 `.frame(height: 56)`；判定点击落点用同一个常量。
    static let titleBarHeight: CGFloat = 56

    private var statusIsFailed: Bool {
        if case .failed = session.status { return true }
        return false
    }

    /// 连接正常时仍显示主机名。断开或正在重连时把状态接在后面，避免只靠侧边栏圆点。
    private var statusLine: String {
        switch session.status {
        case .connected, .idle:
            return subtitle
        case .connecting:
            return "\(subtitle) · 正在重新连接…"
        case .failed:
            return "\(subtitle) · \(session.status.label)"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                titleRow

                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(statusIsFailed ? Color.red : Color.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 12)

            if case .connecting = session.status {
                ProgressView()
                    .controlSize(.small)
                    .help("正在重新连接")
            }
            if case .failed = session.status, let hostID = session.selectedHostID {
                Button("重新连接") {
                    Task { await session.reconnect(hostID: hostID) }
                }
                .controlSize(.small)
                .help("重新连接这台主机")
            }

            if isEnvironmentCollapsed {
                HeaderIconButton(systemImage: "sidebar.right", help: "环境信息") {
                    showEnvironment.toggle()
                }
                .popover(isPresented: $showEnvironment, arrowEdge: .bottom) {
                    EnvironmentPanelView(
                        session: session,
                        isEmbedded: true,
                        onClose: { showEnvironment = false }
                    )
                    .padding(12)
                    .frame(width: EnvironmentPanelView.panelWidth)
                }
            }

            HeaderIconButton(
                systemImage: session.showFilesPanel ? "folder.fill" : "folder",
                help: session.showFilesPanel ? "收起远程文件" : "展开远程文件"
            ) {
                session.toggleFilesPanel()
            }
            .foregroundStyle(session.showFilesPanel ? Color.accentColor : Color.secondary)
            .accessibilityLabel("远程文件")

            HeaderIconButton(
                systemImage: showTerminal ? "terminal.fill" : "terminal",
                help: showTerminal ? "收起终端" : "展开终端"
            ) {
                withAnimation(.easeInOut(duration: 0.15)) { showTerminal.toggle() }
            }
            .foregroundStyle(showTerminal ? Color.accentColor : Color.secondary)
        }
        .padding(.leading, isSidebarCollapsed ? Self.collapsedLeadingInset : 16)
        .padding(.trailing, 16)
        .frame(height: 56)
        .background { WindowTitleBar() }
        // 编辑中切走对话时收尾；鼠标点击已在事件监听里提交，这里是键盘切换等路径的兜底。
        .onChange(of: session.selectedConversationID) { _, _ in
            endTitleEdit()
        }
        .onChange(of: isEnvironmentCollapsed) { _, collapsed in
            if !collapsed { showEnvironment = false }
        }
        .onDisappear { removeClickMonitor() }
    }

    @ViewBuilder
    private var titleRow: some View {
        if isEditingTitle {
            TextField("对话名称", text: $titleDraft)
                .textFieldStyle(.plain)
                .font(.headline)
                .focused($titleFocused)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.06))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
                }
                .frame(maxWidth: 420, alignment: .leading)
                .onSubmit { commitTitle() }
                .onChange(of: titleFocused) { _, focused in
                    if !focused { commitTitle() }
                }
                .onAppear { titleFocused = true }
                // 这里没有真的「取消」按钮可以挂 Esc，用零尺寸按钮承载 cancelAction 快捷键。
                .background {
                    Button("", action: cancelTitleEdit)
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                }
        } else {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture { beginTitleEdit() }
                .help("点击修改标题")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func beginTitleEdit() {
        editingConversationID = session.selectedConversationID
        titleDraft = title
        isEditingTitle = true
        installClickMonitor()
    }

    /// 回车、点框外（含失焦、切对话）都算保存；空标题原样放弃。
    private func commitTitle() {
        guard let id = editingConversationID, id == session.selectedConversationID else { return }
        let name = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        endTitleEdit()
        guard !name.isEmpty, name != title else { return }
        store.renameConversation(id: id, title: name)
    }

    private func cancelTitleEdit() {
        endTitleEdit()
    }

    private func endTitleEdit() {
        editingConversationID = nil
        isEditingTitle = false
    }

    /// macOS 上点到不可聚焦的空白处不会让文本框失焦，所以用它补上「点框外 = 提交」。
    /// 监听只旁观事件不改写，因此不影响窗口拖拽、聊天选取和终端输入。
    /// 编辑结束时不在这里移除：避免在回调内部移除自身监听。非编辑状态下它只是一次
    /// 会被 guard 挡掉的空调用，改由下次编辑重装、视图消失时释放。
    private func installClickMonitor() {
        removeClickMonitor()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            MainActor.assumeIsolated {
                guard isEditingTitle else { return }
                if !clickIsInsideTitleField(event) { commitTitle() }
            }
            return event
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    /// 编辑框自己的屏幕范围。不能拿文本视图来认：`.focused` 的输入框在 macOS 上是由
    /// `NSTextField`（字段编辑器借用它的窗口）承载的，`hitTest` 会返回 `NSTextField`，
    /// 所以才被误判成框外——点框内任意位置都会提交并退出编辑。顶栏右侧什么都不做的那片
    /// 背景是窗口底色、同样不是文本视图，一处 `NSTextView` 判定漏掉两种框内区域。
    /// 拿不到输入框时返回空矩形，退化成「点哪都算框外」，与改动前一致。
    private func titleFieldFrameInScreen() -> NSRect {
        guard let window = NSApp.keyWindow,
              let content = window.contentView,
              let field = mouseTargetsTitleField(in: content) else { return .zero }
        return window.convertToScreen(field.convert(field.bounds, to: nil))
    }

    private func mouseTargetsTitleField(in view: NSView) -> NSView? {
        if view is NSTextField { return view }
        for subview in view.subviews {
            if let found = mouseTargetsTitleField(in: subview) { return found }
        }
        return nil
    }

    /// 落点算框内的只有两处：编辑框本身，以及顶栏右侧那片什么都不做的背景
    /// （窗口底色，点它保留编辑态、不提交）。
    private func clickIsInsideTitleField(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return true }
        let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
        if titleFieldFrameInScreen().insetBy(dx: -2, dy: -2).contains(screenPoint) { return true }
        // 顶栏用 window.frame 自己算：`contentView` 是铺满窗口的 `NSHostingView`，它上面
        // 的 SwiftUI 内层视图 frame 是两个坐标系之间的换算，不能用。屏幕坐标原点在左下，
        // 所以顶栏是窗口顶边往下 56pt；x 从窗口左缘起算，别从屏幕左缘（窗口不贴左时算错）。
        let bar = NSRect(x: window.frame.minX, y: window.frame.maxY - Self.titleBarHeight,
                         width: window.frame.width, height: Self.titleBarHeight)
        return bar.contains(screenPoint)
    }
}
