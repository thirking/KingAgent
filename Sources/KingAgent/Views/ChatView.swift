import AppKit
import SwiftUI

/// Text editor that maps Return to send and Control-Return to newline.
struct ComposerEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var onSubmit: () -> Void
    var canSubmit: () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.delegate = context.coordinator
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
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = NSSize(width: 0, height: 64)
        // No height cap here: capping maxSize freezes the document height, so the
        // clip view stops scrolling and the caret goes off-screen past ~5 lines.
        // The visible cap comes from the SwiftUI .frame(maxHeight: 140) below.
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let textView = scrollView.documentView as! NSTextView
        context.coordinator.parent = self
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

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(visibleMessages) { message in
                            MessageBubble(message: message)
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
    }

    /// Hide routine system chrome; keep error/system diagnostics out of the model-facing transcript.
    private var visibleMessages: [ChatMessage] {
        session.chatMessages.filter { message in
            message.role != .system || message.isError
        }
    }

    private var canSend: Bool {
        !session.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !session.isAgentBusy
            && session.status == .connected
    }

    private var composer: some View {
        VStack(spacing: 0) {
            ComposerEditor(
                text: $session.composerText,
                isEditable: true,
                onSubmit: {
                    Task { await session.sendPrompt(session.composerText, host: host) }
                },
                canSubmit: { canSend }
            )
            .font(.body)
            .frame(minHeight: 56, maxHeight: 120)
            .padding(.horizontal, 10)
            .padding(.top, 6)

            HStack(spacing: 10) {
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
