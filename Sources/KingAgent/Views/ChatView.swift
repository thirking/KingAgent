import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// NSTextView subclass that captures pasted images before default text paste.
final class PasteAwareTextView: NSTextView {
    var onPasteImages: (([AttachedImage]) -> Void)?

    /// ⌘V often never reaches `paste(_:)` inside SwiftUI representables — intercept here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers == "v" {
            handleImageAwarePaste()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        handleImageAwarePaste()
    }

    override func pasteAsPlainText(_ sender: Any?) {
        handleImageAwarePaste()
    }

    override func pasteAsRichText(_ sender: Any?) {
        handleImageAwarePaste()
    }

    private func handleImageAwarePaste() {
        let pb = NSPasteboard.general
        guard ImagePasteSupport.pasteboardHasImagePayload(pb) else {
            // Plain text / other: paste as plain text so file attachments never sneak in.
            super.pasteAsPlainText(nil)
            return
        }
        let images = ImagePasteSupport.images(from: pb)
        if images.isEmpty {
            NSSound.beep()
            return
        }
        onPasteImages?(images)
    }
}

/// Text editor that maps Return to send and Shift-/Control-Return to a literal newline.
/// When the slash picker is open, Return confirms a command and arrows move the selection.
struct ComposerEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var onSubmit: () -> Void
    var canSubmit: () -> Bool
    var onPasteImages: ([AttachedImage]) -> Void
    /// 编辑器上报排版后的文字高度，父视图据此决定输入框高度。
    var onContentHeightChange: (CGFloat) -> Void
    var isSlashMenuOpen: () -> Bool = { false }
    var onSlashMoveUp: () -> Void = {}
    var onSlashMoveDown: () -> Void = {}
    var onSlashConfirm: () -> Void = {}
    var onSlashCancel: () -> Void = {}
    var focusNonce: Int = 0

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = PasteAwareTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 64))
        textView.delegate = context.coordinator
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        // 左右内缩统一交给外层 SwiftUI padding：textContainerInset.width 的 8 再加
        // lineFragmentPadding 默认的 5，会把光标推到图片条与底部工具栏右侧 13pt。
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainerInset = NSSize(width: 0, height: 8)
        textView.minSize = NSSize(width: 0, height: 64)
        // No height cap here: capping maxSize freezes the document height, so the
        // clip view stops scrolling and the caret goes off-screen past ~5 lines.
        // The visible cap comes from the SwiftUI .frame(maxHeight: 140) below.
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.onPasteImages = { [weak coordinator = context.coordinator] images in
            coordinator?.parent.onPasteImages(images)
        }

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.autoresizesSubviews = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? PasteAwareTextView else { return }
        context.coordinator.parent = self
        textView.onPasteImages = { [weak coordinator = context.coordinator] images in
            coordinator?.parent.onPasteImages(images)
        }
        // 流式输出会让父视图每个 token 都重绘。组字（中文输入法）时 string 里有未上屏的
        // 标记文本，绑定里还是上次提交的内容；绑定没变就不要回写，否则会取消组字并把光标
        // 甩到末尾。绑定变了（发送、切换对话、斜杠命令）仍以绑定为准。
        let composing = textView.hasMarkedText() && context.coordinator.bindingMatches(text)
        if !composing {
            context.coordinator.applyBinding(text, to: textView)
        }
        context.coordinator.reportContentHeight(of: textView)
        textView.isEditable = isEditable
        guard context.coordinator.appliedFocusNonce != focusNonce else { return }
        context.coordinator.appliedFocusNonce = focusNonce
        guard focusNonce > 0 else { return }
        DispatchQueue.main.async { [weak scrollView] in
            guard let scrollView, let textView = scrollView.documentView as? NSTextView else { return }
            scrollView.window?.makeFirstResponder(textView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerEditor
        private var lastReportedHeight: CGFloat = 0
        var appliedFocusNonce = 0
        /// Last binding value applied or published. A parent refresh that echoes
        /// this value must not touch the caret.
        private var observedBinding: String?

        init(_ parent: ComposerEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            // 组字期间不要把未上屏文本写进绑定，否则紧接着的 updateNSView 会整段替换。
            if textView.hasMarkedText() {
                reportContentHeight(of: textView)
                return
            }
            observedBinding = textView.string
            parent.text = textView.string
            reportContentHeight(of: textView)
        }

        func bindingMatches(_ binding: String) -> Bool {
            observedBinding == binding
        }

        /// Write `binding` into the text view only when it changed outside the editor.
        /// Slash confirm, send, and conversation switch replace the whole string and
        /// put the caret at the end. Keystrokes and IME keep the insertion point.
        func applyBinding(_ binding: String, to textView: NSTextView) {
            let bindingChanged = observedBinding != binding
            observedBinding = binding
            guard textView.string != binding else { return }
            if textView.window?.firstResponder === textView, !bindingChanged {
                return
            }
            textView.string = binding
            let end = (binding as NSString).length
            textView.setSelectedRange(NSRange(location: end, length: 0))
        }

        /// 输入框要贴着文字长高，所以把排版后的实际高度报给 SwiftUI；超出的部分仍由内部
        /// 滚动承担（textView.maxSize 没有上限，这里的上限只决定框有多高）。
        func reportContentHeight(of textView: NSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let height = ceil(layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2)
            guard abs(height - lastReportedHeight) > 0.5 else { return }
            lastReportedHeight = height
            DispatchQueue.main.async { [weak self] in
                self?.parent.onContentHeightChange(height)
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // ⌃Return / ⌃J arrive here as insertLineBreak:, whose default action inserts
            // U+2028. That renders as a line break in the editor but is invisible to the
            // Markdown renderer and to the agent, which only splits on U+000A.
            if commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
                textView.insertText("\n", replacementRange: textView.selectedRange())
                return true
            }
            if parent.isSlashMenuOpen() {
                switch commandSelector {
                case #selector(NSResponder.moveUp(_:)):
                    parent.onSlashMoveUp()
                    return true
                case #selector(NSResponder.moveDown(_:)):
                    parent.onSlashMoveDown()
                    return true
                case #selector(NSResponder.insertNewline(_:)):
                    parent.onSlashConfirm()
                    return true
                case #selector(NSResponder.cancelOperation(_:)):
                    parent.onSlashCancel()
                    return true
                default:
                    return false
                }
            }
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else {
                return false
            }
            // Shift-Return 与 Return 落到同一个 selector，只能靠当前事件的修饰键区分；
            // CapsLock / Fn 会跟着带进来，所以按「除 Shift 外没有别的修饰键」放行。
            let modifiers = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
            if modifiers.contains(.shift),
               modifiers.subtracting([.shift, .capsLock, .function]).isEmpty {
                textView.insertText("\n", replacementRange: textView.selectedRange())
                return true
            }
            if parent.canSubmit() {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

/// Offset + at-bottom flag, because the two are read in one callback and must not be
/// split into separate `onScrollGeometryChange` observers (a growth-only change would
/// then look like the user arriving back at the bottom).
private struct ChatScrollMetrics: Equatable {
    var offset: CGFloat
    var atBottom: Bool
    var contentHeight: CGFloat
    var containerHeight: CGFloat
}

/// Follow state lives in a plain class on purpose: it is written on every scroll tick, and
/// keeping it in @State re-rendered the transcript per tick. Mutating the instance does not
/// invalidate the view, and the onChange closures read it at call time.
@MainActor
private final class ChatScrollFollow {
    var stick = true
    var lastOffset: CGFloat = 0
}

/// 滚动位置只按大约一屏一档发布，长对话据此决定哪些行要真正建出来。
/// 行高记在字典里、不触发刷新：占位高度在下一次滚动分档时才用上。
@MainActor
final class TranscriptViewport: ObservableObject {
    @Published private(set) var revision = 0
    private(set) var offset: CGFloat = 0
    private(set) var viewportHeight: CGFloat = 800
    private(set) var pinToBottom = true
    var heights: [UUID: CGFloat] = [:]
    private var bucket = Int.min
    private var publishQueued = false

    func noteScroll(offset: CGFloat, viewportHeight: CGFloat, pinToBottom: Bool) {
        self.offset = offset
        if viewportHeight > 1 {
            self.viewportHeight = viewportHeight
        }
        let nextBucket = Int((offset / 180).rounded(.down))
        let heightBucket = Int((self.viewportHeight / 40).rounded(.down))
        let pinChanged = self.pinToBottom != pinToBottom
        self.pinToBottom = pinToBottom
        let combined = nextBucket &* 4096 &+ heightBucket
        guard pinChanged || combined != bucket else { return }
        bucket = combined
        schedulePublish()
    }

    func reset() {
        offset = 0
        pinToBottom = true
        bucket = Int.min
        heights.removeAll()
        revision += 1
    }

    func remember(_ height: CGFloat, for id: UUID) {
        guard height.isFinite, height > 1 else { return }
        if let existing = heights[id], abs(existing - height) < 1 { return }
        heights[id] = height
    }

    private func schedulePublish() {
        guard !publishQueued else { return }
        publishQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.publishQueued = false
            self.revision += 1
        }
    }
}

private extension View {
    func composerCircleHover() -> some View {
        modifier(ComposerCircleHover())
    }

    /// 用户消息下方图标按钮的 hover 反馈：圆角矩形底色 + 一个够手点的命中区。
    /// 尺寸必须留在这里——只给图标画背景的话，底色紧贴字形，点起来也太小。
    func messageIconHover() -> some View {
        modifier(MessageIconHover())
    }

    /// 滚动条贴详情栏右缘，所以不能靠挤窄 ScrollView 给面板让位。
    /// 只把这一列在「去掉面板占用后的宽度」里居中：空白 | 内容 | 空白 | 悬浮面板。
    func reservedChatColumn(trailing: CGFloat) -> some View {
        self
            .frame(maxWidth: .infinity)
            .padding(.trailing, trailing)
    }
}

/// 用户消息下方图标按钮（拷贝 / 重新编辑）的悬停底色。圆角矩形而不是胶囊/圆形：
/// 这两个图标并排贴着，方一点和消息气泡的圆角是同一种观感。
private struct MessageIconHover: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .frame(width: 22, height: 20)
            .contentShape(RoundedRectangle(cornerRadius: 5))
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(isHovered ? 0.08 : 0))
            )
            .onHover { isHovered = $0 }
            .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

/// Hover feedback for the attachment menu, whose label cannot track hover directly.
private struct ComposerCircleHover: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(Circle().fill(Color.primary.opacity(isHovered ? 0.08 : 0)))
            .onHover { isHovered = $0 }
            .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

/// Parent link and the remote-fork limitation for a conversation created by 分叉.
private struct ForkOriginBanner: View {
    let parentTitle: String?
    let note: String
    let pending: Bool
    let onOpenParent: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
                if let onOpenParent, let parentTitle {
                    Button(action: onOpenParent) {
                        Text(ConversationFork.parentLinkTitle(parentTitle))
                            .underline()
                    }
                    .buttonStyle(.plain)
                    .help("打开父对话")
                } else {
                    Text(parentTitle.map { ConversationFork.parentLinkTitle($0) } ?? "父对话已删除")
                }
                if pending {
                    Text("未绑定远端")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                }
            }
            .font(.callout)
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }
}

struct ChatView: View {
    @ObservedObject var session: SessionController
    @ObservedObject var store: HostStore
    let projectName: String
    /// 右侧悬浮环境面板占掉的宽度。滚动条要贴着详情栏右缘，所以 ScrollView 仍铺满，
    /// 只把正文列、输入框在剩余轨道里居中（左右留白等宽）。
    var trailingReserve: CGFloat = 0
    /// 命令菜单「聚焦输入框」每次加一。0 表示还没人要求聚焦，避免一出现就抢走终端焦点。
    var focusComposerNonce: Int = 0
    @State private var previewImage: AttachedImage?
    @State private var showModelPicker = false
    @State private var showEffortPicker = false
    @State private var showPermissionPicker = false
    @State private var modelQuery = ""
    /// 点了「回退文件到此处」的那条用户消息，确认后才真正执行——它会改远端文件并重启会话。
    @State private var rewindFilesTarget: ChatMessage.ID?
    /// 点了「回到此处（含对话）」的那条用户消息。与文件回退分开：它不可逆。
    @State private var rewindConversationTarget: ChatMessage.ID?
    /// 聊天区视口宽度。中等档要用它算出剩余轨道里正文列的实际宽度。
    @State private var viewportWidth: CGFloat = 0
    @State private var slashIndex = 0
    /// 编辑器上报的文字高度（空框为 0，靠下限兜成一行）。
    @State private var composerEditorHeight: CGFloat = 32
    /// Follow state lives in a plain class on purpose: it is written on every scroll tick, and
    /// keeping it in @State re-rendered the transcript per tick. Mutating the instance does not
    /// invalidate the view, and the onChange closures read it at call time.
    @State private var follow = ChatScrollFollow()
    @StateObject private var transcriptViewport = TranscriptViewport()
    /// 底部浮动输入区（状态行 + 提问面板 + 输入框）的实测高度。首帧量到之前先按最小
    /// 输入框估一个，免得底部留白闪成 0、最后一条消息垫在输入框下面。
    @State private var floatingDockHeight: CGFloat = 140
    /// 提问面板盖在消息区上的高度上限。滚动区底部要留同样的空，最新消息才不会垫在面板下面。
    private static let askPanelMaxHeight: CGFloat = 360
    private static let askPanelBottomPadding: CGFloat = 8
    /// 滚到底时最后一条消息与输入框顶边之间的呼吸空隙。留白总高 = dock 实测高 + 这个值。
    private static let transcriptBottomGap: CGFloat = 28

    private var slashCatalog: [SlashCommand] {
        SlashCommands.resolved(remoteNames: session.remoteSlashCommandNames)
    }

    private var slashMatches: [SlashCommand] {
        guard let query = SlashCommands.query(from: session.composerText) else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return slashCatalog }
        return slashCatalog.filter {
            $0.name.lowercased().hasPrefix(q) || $0.name.lowercased().contains(q)
        }
    }

    private var showSlashMenu: Bool {
        !slashMatches.isEmpty
    }

    private func confirmSlashCommand() {
        guard slashIndex >= 0, slashIndex < slashMatches.count else { return }
        session.composerText = slashMatches[slashIndex].display + " "
    }

    private func submitComposer() {
        guard canSend else { return }
        let parts = session.composerText.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        if parts.first?.lowercased() == "/model" {
            modelQuery = parts.count == 2 ? String(parts[1]) : ""
            session.composerText = ""
            showModelPicker = true
            return
        }
        if parts.first?.lowercased() == "/effort" {
            session.composerText = ""
            showEffortPicker = true
            return
        }
        Task { await session.sendPrompt(session.composerText) }
    }

    private func moveSlashSelection(_ delta: Int) {
        guard !slashMatches.isEmpty else { return }
        let count = slashMatches.count
        slashIndex = ((slashIndex + delta) % count + count) % count
    }

    private var forkEnabled: Bool {
        guard let id = session.selectedConversationID else { return false }
        return !session.busyConversationIDs.contains(id)
    }

    private var forkBanner: ConversationItem? {
        guard let id = session.selectedConversationID,
              let conv = store.conversation(id: id),
              conv.forkParentID != nil else { return nil }
        return conv
    }

    var body: some View {
        VStack(spacing: 0) {
            if let conv = forkBanner {
                ForkOriginBanner(
                    parentTitle: conv.forkParentID.flatMap { store.conversation(id: $0)?.title },
                    note: conv.forkNote ?? ConversationFork.sharedWorkdirNote,
                    pending: conv.forkPending == true,
                    onOpenParent: { () -> (() -> Void)? in
                        guard let parentID = conv.forkParentID,
                              store.conversation(id: parentID) != nil else { return nil }
                        return { session.selectConversation(id: parentID, store: store) }
                    }()
                )
                .frame(maxWidth: columnMaxWidth, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.trailing, trailingReserve)
            }
            chatBody
        }
    }

    private var chatBody: some View {
        ZStack(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                Group {
                    if !TranscriptRows.containsVisible(session.chatMessages) && session.liveThinking.isEmpty {
                        emptyState
                    } else {
                        transcript
                    }
                }
                // 连接与配置读齐之前盖住消息区。提问面板/输入框不在这层——它们浮在遮罩上，
                // 等待期间只是不能发送，仍看得见。
                if session.isPreparingConversation {
                    PreparingConversationOverlay()
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: session.isPreparingConversation)

            // 整块浮在 chat 上：状态行 + 提问面板 + 输入框。时间线底部留白按实测高度补齐，
            // 滚到底时最后一条才能完整停在 dock 顶边上方，不被输入框盖住。
            // onGeometryChange 首帧可能报 0，不能拿它覆盖初值——留白会被算成只剩呼吸空隙，
            // 最后一条消息就会钻到 dock 底下，看起来像超出了滚动条能滚到的范围。
            floatingDock
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    if height > 1 {
                        floatingDockHeight = height
                    }
                }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { viewportWidth = $0 }
        .sheet(item: $previewImage) { img in
            ImagePreviewSheet(image: img)
        }
        .confirmationDialog(
            "回退文件到这条消息之前？",
            isPresented: Binding(
                get: { rewindFilesTarget != nil },
                set: { if !$0 { rewindFilesTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("回退文件", role: .destructive) {
                guard let target = rewindFilesTarget else { return }
                rewindFilesTarget = nil
                Task { await session.rewindFiles(to: target) }
            }
            Button("取消", role: .cancel) { rewindFilesTarget = nil }
        } message: {
            Text("Agent 在这条消息之后改过的文件会被还原成原内容。聊天记录和模型记忆都不变，会话会自动重连。")
        }
        .confirmationDialog(
            "回到这条消息之前（含对话）？",
            isPresented: Binding(
                get: { rewindConversationTarget != nil },
                set: { if !$0 { rewindConversationTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("回到此处", role: .destructive) {
                guard let target = rewindConversationTarget else { return }
                rewindConversationTarget = nil
                Task { await session.rewindConversation(to: target) }
            }
            Button("取消", role: .cancel) { rewindConversationTarget = nil }
        } message: {
            Text("这条消息之后的对话会从聊天记录中删除，模型也会忘掉它们。此操作不可撤销。文件不会改动——如需还原文件，请另用「回退文件到此处」。")
        }
        .onChange(of: session.composerText) { _, _ in
            if slashIndex >= slashMatches.count {
                slashIndex = 0
            }
        }
        .onChange(of: session.selectedConversationID) { _, _ in
            // Fresh transcript: the old offset is meaningless and must not disarm following.
            follow.stick = true
            follow.lastOffset = 0
            transcriptViewport.reset()
        }
    }

    /// 很宽 / 收起：720 居中。中等：在剩余轨道里居中，轨道窄于 720 时跟着收缩。
    private var columnMaxWidth: CGFloat {
        if trailingReserve <= 0 { return MarkdownBody.maxContentWidth }
        let inner = viewportWidth - trailingReserve - 32
        guard inner > 0 else { return MarkdownBody.maxContentWidth }
        return min(MarkdownBody.maxContentWidth, inner)
    }

    /// The transcript scroller, kept out of `body` so a conversation with no rows can show
    /// `emptyState` on its own: an empty scroll view still reserves scroller space and lets the
    /// pane scroll, which is what drew a scrollbar over the blank pane.
    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 不用 LazyVStack：它给同一批行估出来的内容高度会在 1 倍和 5 倍之间跳，
                // 滚动条滑块跟着缩，贴底判断就收到一串假的 atBottom。长对话改在
                // TranscriptRows 里按视口开窗，内容高度是占位加已量到的行高，不再靠估算。
                VStack(spacing: 0) {
                    // 行树单独比较消息和列宽。本视图订了整个 SessionController，打字、悬停、
                    // 用量、思考流都会让 body 重跑；不相等才重绘历史行。
                    TranscriptRows(
                        messages: session.chatMessages,
                        columnMaxWidth: columnMaxWidth,
                        forkEnabled: forkEnabled,
                        thinkingSource: session.liveThinkingSource,
                        viewport: transcriptViewport,
                        onPreviewImage: { previewImage = $0 },
                        onOpenSubagent: { session.openSubagent(id: $0) },
                        onRewindFiles: { rewindFilesTarget = $0 },
                        onRewindConversation: { rewindConversationTarget = $0 },
                        onForkMessage: { messageID in
                            guard let conversationID = session.selectedConversationID else { return }
                            session.forkConversation(id: conversationID, through: messageID, store: store)
                        },
                        onRefreshRecap: { Task { await session.requestGrokRecap() } }
                    )
                    .equatable()
                    // Follow target at the true content bottom: anchoring to the last row's
                    // bottom stops 16pt short of the padded edge, so the knob never reached max.
                    // 底部留白在滚动内容里：= dock 实测高 + 呼吸空隙。必须算进 contentSize，
                    // 滚动条量程才够把最后一条完整送到输入框上方。dock 是 overlay 不占布局，
                    // 这块留白就是它在时间线下的影子。
                    Color.clear
                        .frame(height: max(floatingDockHeight, 140) + Self.transcriptBottomGap)
                        .id("chat-bottom")
                }
                .reservedChatColumn(trailing: trailingReserve)
            }
            .onScrollGeometryChange(for: ChatScrollMetrics.self) { geo in
                ChatScrollMetrics(
                    offset: geo.contentOffset.y,
                    atBottom: geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 4,
                    contentHeight: geo.contentSize.height,
                    containerHeight: geo.containerSize.height
                )
            } action: { _, metrics in
                // Disarm only on a clear upward drag through history: the rubber-band recoil
                // at the bottom also moves the offset up, but only by a few points.
                let distanceFromBottom = metrics.contentHeight - metrics.containerHeight - metrics.offset
                if metrics.offset < follow.lastOffset - 2, distanceFromBottom > 30 {
                    follow.stick = false
                } else if metrics.offset > follow.lastOffset + 2, metrics.atBottom {
                    follow.stick = true
                }
                follow.lastOffset = metrics.offset
                transcriptViewport.noteScroll(
                    offset: metrics.offset,
                    viewportHeight: metrics.containerHeight,
                    pinToBottom: follow.stick
                )
            }
            .onChange(of: session.chatMessages.last?.id) { _, _ in
                // Sending a message always jumps to it, even from mid-history.
                if session.chatMessages.last?.role == .user {
                    follow.stick = true
                }
                scrollToLatest(proxy)
            }
            // Streaming rewrites the last message in place (same id): text and tool calls
            // grow without a new row appearing, so watching the row id alone always
            // landed a token behind and left the newest content below the fold.
            .onChange(of: session.chatMessages.last?.text) { _, _ in
                scrollToLatest(proxy)
            }
            .onChange(of: session.chatMessages.last?.toolCalls) { _, _ in
                scrollToLatest(proxy)
            }
            .onChange(of: session.liveThinking) { _, _ in
                scrollToLatest(proxy)
            }
            // 页脚出现 / 消失会改掉滚动容器的高度：底边被顶上来，最新内容就落到可视区外，而
            // offset 没变，上面那段跟随逻辑察觉不到。一个只调工具、迟迟不出正文的 turn 里没有
            // 别的事件来带动滚动，只能在这里补一次。
            .onChange(of: session.isAgentBusy) { _, _ in
                scrollToLatest(proxy)
            }
            .onChange(of: !session.pendingPrompts.isEmpty) { _, _ in
                scrollToLatest(proxy)
            }
            // 摘要是一条新消息，上面的行 id / 正文变更已经覆盖了滚动；只补上「生成中」
            // 转圈出现时的那一次。
            .onChange(of: session.recapIsPending) { _, _ in
                scrollToLatest(proxy)
            }
            // dock 长高（附件、多行、斜杠菜单、提问面板、状态行）会把内容总高顶上去，
            // offset 不变就不再贴底。stick 为真时补一次跟随，否则最后一条会被新长出来的
            // dock 压住一截。
            .onChange(of: floatingDockHeight) { _, _ in
                scrollToLatest(proxy)
            }
        }
    }

    /// A fresh conversation has no rows, which left the pane a blank field. Show the KingAgent
    /// mark over a project-scoped greeting instead, centred in the viewport.
    private var emptyState: some View {
        VStack(spacing: 16) {
            if let mascot = Self.mascot {
                Image(nsImage: mascot)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: 92)
            }
            Text(projectName.isEmpty ? "想做点什么？" : "想在 \(projectName) 中做点什么？")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        // 空态问候语原本居中在整块消息区；输入框浮上来后要把中心再抬高 dock 的高度，
        // 免得文案卡在输入框后面。padding 必须在 frame 内侧：放外面会把整块撑出父容器。
        .padding(.bottom, max(floatingDockHeight, 140))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.trailing, trailingReserve)
    }

    /// Loaded once: the bundled mark never changes at runtime.
    private static let mascot: NSImage? = {
        guard let url = AppResources.bundle.url(forResource: "mascot", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    /// Follow the newest content only while the user hasn't scrolled away, by scrolling to the
    /// bottom sentinel past the padding. Instant, not animated: a follow animation gets
    /// overtaken by the next layout change mid-flight and stops short of the bottom.
    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        guard follow.stick else { return }
        proxy.scrollTo("chat-bottom", anchor: .bottom)
    }

    /// 这一轮还没写上结束时刻。忙标志和回合计时必须一起看：只清了 `isAgentBusy`、
    /// `.done` 还没落到消息上时，发送按钮会先灰掉，上面的「已处理」却还在转。
    private var turnStillOpen: Bool {
        guard let index = session.chatMessages.lastIndex(where: { $0.turnStartedAt != nil }) else { return false }
        let message = session.chatMessages[index]
        guard message.turnFinishedAt == nil else { return false }
        // 这轮后面已经有用户消息，说明它是更早的历史，当时没写上结束时刻。
        // 不能因此把发送按钮永远锁成停止。
        return !session.chatMessages[index...].dropFirst().contains { $0.role == .user }
    }

    private var agentRunning: Bool {
        session.isAgentStopping || session.canStopAgent || turnStillOpen
    }

    private var canSend: Bool {
        let hasText = !session.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || !session.composerImages.isEmpty)
            && !agentRunning
            && !session.isPreparingConversation
            && session.status == .connected
    }

    /// 消息列在 ScrollView 里居中，而传统滚动条（鼠标接入时 macOS 用的样式）会占掉滚动
    /// 容器右侧一条宽度；输入框不在滚动容器内，得自己让出同样的宽度，两列中心才重合。
    private var scrollerInset: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            : 0
    }

    /// 浮在聊天底部的输入区：提问面板 + 状态行 + 输入框。整块 overlay 盖在时间线上、不占主布局
    /// 高度（内容可以从底下滚过）；时间线底部留白按实测高度补齐，滚到底最后一条才完整可见。
    private var floatingDock: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 提问面板的 ideal height 是问题全文加全部选项，塞进主 VStack 会把窗口撑出屏幕。
            // 跟输入框一起浮着即可：overlay 不参与父视图的理想尺寸。
            if let prompt = session.pendingPrompts.first {
                Group {
                    switch prompt {
                    case .question(let ask):
                        AskQuestionPanel(
                            ask: ask,
                            onAnswer: { session.answerAsk($0) },
                            onSkip: { session.skipAsk() }
                        )
                    case .approval(let approval):
                        ToolApprovalPanel(approval: approval) { option in
                            session.answerApproval(id: approval.id, option: option)
                        }
                        .id(approval.id)
                    }
                }
                .frame(maxWidth: columnMaxWidth)
                .frame(maxHeight: Self.askPanelMaxHeight)
                .padding(.horizontal, 16)
                .padding(.trailing, scrollerInset)
                .padding(.bottom, Self.askPanelBottomPadding)
                .reservedChatColumn(trailing: trailingReserve)
            }

            // 准备期间消息区整个被 PreparingConversationOverlay 盖住，输入框上方不再重复一行
            // 同样的文案；等待优先于「Agent 运行中」——切回一段正在跑后台回合的对话时，连接和
            // 持久会话都还没恢复，这时候报「正在跑」是假的。
            // 思考不在这一层：透明字会盖住时间线上的回答。进行中的思考在回合的「已处理」下面。
            if agentRunning {
                AgentRunningView()
                    .padding(.bottom, 8)
                    .frame(maxWidth: columnMaxWidth, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.trailing, scrollerInset)
                    .reservedChatColumn(trailing: trailingReserve)
            }
            if !agentRunning, session.recapIsPending {
                // 摘要是主动要来的，正文回来前没有任何东西长在时间线上；不给个提示，用户
                // 点了刷新会以为按钮坏了。摘要只在 grok 对话出现，所以这里不需要再判 Agent。
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("正在生成摘要…")
                        .font(.callout)
                }
                .foregroundStyle(.tertiary)
                .padding(.bottom, 8)
                .frame(maxWidth: columnMaxWidth, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.trailing, scrollerInset)
                .reservedChatColumn(trailing: trailingReserve)
            }

            composer
        }
        // 不整行垫白：全宽不透明底会盖到右侧滚动条。遮罩只留在输入框列（见 composer 背景）。
        .frame(maxWidth: .infinity, alignment: .bottom)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showSlashMenu {
                SlashCommandMenu(
                    commands: slashMatches,
                    selectedIndex: slashIndex,
                    onSelect: { cmd in
                        session.composerText = cmd.display + " "
                    }
                )
                .padding(.top, 8)
                .padding(.bottom, 4)
            }

            VStack(alignment: .leading, spacing: 0) {
                if !session.composerImages.isEmpty {
                    ComposerImageStrip(
                        images: session.composerImages,
                        onRemove: { session.removeComposerImage(id: $0) },
                        onPreview: { previewImage = $0 }
                    )
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                }

                ComposerEditor(
                    text: $session.composerText,
                    isEditable: true,
                    onSubmit: {
                        submitComposer()
                    },
                    canSubmit: { canSend },
                    onPasteImages: { session.addComposerImages($0) },
                    onContentHeightChange: { composerEditorHeight = $0 },
                    isSlashMenuOpen: { showSlashMenu },
                    onSlashMoveUp: { moveSlashSelection(-1) },
                    onSlashMoveDown: { moveSlashSelection(1) },
                    onSlashConfirm: { confirmSlashCommand() },
                    onSlashCancel: { session.composerText = "" },
                    focusNonce: focusComposerNonce
                )
                .font(.body)
                // 空框只占一行的高度，随文字长到 120pt 为止；附件条在框内另占高度。
                .frame(height: min(max(composerEditorHeight, 48), 120))
                .padding(.horizontal, 10)
                .padding(.top, 6)

                HStack(spacing: 10) {
                    Menu {
                        Button("从剪贴板粘贴图片") {
                            let images = ImagePasteSupport.images(from: NSPasteboard.general)
                            if images.isEmpty {
                                NSSound.beep()
                            } else {
                                session.addComposerImages(images)
                            }
                        }
                        Button("选择本地图片文件") {
                            chooseImageFiles()
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16))
                            // 尺寸和命中形状必须留在 label 里：Menu 的控件只覆盖 label，
                            // 画在外层的话 hover 圈比可点区域大，只有正落在图标上才弹出。
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .help("添加图片")
                    .fixedSize()
                    .composerCircleHover()

                    Spacer(minLength: 0)

                    if let usage = session.contextUsage {
                        ContextUsageRing(usage: usage)
                    }

                    chatModelButton
                    thinkingEffortButton
                    permissionButton
                    sendButton
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .padding(.all, 4)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.primary.opacity(0.1))
            )
            .padding(.bottom, 16)
        }
        // 与消息列同宽：正文列被 ScrollView 居中，这里也必须居中，否则两者左右错开。
        .frame(maxWidth: columnMaxWidth, alignment: .leading)
        // 遮罩只铺输入框这一列：透明 → 窗口底色。全宽白底会盖住滚动条；这里让正文
        // 在卡片上方溶进背景，列外（含滚动条轨道）仍露出时间线。
        .background {
            LinearGradient(
                colors: [.clear, Color(nsColor: .windowBackgroundColor)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        }
        .padding(.horizontal, 16)
        .padding(.trailing, scrollerInset)
        .reservedChatColumn(trailing: trailingReserve)
    }

    private var chatModelButton: some View {
        Button {
            modelQuery = ""
            showModelPicker.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(session.chatModelNeedsSelection ? "请重新选择模型" : session.chatModelID ?? "默认模型")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .frame(maxWidth: 230, minHeight: 28)
        }
        .buttonStyle(.borderless)
        .fixedSize(horizontal: true, vertical: false)
        .help("切换此对话的模型")
        .disabled(agentRunning || session.isPreparingConversation)
        .popover(isPresented: $showModelPicker, arrowEdge: .bottom) {
            if let conversationID = session.selectedConversationID {
                ChatModelPicker(
                    ssh: session.ssh, workdir: session.remotePath, agent: session.chatAgentKind,
                    selection: session.chatModelID, needsSelection: session.chatModelNeedsSelection, query: $modelQuery
                ) { id in
                    session.selectChatModel(id, for: conversationID)
                    showModelPicker = false
                }
                .id(conversationID)
            }
        }
        .onChange(of: session.selectedConversationID) { _, _ in showModelPicker = false }
    }

    private var thinkingEffortButton: some View {
        Button {
            showEffortPicker.toggle()
        } label: {
            Label(session.chatThinkingEffort?.title ?? "思考强度", systemImage: "slider.horizontal.3")
                .font(.callout)
                .padding(.horizontal, 6)
                .frame(minHeight: 28)
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help("设置此对话的思考强度")
        .accessibilityLabel("思考强度")
        .accessibilityValue(session.chatThinkingEffort?.title ?? "默认")
        .disabled(agentRunning || session.isPreparingConversation || session.chatModelNeedsSelection)
        .popover(isPresented: $showEffortPicker, arrowEdge: .bottom) {
            if let conversationID = session.selectedConversationID {
                ChatEffortPicker(
                    ssh: session.ssh, workdir: session.remotePath, agent: session.chatAgentKind,
                    modelID: session.chatModelID, selection: session.chatThinkingEffort
                ) { effort in
                    session.selectThinkingEffort(effort, for: conversationID)
                    showEffortPicker = false
                }
                .id(conversationID)
            }
        }
        .onChange(of: session.selectedConversationID) { _, _ in showEffortPicker = false }
    }

    private var permissionButton: some View {
        Button {
            showPermissionPicker.toggle()
        } label: {
            Label(session.chatPermissionMode.title, systemImage: "shield")
                .font(.callout)
                .padding(.horizontal, 6)
                .frame(minHeight: 28)
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help("设置此对话的权限，下轮生效")
        .accessibilityLabel("权限")
        .accessibilityValue(session.chatPermissionMode.title)
        .disabled(session.selectedConversationID == nil)
        .popover(isPresented: $showPermissionPicker, arrowEdge: .bottom) {
            if let conversationID = session.selectedConversationID {
                ChatPermissionPicker(
                    agent: session.chatAgentKind, selection: session.chatPermissionMode
                ) { mode in
                    session.selectPermissionMode(mode, for: conversationID)
                    showPermissionPicker = false
                }
                .id(conversationID)
            }
        }
        .onChange(of: session.selectedConversationID) { _, _ in showPermissionPicker = false }
    }

    private func chooseImageFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.png, .jpeg, .gif, .heic, .tiff, .webP, .bmp]
        panel.message = "选择要发送给 Agent 的图片"
        guard panel.runModal() == .OK else { return }
        let images = panel.urls.compactMap { ImagePasteSupport.makeAttached(fromFileAt: $0) }
        if images.isEmpty {
            NSSound.beep()
            return
        }
        session.addComposerImages(images)
    }

    private var sendButton: some View {
        Group {
            if agentRunning {
                Button {
                    Task { await session.stopAgent() }
                } label: {
                    if session.isAgentStopping {
                        ProgressView().controlSize(.small).frame(width: 28, height: 28)
                    } else {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.red)
                    }
                }
                .buttonStyle(.plain)
                .disabled(session.isAgentStopping)
                .help(session.isAgentStopping ? "正在停止 Agent…" : "停止 Agent")
            } else {
                Button {
                    submitComposer()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("发送（Enter）")
            }
        }
    }
}

private struct ChatModelPicker: View {
    let ssh: SSHClient?
    let workdir: String
    let agent: AgentKind
    let selection: String?
    let needsSelection: Bool
    @Binding var query: String
    let choose: (String?) -> Void

    @State private var models: [AgentModelCatalog.Model] = []
    @State private var isLoading = true
    @State private var error: String?

    private var modelID: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var matches: [AgentModelCatalog.Model] {
        guard !modelID.isEmpty else { return models }
        return models.filter {
            $0.id.localizedCaseInsensitiveContains(modelID) || $0.title.localizedCaseInsensitiveContains(modelID)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("搜索模型或输入模型 ID", text: $query)
                .textFieldStyle(.roundedBorder)

            if needsSelection {
                Text("旧模型 ID 无法自动迁移，请重新选择。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            row("使用默认模型", id: nil)
            if AgentKind.isValidModelID(modelID), !models.contains(where: { $0.id == modelID }),
               !(agent == .claude && modelID == "default") {
                row("使用自定义模型", id: modelID)
            }
            Divider()
            Group {
                if isLoading {
                    ProgressView("正在加载模型…")
                        .controlSize(.small)
                } else if let error {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else if matches.isEmpty {
                    Text(models.isEmpty ? "暂无可选模型" : "没有匹配的模型")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(matches) { model in row(model.title, id: model.id) }
                        }
                    }
                }
            }
            .frame(height: 310, alignment: .topLeading)
        }
        .padding(12)
        .frame(width: 350, alignment: .leading)
        .task {
            defer { isLoading = false }
            guard let ssh else {
                error = "请先连接远端主机"
                return
            }
            do {
                models = try await AgentModelCatalog(ssh: ssh, workdir: workdir).models(for: agent)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func row(_ title: String, id: String?) -> some View {
        Button {
            choose(id)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let id, title != id {
                        Text(id)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer()
                if !needsSelection && selection == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ChatPermissionPicker: View {
    let agent: AgentKind
    let selection: AgentPermissionMode
    let choose: (AgentPermissionMode) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("权限").font(.headline)
            ForEach(AgentPermissionMode.allCases, id: \.self) { mode in
                Button {
                    choose(mode)
                } label: {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title).font(.body)
                            Text(mode.explanation)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if selection == mode {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == mode ? .isSelected : [])
            }
            Divider()
            Text(agent == .codex
                 ? "下轮生效。已有权限内的操作可直接执行。Codex 自动审核可直接拒绝操作。"
                 : "下轮生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
    }
}

private struct ChatEffortPicker: View {
    let ssh: SSHClient?
    let workdir: String
    let agent: AgentKind
    let modelID: String?
    let selection: ThinkingEffort?
    let choose: (ThinkingEffort?) -> Void

    @State private var efforts: [ThinkingEffort]?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("使用默认强度", effort: nil)
            Divider()
            Group {
                if let efforts {
                    if efforts.isEmpty {
                        Text("此模型没有可选档位")
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(spacing: 3) {
                                ForEach(efforts, id: \.self) { effort in row(effort.title, effort: effort) }
                            }
                        }
                    }
                } else {
                    ProgressView("正在读取思考档位…")
                        .controlSize(.small)
                }
            }
            .frame(height: 222, alignment: .topLeading)
        }
        .padding(12)
        .frame(width: 245, alignment: .leading)
        .task {
            if let ssh {
                efforts = await AgentModelCatalog(ssh: ssh, workdir: workdir).thinkingEfforts(for: agent, modelID: modelID)
            } else {
                efforts = []
            }
        }
    }

    private func row(_ title: String, effort: ThinkingEffort?) -> some View {
        Button {
            choose(effort)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if selection == effort {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 时间线上的行。只在消息内容或列宽变化时重绘，把打字、悬停、用量、思考流挡在外面。
/// 进行中的思考行自己订 `thinkingSource`，所以这里的判等不必带上思考正文。
/// 闭包不参与相等判断：它们每次都是新的，但捕获的是同一个 session 和 State。
private struct TranscriptRows: View, Equatable {
    let messages: [ChatMessage]
    let columnMaxWidth: CGFloat
    let forkEnabled: Bool
    /// 不参与相等判断。同一个对象，思考片段只让进行中的那一行重绘。
    var thinkingSource: LiveThinkingSource
    /// 不参与相等判断。滚动只推动这个对象，历史行不会因为滚轮重绘。
    var viewport: TranscriptViewport
    let onPreviewImage: (AttachedImage) -> Void
    let onOpenSubagent: (UUID) -> Void
    let onRewindFiles: (UUID) -> Void
    let onRewindConversation: (UUID) -> Void
    let onForkMessage: (UUID) -> Void
    let onRefreshRecap: () -> Void

    nonisolated static func == (lhs: TranscriptRows, rhs: TranscriptRows) -> Bool {
        lhs.columnMaxWidth == rhs.columnMaxWidth
            && lhs.forkEnabled == rhs.forkEnabled
            && lhs.messages == rhs.messages
    }

    static func containsVisible(_ messages: [ChatMessage]) -> Bool {
        messages.contains { message in
            message.role != .system || message.isError || message.isTip || message.isNotice == true
        }
    }

    var body: some View {
        WindowedRows(
            rows: chatRows,
            columnMaxWidth: columnMaxWidth,
            latestRecapID: latestRecapID,
            thinkingSource: thinkingSource,
            viewport: viewport,
            onPreviewImage: onPreviewImage,
            onOpenSubagent: onOpenSubagent,
            onRewindFiles: onRewindFiles,
            onRewindConversation: onRewindConversation,
            onForkMessage: onForkMessage,
            forkEnabled: forkEnabled,
            onRefreshRecap: onRefreshRecap
        )
    }

    private var visibleMessages: [ChatMessage] {
        messages.filter { message in
            message.role != .system || message.isError || message.isTip || message.isNotice == true
        }
    }

    private enum ChatRow: Identifiable {
        case message(ChatMessage)
        case agentTurn(id: UUID, messages: [ChatMessage])
        /// 一份会话摘要。独立一类，不和 Agent 回合合并——正文不同、展开状态也各归各的。
        case recap(ChatMessage)

        var id: UUID {
            switch self {
            case .message(let m): return m.id
            case .agentTurn(let id, _): return id
            case .recap(let m): return m.id
            }
        }
    }

    /// Merge consecutive Agent/tool messages into one turn bubble so tools stay in one process.
    private var chatRows: [ChatRow] {
        let visible = visibleMessages
        var rows: [ChatRow] = []
        var turn: [ChatMessage] = []

        func flushTurn() {
            // The turn's id must stay put while messages are appended to it; using the last
            // message re-identified the row on every append and rebuilt the whole bubble.
            guard let first = turn.first else { return }
            rows.append(.agentTurn(id: first.id, messages: turn))
            turn = []
        }

        /// 下一条用户消息之前还有没有本轮的 Agent 内容。
        ///
        /// 回合结束时 `turnFinishedAt` 已经写在前半段上。只看「还在跑」的话，夹在
        /// 「我先查一下」和结案陈词之间的 notice 会被当成边界：前半句单独成段，
        /// 工具和结案陈词落到一个没有起点的气泡里，过程区展开入口就没了。
        func agentContentFollows(_ index: Int) -> Bool {
            var next = index + 1
            while next < visible.count {
                let message = visible[next]
                if message.isRecap == true { return false }
                if message.isTip || message.isNotice == true {
                    next += 1
                    continue
                }
                if message.role == .assistant || message.role == .tool || message.subagent != nil {
                    return true
                }
                return false
            }
            return false
        }

        for (index, message) in visible.enumerated() {
            if message.isRecap == true {
                flushTurn()
                rows.append(.recap(message))
                continue
            }
            // A subagent card belongs to the turn that spawned it: splitting there would
            // repeat the "Agent" header around every card.
            //
            // 还在跑，或者这条提示后面还有本轮的 Agent 内容，都收进当前回合。
            // 跑完之后、后面不再有 Agent 内容的状态胶囊（推送结果等）仍然是独立行。
            if message.isTip || message.isNotice == true {
                let running = turn.contains { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }
                if !turn.isEmpty && (running || agentContentFollows(index)) {
                    turn.append(message)
                } else {
                    flushTurn()
                    rows.append(.message(message))
                }
                continue
            }
            if message.role == .assistant || message.role == .tool || message.subagent != nil {
                turn.append(message)
            } else {
                flushTurn()
                rows.append(.message(message))
            }
        }
        flushTurn()
        return rows
    }

    /// 时间线上最后一条摘要。`session.recap` 的快照可能来自老 `tree.json`、并不在消息里，
    /// 所以判据取消息本身，而不是「和 `session.recap` 的正文相等」。
    private var latestRecapID: UUID? {
        messages.last(where: { $0.isRecap == true })?.id
    }

    /// 短对话整页都建出来。超过这个行数就只建视口上下各一屏，其余用已经量到（或估出来）的高度占位。
    private static let fullRenderRowLimit = 18

    /// 视口上下多留出的行。这些行已经在树上，但代码块要等真正进入视口才做高亮。
    private struct WindowedRows: View {
        let rows: [ChatRow]
        let columnMaxWidth: CGFloat
        let latestRecapID: UUID?
        var thinkingSource: LiveThinkingSource
        @ObservedObject var viewport: TranscriptViewport
        let onPreviewImage: (AttachedImage) -> Void
        let onOpenSubagent: (UUID) -> Void
        let onRewindFiles: (UUID) -> Void
        let onRewindConversation: (UUID) -> Void
        let onForkMessage: (UUID) -> Void
        let forkEnabled: Bool
        let onRefreshRecap: () -> Void

        private static let rowSpacing: CGFloat = 24

        var body: some View {
            let slice = makeSlice()
            VStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .frame(height: slice.prefix)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(slice.visible) { row in
                        rowView(row)
                            .id(row.id)
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.height
                            } action: { height in
                                viewport.remember(height, for: row.id)
                            }
                    }
                }
                Color.clear
                    .frame(height: slice.suffix)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: columnMaxWidth, alignment: .leading)
            .padding(16)
        }

        private func makeSlice() -> (prefix: CGFloat, visible: [ChatRow], suffix: CGFloat) {
            guard !rows.isEmpty else { return (0, [], 0) }
            var placed: [(row: ChatRow, top: CGFloat, bottom: CGFloat)] = []
            placed.reserveCapacity(rows.count)
            var y: CGFloat = 0
            for (index, row) in rows.enumerated() {
                if index > 0 { y += Self.rowSpacing }
                let rowHeight = height(for: row)
                placed.append((row, y, y + rowHeight))
                y += rowHeight
            }
            let total = y
            let bounds = windowBounds(total: total)
            let visible = placed.compactMap { item -> ChatRow? in
                item.bottom > bounds.top && item.top < bounds.bottom ? item.row : nil
            }
            guard let first = visible.first, let last = visible.last,
                  let firstTop = placed.first(where: { $0.row.id == first.id })?.top,
                  let lastBottom = placed.first(where: { $0.row.id == last.id })?.bottom
            else {
                return (0, rows, 0)
            }
            return (firstTop, visible, total - lastBottom)
        }

        private func windowBounds(total: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
            if rows.count <= TranscriptRows.fullRenderRowLimit {
                return (-1, total + 1)
            }
            let viewHeight = max(viewport.viewportHeight, 640)
            let buffer = viewHeight
            var top = viewport.offset - buffer
            var bottom = viewport.offset + viewHeight + buffer
            if viewport.pinToBottom {
                let nearBottom = viewport.offset + viewHeight >= total - 80
                let notScrolled = viewport.offset < 2 && total > viewHeight + 80
                if nearBottom || notScrolled {
                    top = total - viewHeight - buffer
                    bottom = total + 1
                }
            }
            return (top, bottom)
        }

        private func height(for row: ChatRow) -> CGFloat {
            if let measured = viewport.heights[row.id] { return measured }
            return Self.estimate(row)
        }

        /// 略估高一点：行第一次真正排版时变矮，上面的占位收缩，阅读位置不容易被往下顶。
        private static func estimate(_ row: ChatRow) -> CGFloat {
            switch row {
            case .message(let message):
                return estimateBlock(message) + 28
            case .agentTurn(_, let messages):
                let running = messages.contains { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }
                let legacy = messages.allSatisfy { $0.turnStartedAt == nil }
                if running || legacy {
                    let base = messages.reduce(CGFloat(24)) { partial, message in
                        partial + estimateBlock(message) + 12
                    }
                    // 进行中多一行收起的「思考中…」。按正文字数估会把还没展开的思考算得太高。
                    return running ? base + 32 : base
                }
                let conclusion = messages.last(where: { !$0.text.isEmpty })?.text ?? ""
                return 40 + estimateText(conclusion)
            case .recap(let message):
                return min(240, 72 + estimateText(message.text) * 0.35)
            }
        }

        private static func estimateBlock(_ message: ChatMessage) -> CGFloat {
            var height = estimateText(message.text)
            if !message.toolCalls.isEmpty { height += 36 }
            if !message.images.isEmpty || message.imagePlaceholderCount > 0 { height += 72 }
            return max(height, 24)
        }

        private static func estimateText(_ text: String) -> CGFloat {
            guard !text.isEmpty else { return 0 }
            let explicitLines = text.reduce(1) { count, character in
                count + (character == "\n" ? 1 : 0)
            }
            let wrappedLines = (text.count + 35) / 36
            return CGFloat(max(explicitLines, wrappedLines)) * 26
        }

        @ViewBuilder
        private func rowView(_ row: ChatRow) -> some View {
            switch row {
            case .message(let message):
                MessageBubble(
                    message: message,
                    onPreviewImage: onPreviewImage,
                    // uuid 本身就只在本应用对 claude 发出的用户消息上才有，所以它是唯一的判据。
                    onRewindFiles: message.claudeUserMessageID != nil
                        ? { onRewindFiles(message.id) }
                        : nil,
                    // 锚点缺失说明这是最早的一轮，前面没有可截断的位置。
                    onRewindConversation: message.claudeRewindAnchor != nil
                        ? { onRewindConversation(message.id) }
                        : nil,
                    onFork: { onForkMessage(message.id) },
                    forkEnabled: forkEnabled
                )
                .equatable()
            case .agentTurn(_, let messages):
                // 只有还在跑的回合接思考流。定稿之后的回合不拿这个对象，避免结束后又冒出来。
                let running = messages.contains { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }
                AgentTurnBubble(
                    messages: messages,
                    thinkingSource: running ? thinkingSource : nil,
                    onPreviewImage: onPreviewImage,
                    onOpenSubagent: onOpenSubagent,
                    onFork: messages.last.map { id in { onForkMessage(id.id) } },
                    forkEnabled: forkEnabled
                )
                .equatable()
            case .recap(let message):
                RecapPanel(
                    recap: message.text,
                    updatedAt: message.recapUpdatedAt,
                    // 最新那一份展开，被它顶下来的默认收缩。右侧刷新按钮只属于最新的一份。
                    isLatest: message.id == latestRecapID,
                    onRefresh: onRefreshRecap
                )
                .equatable()
                .contextMenu {
                    Button("从此处分叉") { onForkMessage(message.id) }
                        .disabled(!forkEnabled)
                }
            }
        }
    }
}

/// 打开对话后「正在连接 / 读取配置」的提示：盖住消息区的整块遮罩。它由
/// `session.isPreparingConversation` 驱动，也是这段时间里唯一的提示。
///
/// 盖住消息区的那层。窗口底色本来就是近白，大面积的 `material`（尤以 `.ultraThinMaterial`
/// 为甚）会糊出一层偏灰的乳白，看着像渲染坏了而不是有意的遮蔽。这里改用「不透明底色直接
/// 压过去」：同一层里跟整个窗口共用 `windowBackgroundColor`，连接完成后揭开就是下面原本
/// 的背景；想确认对话没点错的话，顶栏的标题和侧栏的高亮行都还在。
///
/// `columnMaxWidth` 之类由调用方决定，这里只管铺满可用范围。
private struct PreparingConversationOverlay: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color(nsColor: .windowBackgroundColor))
            VStack(spacing: 12) {
                ThinkingRobotView(size: 64)
                Text("正在准备会话")
                    .font(.headline)
                Text("连接主机并准备 Agent，完成后即可发送")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 遮罩要挡住点击：不加的话底下的消息仍能选中、提问面板仍能点到。
        .contentShape(Rectangle())
        .onTapGesture {}
        .accessibilityElement(children: .combine)
        .accessibilityLabel("正在准备会话")
    }
}

/// Context-window fill for the live conversation; hovering reveals the exact numbers.
/// A projected fill is drawn dashed and faint until the CLI reports a real figure.
private struct ContextUsageRing: View {
    let usage: ContextUsage
    @State private var showDetail = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.12), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: usage.fraction)
                .stroke(
                    Color.primary.opacity(usage.isEstimate ? 0.3 : 0.6),
                    style: StrokeStyle(
                        lineWidth: 2.5,
                        lineCap: .round,
                        dash: usage.isEstimate ? [2, 2] : []
                    )
                )
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 16, height: 16)
        .contentShape(Circle())
        .onHover { showDetail = $0 }
        .popover(isPresented: $showDetail, arrowEdge: .bottom) {
            ContextUsageDetail(usage: usage)
        }
    }
}

private struct ContextUsageDetail: View {
    let usage: ContextUsage

    var body: some View {
        VStack(spacing: 4) {
            Text("上下文用量")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("\(usage.usedPercentLabel)%已用(剩余\(usage.remainingPercentLabel)%)")
                .font(.system(.callout, design: .monospaced))
            Text("已用\(usage.usedTokensLabel),共\(usage.totalTokensLabel)")
                .font(.system(.callout, design: .monospaced))
            if usage.isEstimate {
                Text("估算中，等待下一次上报校准")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .fixedSize()
    }
}

struct SlashCommandMenu: View {
    let commands: [SlashCommand]
    let selectedIndex: Int
    let onSelect: (SlashCommand) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("命令")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 4)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                            SlashCommandRow(command: command, isSelected: index == selectedIndex)
                                .id(command.id)
                                .contentShape(Rectangle())
                                .onTapGesture { onSelect(command) }
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 300)
                .onChange(of: selectedIndex) { _, index in
                    guard index >= 0, index < commands.count else { return }
                    proxy.scrollTo(commands[index].id, anchor: .center)
                }
            }
        }
        .frame(minWidth: 440, maxWidth: 640, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.12))
        )
        .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
    }
}

private struct SlashCommandRow: View {
    let command: SlashCommand
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text(command.display)
                .font(.system(.callout, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.08)))

            if !command.summary.isEmpty {
                Text(command.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Text(command.category.label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.secondary.opacity(0.12)))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.primary.opacity(0.10) : Color.clear)
        )
    }
}

/// 消息下方那行「复制 + 时间」。用户消息与 Agent 结案陈词共用，差别只在顺序：
/// 用户消息是「时间 复制 （铅笔）」，结案陈词是「复制 时间」。
///
/// 自己不管显隐——两边的 hover 区间不一样（用户消息悬停整条，结案陈词悬停整个回合），
/// 由调用方用 `.opacity` 控制。这里保持无状态，谁都能复用。
struct MessageActionRow: View {
    let text: String
    /// 显示的时刻；nil 表示不可知（老会话缺计时字段），这时只画复制按钮。
    let date: Date?
    /// 时间画在图标之前（用户消息）还是之后（结案陈词）。
    var timeFirst: Bool = true
    /// 两种回退各自能用与否：文件靠快照 uuid，对话靠截断锚点。能用的才列进菜单。
    var onRewindFiles: (() -> Void)? = nil
    var onRewindConversation: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 4) {
            if timeFirst { timeLabel }
            copyButton
            rewindMenu
            if !timeFirst { timeLabel }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// 一个入口、两条去向。两种回退后果差别很大（文件可重来、对话不可逆），所以不合并成一个
    /// 动作，而是让用户点进来选——选完各自再走一遍自己的确认框。
    @ViewBuilder
    private var rewindMenu: some View {
        if onRewindFiles != nil || onRewindConversation != nil {
            Menu {
                if let onRewindFiles {
                    Button("回退文件到此处", action: onRewindFiles)
                }
                if let onRewindConversation {
                    Button("回到此处（含对话）", action: onRewindConversation)
                }
            } label: {
                // Menu 的 label 不继承外层 `foregroundStyle`，而 `.borderlessButton` 又会把
                // 图标强制成标签黑，和旁边靠行样式变灰的拷贝按钮深浅不一。`.button` +
                // `.plain` 才认 label 上的着色，两个图标并排才是同一个灰。
                Image(systemName: "arrow.uturn.backward")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .messageIconHover()
            .help("回退到这条消息之前")
        }
    }

    @ViewBuilder
    private var timeLabel: some View {
        if let label = Self.timeLabel(date) {
            Text(label)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 2)
        }
    }

    private var copyButton: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Image(systemName: "doc.on.doc")
        }
        .buttonStyle(.plain)
        .messageIconHover()
        .help("拷贝消息")
    }

    /// `9月20日 15:41`。时刻未知时返回 nil，整块不画，免得显示一个假的时间。
    ///
    /// 用 `DateFormatter` 而不是 `Date.FormatStyle`：后者的 `.locale(zh_CN)` 在这里不生效，
    /// 出来的是 `9/20 16:02`，和中文界面对不上。
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    private static func timeLabel(_ date: Date?) -> String? {
        guard let date else { return nil }
        return timeFormatter.string(from: date)
    }
}

struct MessageBubble: View, Equatable {
    let message: ChatMessage
    var onPreviewImage: ((AttachedImage) -> Void)? = nil
    var onOpenSubagent: ((UUID) -> Void)? = nil
    /// 非 nil 时才提供「回退文件到此处」——只有 claude 且本应用发出的用户消息能被回退。
    var onRewindFiles: (() -> Void)? = nil
    /// 非 nil 时才提供「回到此处（含对话）」。与文件回退分开，因为它不可逆。
    var onRewindConversation: (() -> Void)? = nil
    /// 右键「从此处分叉」。nil 表示这条气泡不提供分叉。
    var onFork: (() -> Void)? = nil
    var forkEnabled: Bool = true
    /// 鼠标是否悬停在这条用户消息上。悬停才显示时间与按钮（见 `userFooter`）。
    @State private var isHovered = false

    /// 闭包每次都是新的，不参与比较，否则历史行会跟着整页刷新重绘。
    nonisolated static func == (lhs: MessageBubble, rhs: MessageBubble) -> Bool {
        lhs.message == rhs.message && lhs.forkEnabled == rhs.forkEnabled
    }

    var body: some View {
        messageBody
            .contextMenu {
                Button("从此处分叉") { onFork?() }
                    .disabled(!forkEnabled || onFork == nil)
            }
    }

    @ViewBuilder
    private var messageBody: some View {
        if let card = message.subagent {
            SubagentCardView(card: card) { onOpenSubagent?(card.runID) }
        } else if message.isTip || message.isNotice == true {
            CenteredTipView(message: message)
        } else {
            let isUser = message.role == .user
            HStack(alignment: .top, spacing: 10) {
                if isUser {
                    // 用户消息右对齐、不带头像与角色标签。
                    Spacer(minLength: 0)
                } else {
                    avatar
                }

                VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
                    if !isUser {
                        Text(roleTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !message.images.isEmpty {
                        MessageImageStrip(images: message.images, onPreview: onPreviewImage)
                    } else if message.imagePlaceholderCount > 0 {
                        Label("\(message.imagePlaceholderCount) 张图片（未随会话持久化）", systemImage: "photo")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
                    }

                    if !message.text.isEmpty {
                        Group {
                            if message.role == .assistant {
                                MarkdownBody(source: message.text, tint: message.isError ? .red : nil)
                            } else {
                                Text(message.text)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(bubbleBackground))
                        .foregroundStyle(message.isError ? Color.red : Color.primary)
                        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
                    }

                    if !message.toolCalls.isEmpty {
                        ToolBatchCard(tools: message.toolCalls)
                    }

                    if isUser {
                        userFooter
                    }
                }
            }
            // 悬停检测挂在整条消息上：只挂在那一行图标上的话，鼠标得精准落在图标上才显形。
            .onHover { if isUser { isHovered = $0 } }
            // opacity 为 0 的视图默认不参与命中测试，鼠标移到那一行的占位区时事件会穿过去，
            // hover 就断在气泡底部。这块可命中的形状把整条消息（含 footer 占位）都圈进来。
            .contentShape(Rectangle())
        }
    }

    /// 用户消息下方的一行：时间 + 拷贝 + （仅最后一条）重新编辑。
    /// 加号里的按钮是图标——消息本身已经很长，文字标签会把这一行撑得比气泡还宽。
    ///
    /// 整行只在鼠标悬停时显形，平时留空占位：每条消息都挂一行时间会很吵，但直接不画
    /// 又会让悬停时消息跳一下，所以用透明度切换而不是插入/移除。
    private var userFooter: some View {
        MessageActionRow(
            text: message.text,
            date: message.createdAt,
            onRewindFiles: onRewindFiles,
            onRewindConversation: onRewindConversation
        )
        .padding(.trailing, 2)
        .opacity(isHovered ? 1 : 0)
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }

    private var roleTitle: String {
        switch message.role {
        case .user: return "你"
        case .assistant: return "Agent"
        case .system: return "系统"
        case .tool: return "工具"
        case .subagent: return "子代理"
        }
    }

    private var avatar: some View {
        Image(systemName: iconName)
            .font(.system(size: 14, weight: .semibold))
            .frame(width: 28, height: 28)
            .background(Circle().fill(iconColor.opacity(0.15)))
            .foregroundStyle(iconColor)
    }

    private var iconName: String {
        switch message.role {
        case .user: return "person.fill"
        case .assistant: return "sparkles"
        case .system: return "info.circle"
        case .tool: return "wrench.and.screwdriver"
        case .subagent: return "circle.hexagongrid.fill"
        }
    }

    private var iconColor: Color {
        switch message.role {
        case .user: return .blue
        case .assistant: return .purple
        case .system: return .secondary
        case .tool: return .orange
        case .subagent: return .teal
        }
    }

    private var bubbleBackground: Color {
        switch message.role {
        case .user: return Color.accentColor.opacity(0.12)
        case .system: return Color.secondary.opacity(0.08)
        default: return Color.primary.opacity(0.04)
        }
    }
}

/// Centered status pill for compact progress / success / failure.
struct CenteredTipView: View {
    let message: ChatMessage

    private var isNotice: Bool { message.isNotice == true }

    private var tint: Color {
        message.isError ? Color.orange : Color.secondary
    }

    private var isProgress: Bool {
        !message.isError && !isNotice && message.text.contains("正在")
    }

    var body: some View {
        HStack {
            Spacer(minLength: 32)
            HStack(spacing: 6) {
                if isProgress {
                    SpinningIcon()
                } else {
                    let icon: String = isNotice
                        ? "info.circle"
                        : (message.isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    Image(systemName: icon)
                }
                Text(message.text)
                    .textSelection(.enabled)
            }
            .font(.callout)
            .foregroundStyle(tint)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(tint.opacity(isNotice ? 0.08 : 0.12)))
            Spacer(minLength: 32)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct SpinningIcon: View {
    @State private var spin = false

    var body: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .rotationEffect(.degrees(spin ? 360 : 0))
            .task {
                // Start after the first frame; a repeatForever animation attached during
                // the initial render is sometimes dropped by SwiftUI.
                try? await Task.sleep(nanoseconds: 16_000_000)
                withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) {
                    spin = true
                }
            }
    }
}

/// One Agent turn: consecutive assistant/tool messages rendered in order inside a single bubble.
struct AgentTurnBubble: View, Equatable {
    let messages: [ChatMessage]
    /// 只在这一轮还在跑时非空。思考正文不进 `messages` 的判等，避免每个片段重绘历史。
    var thinkingSource: LiveThinkingSource? = nil
    var onPreviewImage: ((AttachedImage) -> Void)? = nil
    var onOpenSubagent: ((UUID) -> Void)? = nil
    var onFork: (() -> Void)? = nil
    var forkEnabled: Bool = true

    /// 折叠区（工具卡、思考、中途正文）展开与否。处理中默认展开——用户要看着它干活；
    /// 一轮结束后自动收起，只把结案陈词留在外面。
    @State private var isProcessExpanded: Bool
    /// 收起动画期间过程区还挂着，动画结束后卸掉。`ClipReveal` 收成 0 高之后仍按完整高度
    /// 测量子树，长对话里这些工具和中途正文会一直占着布局。
    @State private var holdsProcess: Bool
    /// 用户有没有自己动过这个开关。动过之后，回合结束就不再替他收起。
    @State private var didToggleManually = false
    /// 鼠标是否悬停在这一轮上。结案陈词下方的「复制 + 时间」只在这时显形，平时留空占位。
    @State private var isHovered = false
    /// 收起动画的代数。快速连点时，上一轮动画的结束回调不能把刚展开的内容卸掉。
    @State private var collapseToken = 0

    /// 闭包不参与比较。流式输出只改当前回合的消息，历史回合据此跳过重绘。
    nonisolated static func == (lhs: AgentTurnBubble, rhs: AgentTurnBubble) -> Bool {
        lhs.messages == rhs.messages && lhs.forkEnabled == rhs.forkEnabled
    }

    init(
        messages: [ChatMessage],
        thinkingSource: LiveThinkingSource? = nil,
        onPreviewImage: ((AttachedImage) -> Void)? = nil,
        onOpenSubagent: ((UUID) -> Void)? = nil,
        onFork: (() -> Void)? = nil,
        forkEnabled: Bool = true
    ) {
        self.messages = messages
        self.thinkingSource = thinkingSource
        self.onPreviewImage = onPreviewImage
        self.onOpenSubagent = onOpenSubagent
        self.onFork = onFork
        self.forkEnabled = forkEnabled
        let running = Self.turnIsRunning(messages)
        _isProcessExpanded = State(initialValue: running)
        _holdsProcess = State(initialValue: running)
    }

    /// 有起点、还没有终点：这一轮正在跑，过程区要开着。
    /// 按单条消息看。前半段若被一次过早的收尾写上了终点，后半段仍开着时整轮还在跑。
    private static func turnIsRunning(_ messages: [ChatMessage]) -> Bool {
        messages.contains { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }
    }

    /// Identity comes from position, not content. A streaming token rewrites the text on every
    /// update, and the old content-derived ids made SwiftUI tear this row down and rebuild it
    /// per token — which showed up as the transcript scrollbar moving on its own.
    private enum Section: Equatable {
        case text(String, isError: Bool)
        case tools([ToolCallRecord])
        case images([AttachedImage], placeholder: Int)
        case subagent(SubagentCard)
        case tip(ChatMessage)
    }

    /// 工具调用跨消息合并。思考不进这些段落：进行中另有一行「思考中…」，
    /// 回合结束后不再画，定稿正文里不留推理。
    private var sections: [Section] {
        var out: [Section] = []
        var pendingTools: [ToolCallRecord] = []

        func flushTools() {
            if !pendingTools.isEmpty {
                out.append(.tools(pendingTools))
                pendingTools = []
            }
        }

        for message in messages {
            if message.isTip || message.isNotice == true {
                flushTools()
                out.append(.tip(message))
                continue
            }
            if let card = message.subagent {
                flushTools()
                out.append(.subagent(card))
            }
            if !message.images.isEmpty || message.imagePlaceholderCount > 0 {
                flushTools()
                out.append(.images(message.images, placeholder: message.imagePlaceholderCount))
            }
            if !message.text.isEmpty {
                flushTools()
                out.append(.text(message.text, isError: message.isError))
            }
            if !message.toolCalls.isEmpty {
                pendingTools.append(contentsOf: message.toolCalls)
            }
        }
        flushTools()
        return out
    }

    /// 本轮处理的起止时刻。起点取第一条打点的消息。
    /// 终点取最晚的那一个：进程重拉时，空的前半段会先被写上一个很短的终点，
    /// 真正的收尾在后面那条上。只要还有一条打了点却没写完，整轮就还在跑。
    private var turned: (start: Date, end: Date?)? {
        guard let start = messages.compactMap(\.turnStartedAt).first else { return nil }
        if messages.contains(where: { $0.turnStartedAt != nil && $0.turnFinishedAt == nil }) {
            return (start, nil)
        }
        return (start, messages.compactMap(\.turnFinishedAt).max())
    }

    /// 结案陈词是**末尾**那一段正文；它前面的全部（思考、工具、中途说明）都属于「过程」。
    /// 只有正文的回合（没有工具、没有中途段落）没有可折叠的东西，直接当陈词显示。
    ///
    /// 末尾不是正文时就没有结案陈词：这一轮还在跑工具，最后那段正文只是过程中的一句
    /// 说明。认它作陈词会把**它后面的工具批次整批丢掉**——`body` 只画「过程区 + 陈词」
    /// 两处，陈词之后的内容没有任何分支渲染。表现就是工具一直不出现，等下一段正文到了
    /// 才被顶进过程区一起冒出来，而且首次渲染时那些工具早已跑完、批次默认收起，
    /// 看起来就像「有输出时才一次性显示一批工具」，正在跑的那批反而不可见。
    private var lastTextIndex: Int? {
        guard let last = sections.indices.last, case .text = sections[last] else { return nil }
        return last
    }

    var body: some View {
        let items = sections
        let conclusionIndex = lastTextIndex

        VStack(alignment: .leading, spacing: 16) {
            if let turned {
                processSection(
                    items: conclusionIndex.map { Array(items[..<$0]) } ?? items,
                    hasConclusion: conclusionIndex != nil,
                    start: turned.start,
                    end: turned.end
                )
            }

            if conclusionIndex == nil {
                // 没有计时（老会话）或整轮都是正文：原样铺开，不做折叠。
                if turned == nil {
                    ForEach(items.indices, id: \.self) { index in
                        sectionView(items[index])
                    }
                }
            } else if let conclusionIndex {
                // 末尾这段还在追字时才用纯文本。前面的段落已经结束，在过程区里排 Markdown。
                sectionView(
                    items[conclusionIndex],
                    streaming: turned.map { $0.end == nil } ?? false
                )
                // 结案陈词下面挂一行「复制 + 时间」。时间取回合结束时刻——陈词是流式追写的，
                // 落笔那一刻还不算完，用户关心的也是「这轮什么时候定下来」。
                if case .text(let text, _) = items[conclusionIndex] {
                    conclusionFooter(text: text)
                }
            }
        }
        .onHover { isHovered = $0 }
        .contentShape(Rectangle())
        .contextMenu {
            Button("从此处分叉") { onFork?() }
                .disabled(!forkEnabled || onFork == nil)
        }
    }

    /// 结案陈词下方那行「复制 + 时间」。悬停整个回合才显形，平时留空占位。
    ///
    /// 回合还在跑（`turned` 存在但 `end` 是 nil）时整行不画：那时时间还没有，先冒出一个
    /// 只有复制的行、结束后旁边再长出一个时间，宽度会跳一下。老会话（`turned == nil`）
    /// 没有时间可显示，但仍然给复制按钮——回看旧记录时照样用得上。
    @ViewBuilder
    private func conclusionFooter(text: String) -> some View {
        // 跑动中（有计时但还没结束）不画；老会话没有计时，`date` 留 nil 只画复制按钮。
        let date = turned?.end
        if turned == nil || date != nil {
            MessageActionRow(text: text, date: date, timeFirst: false)
                // 结案陈词靠左，和它上面的正文对齐。
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(isHovered ? 1 : 0)
                .animation(.easeInOut(duration: 0.12), value: isHovered)
        }
    }

    /// 「已处理 Ns」一行 + 它管着的过程内容。跑动中实时计时并展开，跑完定格并收起。
    @ViewBuilder
    private func processSection(
        items: [Section],
        hasConclusion: Bool,
        start: Date,
        end: Date?
    ) -> some View {
        let isRunning = end == nil
        // 处理中始终画这一行：发送起就该看见「已处理 Ns」，不等首条输出。
        // 跑完仍按「有过程 / 没有结案陈词」决定留不留，纯正文回合不落一个空壳标题。
        if isRunning || !items.isEmpty || !hasConclusion {
            VStack(alignment: .leading, spacing: 0) {
                ElapsedHeader(
                    start: start,
                    end: end,
                    isExpanded: isProcessExpanded,
                    onToggle: toggleProcess
                )
                .zIndex(1)

                // 间距放进被裁切的内容里：卸掉之后标题行不会再矮 12pt。
                // 间距写在各行上，不用 VStack 的 spacing：思考行在还没有正文时高度是 0，
                // 栈间距仍会在它和工具调用之间空出一截。
                if holdsProcess {
                    VStack(alignment: .leading, spacing: 0) {
                        if isRunning, let thinkingSource {
                            ThinkingActivityRow(
                                source: thinkingSource,
                                trailingGap: !items.isEmpty
                            )
                        }
                        // 已结束的段落不跟着末尾的 token 重绘。正文每变一个字，这一轮的
                        // messages 就不相等，气泡会重跑；这里把过程区按内容判等，
                        // Markdown 只在某段真正定稿或改字时排一次。
                        SettledSectionList(
                            sections: items,
                            onPreviewImage: onPreviewImage,
                            onOpenSubagent: onOpenSubagent
                        )
                        .equatable()
                    }
                    .padding(.top, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipReveal(isExpanded: isProcessExpanded)
                }
            }
            // 处理中必须展开：这段就是「正在干什么」。跑完自动收起，除非用户自己动过开关。
            .onChange(of: isRunning) { _, running in
                guard !running, !didToggleManually else { return }
                collapseProcess()
            }
        }
    }

    private func toggleProcess() {
        didToggleManually = true
        if isProcessExpanded {
            collapseProcess()
        } else {
            expandProcess()
        }
    }

    private func collapseProcess() {
        collapseToken += 1
        let token = collapseToken
        withAnimation(.easeInOut(duration: 0.22)) {
            isProcessExpanded = false
        } completion: {
            guard token == collapseToken, !isProcessExpanded else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                holdsProcess = false
            }
        }
    }

    private func expandProcess() {
        collapseToken += 1
        holdsProcess = true
        withAnimation(.easeInOut(duration: 0.22)) {
            isProcessExpanded = true
        }
    }

    @ViewBuilder
    private func sectionView(_ section: Section, streaming: Bool = false) -> some View {
        Self.render(
            section,
            streaming: streaming,
            onPreviewImage: onPreviewImage,
            onOpenSubagent: onOpenSubagent
        )
    }

    /// 一次输出是一段正文（工具、子代理、图片或提示把它和前后段切开）。
    /// 还在往这段里追字时用纯文本；这段已经结束，或整轮已经结束，才排 Markdown。
    /// 错误行本身不长，直接排版。
    @ViewBuilder
    private static func render(
        _ section: Section,
        streaming: Bool,
        onPreviewImage: ((AttachedImage) -> Void)?,
        onOpenSubagent: ((UUID) -> Void)?
    ) -> some View {
        switch section {
        case .images(let images, let placeholder):
            if !images.isEmpty {
                MessageImageStrip(images: images, onPreview: onPreviewImage)
            } else if placeholder > 0 {
                Label("\(placeholder) 张图片（未随会话持久化）", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
            }
        case .text(let text, let isError):
            if streaming, !isError {
                Text(verbatim: text)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                SettledMarkdownBlock(text: text, isError: isError)
                    .equatable()
            }
        case .tools(let tools):
            ToolBatchCard(tools: tools)
        case .subagent(let card):
            SubagentCardView(card: card) { onOpenSubagent?(card.runID) }
        case .tip(let message):
            CenteredTipView(message: message)
        }
    }

    /// 过程区里已经结束的段落。末尾那段正文每来一个 token 都会让整轮 `messages` 变掉，
    /// 但这些段落的内容没变，就不要重排它们的 Markdown，也不要重画工具卡。
    private struct SettledSectionList: View, Equatable {
        let sections: [Section]
        var onPreviewImage: ((AttachedImage) -> Void)?
        var onOpenSubagent: ((UUID) -> Void)?

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.sections == rhs.sections
        }

        var body: some View {
            ForEach(sections.indices, id: \.self) { index in
                AgentTurnBubble.render(
                    sections[index],
                    streaming: false,
                    onPreviewImage: onPreviewImage,
                    onOpenSubagent: onOpenSubagent
                )
                .padding(.top, index == 0 ? 0 : 16)
            }
        }
    }
}

/// 定稿正文。父视图每个 token 都会重建，靠判等挡住 `MarkdownParser` 和 NSTextView 的重排。
private struct SettledMarkdownBlock: View, Equatable {
    let text: String
    let isError: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.isError == rhs.isError
    }

    var body: some View {
        MarkdownBody(source: text, tint: isError ? .red : nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 「已处理 Ns」这一行：跑动中每秒走一次，结束后定格成总时长。
///
/// 计时按绝对时刻算而不是自己累加：展开、重建、切回对话都会重开这个视图，
/// 用绝对时刻才不会把已经跑过的时间丢掉。
private struct ElapsedHeader: View {
    let start: Date
    let end: Date?
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let end {
                    Text("已处理 \(Self.duration(end.timeIntervalSince(start)))")
                } else {
                    // 1 秒一跳足够；「已处理」这类读数不需要更密的刷新。
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        Text("已处理 \(Self.duration(timeline.date.timeIntervalSince(start)))")
                    }
                }
            }
            .font(.body)
            .monospacedDigit()
            .foregroundStyle(.secondary)

            if end == nil {
                ProgressView()
                    .controlSize(.mini)
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .help(isExpanded ? "收起处理过程" : "展开处理过程")
    }

    /// `67` → `"1m 7s"`，与子代理面板同一口径。
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        guard total >= 60 else { return "\(total)s" }
        return "\(total / 60)m \(total % 60)s"
    }
}

/// 进行中的思考有没有值得占一行的正文。纯空白不算。
private enum ThinkingActivity {
    static func hasContent(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 「已处理」下面的思考行，样子对齐工具调用：默认收起，点开才看流式正文。
/// 只在回合进行中挂上；定稿后调用方不再创建它，历史里不留思考。
/// 还没有正文时整体高度是 0，不把下面的工具调用顶开。
private struct ThinkingActivityRow: View {
    @ObservedObject var source: LiveThinkingSource
    /// 下面还有过程内容时留出一行间距。结案陈词在过程区外面，自己另有间距。
    var trailingGap: Bool
    @State private var isExpanded = false
    /// 展开过一次之后留着正文，收起是裁高度而不是拆掉，避免宽度跟着抖。
    @State private var holdsDetail = false
    /// 新一段思考开始时源会先被清空。留住上一段，行不会闪一下。
    @State private var held = ""

    private static let expandAnimation = Animation.easeInOut(duration: 0.22)
    private static let tailID = "thinking-tail"
    private static let maxDetailHeight: CGFloat = 220

    private var displayText: String {
        ThinkingActivity.hasContent(source.text) ? source.text : held
    }

    var body: some View {
        Group {
            if ThinkingActivity.hasContent(displayText) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12))
                        Text("思考中…")
                            .font(.body)
                        ProgressView()
                            .controlSize(.mini)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .foregroundStyle(.tertiary)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !isExpanded { holdsDetail = true }
                        withAnimation(Self.expandAnimation) {
                            isExpanded.toggle()
                        }
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("思考中")
                    .help(isExpanded ? "收起思考" : "展开思考")
                    .zIndex(1)

                    Group {
                        if holdsDetail {
                            detail(displayText)
                                .padding(.top, 8)
                                .transition(.identity)
                                .transaction { $0.disablesAnimations = true }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipReveal(isExpanded: isExpanded)
                }
                .padding(.bottom, trailingGap ? 16 : 0)
            } else {
                // 还没有思考时留在栈里接收后续片段，但不占高度，避免把工具调用顶开。
                Color.clear
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: source.text) { _, new in
            if ThinkingActivity.hasContent(new) { held = new }
        }
        .onAppear {
            if held.isEmpty, ThinkingActivity.hasContent(source.text) { held = source.text }
        }
    }

    /// 实心底，不跟周围的正文混在一起。短的跟着内容长，超过 `maxDetailHeight` 才在内部滚。
    /// 外层只给 `maxHeight` 时滚动视图会被裁切、滚不起来，所以超长时改成固定高度。
    private func detail(_ text: String) -> some View {
        let scrolls = Self.needsScroll(text)
        return ScrollViewReader { proxy in
            let scroller = ScrollView(.vertical) {
                Text(verbatim: text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                Color.clear
                    .frame(height: 1)
                    .id(Self.tailID)
            }
            Group {
                if scrolls {
                    scroller
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: Self.maxDetailHeight, alignment: .top)
                        .scrollIndicators(.visible)
                } else {
                    scroller
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, maxHeight: Self.maxDetailHeight, alignment: .top)
                        .scrollIndicators(.hidden)
                }
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.2), lineWidth: 1)
            )
            .onChange(of: text) { _, _ in
                guard isExpanded else { return }
                proxy.scrollTo(Self.tailID, anchor: .bottom)
            }
            .onAppear {
                proxy.scrollTo(Self.tailID, anchor: .bottom)
            }
        }
    }

    /// 等宽 caption 大约 15pt 一行，这一列大约 90 字折行。先按字符串估，展开时不再量一次几何。
    private static func needsScroll(_ text: String) -> Bool {
        let breaks = text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        let wrapped = text.count / 90
        return CGFloat(breaks + wrapped + 1) * 15 + 16 > maxDetailHeight
    }
}

private enum ToolCategory {
    case read
    case search
    case edit
    case run
    case other
}

private extension ToolCallRecord {
    var category: ToolCategory {
        switch name.lowercased() {
        case "read", "view", "ls", "read_file":
            return .read
        case "glob", "grep", "search", "websearch":
            return .search
        case "edit", "write", "multiedit", "notebookedit", "apply_patch", "patch":
            return .edit
        case "bash", "shell", "execute", "run", "terminal", "powershell":
            return .run
        default:
            return .other
        }
    }

    var systemImage: String {
        switch category {
        case .read: return "doc"
        case .search: return "magnifyingglass"
        case .edit: return "pencil.line"
        case .run: return "terminal"
        case .other: return "wrench"
        }
    }
}

struct ToolBatchCard: View {
    let tools: [ToolCallRecord]
    @State private var isExpanded: Bool
    @State private var expandedToolIDs: Set<UUID> = []
    /// 这一轮还在跑时用户手动收起过。新的工具调用就不再替他展开。
    @State private var userCollapsed = false

    private static let expandAnimation = Animation.easeInOut(duration: 0.22)

    init(tools: [ToolCallRecord]) {
        self.tools = tools
        // 正在跑的调用默认展开，一条一条能看见。历史记录里已经结束的仍收起。
        _isExpanded = State(initialValue: tools.contains(where: \.isRunning))
    }

    private var runningCount: Int {
        tools.filter(\.isRunning).count
    }

    private var summary: String {
        guard !tools.isEmpty else { return "工具调用" }
        var read = 0
        var search = 0
        var edit = 0
        var run = 0
        var other = 0
        for tool in tools {
            switch tool.category {
            case .read: read += 1
            case .search: search += 1
            case .edit: edit += 1
            case .run: run += 1
            case .other: other += 1
            }
        }
        var parts: [String] = []
        if read > 0 { parts.append("读取 \(read) 个文件") }
        if search > 0 { parts.append("搜索 \(search) 次") }
        if edit > 0 { parts.append("编辑 \(edit) 个文件") }
        if run > 0 { parts.append("运行 \(run) 个命令") }
        if other > 0 { parts.append("执行 \(other) 个其他操作") }
        var text = parts.joined(separator: "，")
        if runningCount > 0 {
            text += " · 运行中 \(runningCount)"
        }
        return text
    }

    var body: some View {
        // Header stays a sibling of the list so height animation cannot slide
        // rows through the title (insertion transitions did, even opacity-only).
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 12))
                Text(summary)
                    .font(.body)
                if runningCount > 0 {
                    ProgressView()
                        .controlSize(.mini)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .foregroundStyle(.tertiary)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(Self.expandAnimation) {
                    isExpanded.toggle()
                }
                if tools.contains(where: \.isRunning) {
                    userCollapsed = !isExpanded
                }
            }
            .zIndex(1)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(tools) { tool in
                    ToolListRow(
                        tool: tool,
                        isExpanded: expandedToolIDs.contains(tool.id)
                    ) {
                        withAnimation(Self.expandAnimation) {
                            if expandedToolIDs.contains(tool.id) {
                                expandedToolIDs.remove(tool.id)
                            } else {
                                expandedToolIDs.insert(tool.id)
                            }
                        }
                    }
                }
            }
            .padding(.leading, 24)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipReveal(isExpanded: isExpanded)
        }
        .onChange(of: runningCount) { _, count in
            guard count > 0, !userCollapsed, !isExpanded else { return }
            isExpanded = true
        }
    }
}

private struct ToolListRow: View {
    let tool: ToolCallRecord
    let isExpanded: Bool
    let onToggle: () -> Void
    /// Keep the detail mounted after the first open so collapse is a height
    /// clip of real content, not an unmount that also interpolates width.
    @State private var holdsDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: tool.systemImage)
                    .font(.system(size: 12))
                    .frame(width: 16)
                Text(tool.displayTitle)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if tool.isRunning {
                    ProgressView()
                        .controlSize(.mini)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(.tertiary)
            .contentShape(Rectangle())
            .onTapGesture {
                if !isExpanded { holdsDetail = true }
                onToggle()
            }
            .zIndex(1)

            Group {
                if holdsDetail {
                    tool.detailBody
                        .padding(.top, 8)
                        .transition(.identity)
                        // Appear at final size; ClipReveal is what animates (height only).
                        .transaction { $0.disablesAnimations = true }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipReveal(isExpanded: isExpanded)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            if isExpanded { holdsDetail = true }
        }
    }
}

private extension ToolCallRecord {
    /// The two halves of an expanded call: what was sent, then what came back.
    @ViewBuilder
    var detailBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A read names its target in the title, so a block repeating the path is noise.
            if !inputBlockText.isEmpty, !Self.inputIsRedundant(name: name, title: displayTitle) {
                ToolDetailBlock(kind: .input, text: inputBlockText)
            }
            if !output.isEmpty, !Self.outputIsRedundant(name: name, title: displayTitle, output: output) {
                ToolDetailBlock(kind: .output, text: output)
            }
            if !outputImages.isEmpty {
                ToolOutputImageRow(images: outputImages)
            } else if outputImagePlaceholderCount > 0 {
                Label("\(outputImagePlaceholderCount) 张图片（未随会话持久化）", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
            }
        }
    }

    /// Whether the title already carries everything the input block would show.
    static func inputIsRedundant(name: String, title: String) -> Bool {
        switch name.lowercased() {
        case "read", "view", "ls", "read_file":
            // `读取 <path>` — the block holds that same path, or the output does.
            return title.hasPrefix("读取 ")
        default:
            return false
        }
    }

    /// A read's output is the path the title already names, so the block would repeat it.
    static func outputIsRedundant(name: String, title: String, output: String) -> Bool {
        guard inputIsRedundant(name: name, title: title) else { return false }
        let path = String(title.dropFirst("读取 ".count))
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == path || trimmed.hasSuffix("/" + path) || trimmed.hasSuffix("\\" + path)
    }
}

/// One half of an expanded call. Stretches to the available width and grows with its
/// content up to `maxHeight`, past which it scrolls.
private struct ToolDetailBlock: View {
    enum Kind {
        case input
        case output
    }

    let kind: Kind
    let text: String

    private var maxHeight: CGFloat {
        kind == .input ? 200 : 280
    }

    /// Caption monospaced lines are ~15pt; this column wraps near ~90 chars.
    /// Decided from the string up front so expand does not measure geometry
    /// (`onGeometryChange` + `@State` paid a second layout pass on every open).
    private var scrolls: Bool {
        let breaks = text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        let wrapped = text.count / 90
        return CGFloat(breaks + wrapped + 1) * 15 + 16 > maxHeight
    }

    var body: some View {
        let scroller = ScrollView(.vertical) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
        }

        Group {
            if scrolls {
                // Explicit height: an outer maxHeight alone only clips — it never scrolls.
                scroller
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: maxHeight, alignment: .top)
                    .scrollIndicators(.visible)
            } else {
                scroller
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, maxHeight: maxHeight, alignment: .top)
                    .scrollIndicators(.hidden)
            }
        }
        .padding(.all, 6)
        .background(kind == .input ? Color.primary.opacity(0.03) : Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.2), lineWidth: 1)
        )
    }
}

// MARK: - Image attachments

/// Images a tool returned (a `Read` on an image file). Fits inside a fixed height budget:
/// the image scales down proportionally, so a tall screenshot shrinks instead of being cropped.
private struct ToolOutputImageRow: View {
    let images: [AttachedImage]

    var body: some View {
        ForEach(images) { img in
            ToolOutputImage(image: img)
        }
    }
}

private struct ToolOutputImage: View {
    let image: AttachedImage

    @State private var isPreviewing = false

    private static let maxHeight: CGFloat = 280
    private static let maxWidth: CGFloat = 420

    var body: some View {
        Group {
            if let nsImage = ImagePasteSupport.nsImage(from: image) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: Self.maxWidth, maxHeight: Self.maxHeight, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.primary.opacity(0.2), lineWidth: 1)
                    )
                    .onTapGesture { isPreviewing = true }
                    .help("点击查看大图")
            } else {
                Label("无法解码图片", systemImage: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $isPreviewing) {
            ImagePreviewSheet(image: image)
        }
    }
}

private struct ThumbnailImage: View {
    let image: AttachedImage
    let size: CGFloat
    var body: some View {
        Group {
            if let nsImage = ImagePasteSupport.nsImage(from: image) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.primary.opacity(0.12))
        )
    }
}

struct ComposerImageStrip: View {
    let images: [AttachedImage]
    let onRemove: (UUID) -> Void
    let onPreview: (AttachedImage) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(images) { img in
                    ThumbnailImage(image: img, size: 56)
                        .contextMenu {
                            Button {
                                ImagePasteSupport.copyToPasteboard(img)
                            } label: {
                                Label("拷贝图片", systemImage: "doc.on.doc")
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            Button {
                                onRemove(img.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.white, .black.opacity(0.55))
                            }
                            .buttonStyle(.plain)
                            .padding(2)
                            .help("移除")
                        }
                        .onTapGesture { onPreview(img) }
                        .help("点击预览")
                }
            }
        }
    }
}

struct MessageImageStrip: View {
    let images: [AttachedImage]
    var onPreview: ((AttachedImage) -> Void)?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72, maximum: 96), spacing: 6)], spacing: 6) {
            ForEach(images) { img in
                ThumbnailImage(image: img, size: 72)
                    .onTapGesture { onPreview?(img) }
                    .contextMenu {
                        Button {
                            ImagePasteSupport.copyToPasteboard(img)
                        } label: {
                            Label("拷贝图片", systemImage: "doc.on.doc")
                        }
                    }
            }
        }
    }
}

struct ImagePreviewSheet: View {
    let image: AttachedImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("图片预览")
                    .font(.headline)
                Spacer()
                Button("完成") { dismiss() }
            }
            .padding([.horizontal, .top])

            if let nsImage = ImagePasteSupport.nsImage(from: image) {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 900, maxHeight: 640)
                    .padding()
                    .contextMenu {
                        Button {
                            ImagePasteSupport.copyToPasteboard(image)
                        } label: {
                            Label("拷贝图片", systemImage: "doc.on.doc")
                        }
                    }
            } else {
                ContentUnavailableView("无法解码图片", systemImage: "exclamationmark.triangle")
            }

            Text("\(image.mediaType) · \(ByteCountFormatter.string(fromByteCount: Int64(image.data.count), countStyle: .file))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)
        }
        .frame(minWidth: 420, minHeight: 360)
    }
}
