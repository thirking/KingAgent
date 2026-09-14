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

/// Text editor that maps Return to send and Control-Return to newline.
struct ComposerEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var onSubmit: () -> Void
    var canSubmit: () -> Bool
    var onPasteImages: ([AttachedImage]) -> Void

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
        textView.textContainerInset = NSSize(width: 8, height: 8)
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
        if textView.string != text {
            let selected = textView.selectedRange()
            textView.string = text
            let length = (textView.string as NSString).length
            textView.setSelectedRange(NSRange(location: min(selected.location, length), length: 0))
        }
        textView.isEditable = isEditable
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerEditor

        init(_ parent: ComposerEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // ⌃Return / ⌃J arrive here as insertLineBreak:, whose default action inserts
            // U+2028. That renders as a line break in the editor but is invisible to the
            // Markdown renderer and to the agent, which only splits on U+000A.
            if commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
                textView.insertText("\n", replacementRange: textView.selectedRange())
                return true
            }
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else {
                return false
            }
            if parent.canSubmit() {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

struct ChatView: View {
    @ObservedObject var session: SessionController
    let host: HostProfile
    @State private var previewImage: AttachedImage?

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(visibleMessages) { message in
                            MessageBubble(message: message, onPreviewImage: { previewImage = $0 })
                                .id(message.id)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: session.chatMessages.last?.id) { _, _ in
                    if let last = session.chatMessages.last {
                        withAnimation {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()
            composer
        }
        .sheet(item: $previewImage) { img in
            ImagePreviewSheet(image: img)
        }
    }

    /// Hide routine system chrome; keep error/system diagnostics out of the model-facing transcript.
    private var visibleMessages: [ChatMessage] {
        session.chatMessages.filter { message in
            message.role != .system || message.isError
        }
    }

    private var canSend: Bool {
        let hasText = !session.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || !session.composerImages.isEmpty)
            && !session.isAgentBusy
            && session.status == .connected
    }

    private var composer: some View {
        VStack(spacing: 0) {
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
                    Task { await session.sendPrompt(session.composerText, host: host) }
                },
                canSubmit: { canSend },
                onPasteImages: { session.addComposerImages($0) }
            )
            .font(.body)
            .frame(minHeight: 56, maxHeight: 120)
            .padding(.horizontal, 10)
            .padding(.top, 6)

            HStack(spacing: 10) {
                Button {
                    let images = ImagePasteSupport.images(from: NSPasteboard.general)
                    if images.isEmpty {
                        NSSound.beep()
                    } else {
                        session.addComposerImages(images)
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .buttonStyle(.borderless)
                .help("从剪贴板粘贴图片（截图 / 复制的图片文件）")

                Button {
                    chooseImageFiles()
                } label: {
                    Image(systemName: "photo.on.rectangle")
                }
                .buttonStyle(.borderless)
                .help("选择本地图片文件")

                Text("可粘贴截图或图片文件")
                    .font(.caption)
                    .foregroundStyle(.tertiary)

                Spacer(minLength: 0)

                if host.agentKind != .shell {
                    modelMenu
                }
                thinkingMenu
                sendButton
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.1))
        )
        .padding(12)
        .background(.bar)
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

    private var modelLabel: String {
        let name = session.selectedModel.isEmpty
            ? (session.modelSnapshot?.currentModel ?? "")
            : session.selectedModel
        return name.isEmpty ? "模型" : name
    }

    private var modelMenu: some View {
        let models = session.modelSnapshot?.availableModels ?? []
        let current = session.selectedModel.isEmpty
            ? (session.modelSnapshot?.currentModel ?? "")
            : session.selectedModel
        return Menu {
            if models.isEmpty {
                Text("连接后可选模型")
            } else {
                ForEach(models, id: \.self) { m in
                    Button {
                        session.selectedModel = m
                        Task { await session.applyRemoteModel() }
                    } label: {
                        if m == current {
                            Label(m, systemImage: "checkmark")
                        } else {
                            Text(m)
                        }
                    }
                }
            }
        } label: {
            Text(modelLabel)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 160, alignment: .trailing)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("切换模型")
    }

    private var thinkingMenu: some View {
        Menu {
            ForEach(ThinkingEffort.allCases) { effort in
                Button {
                    session.thinkingEffort = effort
                } label: {
                    if effort == session.thinkingEffort {
                        Label(effort.displayName, systemImage: "checkmark")
                    } else {
                        Text(effort.displayName)
                    }
                }
            }
        } label: {
            Text(session.thinkingEffort.displayName)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("思考强度")
    }

    private var sendButton: some View {
        Group {
            if session.isAgentBusy {
                Button {
                    Task { await session.stopAgent() }
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .help("停止 Agent")
            } else {
                Button {
                    Task { await session.sendPrompt(session.composerText, host: host) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("发送（Enter）")
            }
        }
    }
}

@MainActor
final class ThinkingToggleModel: ObservableObject {
    @Published var expanded = false
}

struct ThinkingSection: View {
    let text: String
    @ObservedObject private var model = ThinkingToggleModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                model.expanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: model.expanded ? "chevron.down" : "chevron.right")
                    Text("思考过程")
                        .font(.caption)
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)

            if model.expanded {
                ScrollView {
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.secondary.opacity(0.08))
                )
            }
        }
    }
}

struct MessageBubble: View {
    let message: ChatMessage
    var onPreviewImage: ((AttachedImage) -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 6) {
                Text(roleTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !message.thinking.isEmpty {
                    ThinkingSection(text: message.thinking)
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
                            MarkdownBody(source: message.text)
                        } else {
                            Text(message.text)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(10)
                    .background(bubbleBackground)
                    .foregroundStyle(message.isError ? Color.red : Color.primary)
                }

                ForEach(message.toolCalls) { tool in
                    ToolCallCard(tool: tool)
                }
            }
        }
    }

    private var roleTitle: String {
        switch message.role {
        case .user: return "你"
        case .assistant: return "Agent"
        case .system: return "系统"
        case .tool: return "工具"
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
        }
    }

    private var iconColor: Color {
        switch message.role {
        case .user: return .blue
        case .assistant: return .purple
        case .system: return .secondary
        case .tool: return .orange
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

@MainActor
final class ToolCardModel: ObservableObject {
    @Published var expanded = false
}

struct ToolCallCard: View {
    let tool: ToolCallRecord
    @ObservedObject private var model = ToolCardModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: tool.isRunning ? "hourglass" : "hammer")
                    .foregroundStyle(tool.isRunning ? Color.orange : Color.green)
                Text(tool.name)
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                Spacer()
                if tool.isRunning {
                    ProgressView()
                        .controlSize(.mini)
                }
                Button(model.expanded ? "收起" : "详情") {
                    model.expanded.toggle()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            if model.expanded {
                if !tool.input.isEmpty {
                    Text("输入")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(tool.input)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                }
                if !tool.output.isEmpty {
                    Text("输出")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(tool.output)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.orange.opacity(0.25))
        )
    }
}

// MARK: - Image attachments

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
