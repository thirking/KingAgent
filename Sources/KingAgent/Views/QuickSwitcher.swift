import AppKit
import SwiftUI

/// ⌘K / ⌘P。跨项目列出对话，按标题和消息内容过滤。
struct QuickSwitcher: View {
    @ObservedObject var store: HostStore
    @ObservedObject var session: SessionController
    @ObservedObject private var commands = AppCommandCenter.shared

    @State private var query = ""
    @State private var selectedID: UUID?

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture { commands.quickSwitcherPresented = false }

            card
                .padding(.top, 88)
        }
        .onExitCommand { commands.quickSwitcherPresented = false }
    }

    private var rows: [ConversationSearch.Hit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ConversationSearch.recent(
                conversations: store.conversations,
                hosts: store.hosts,
                projects: store.projects
            )
        }
        return ConversationSearch.hits(
            conversations: store.conversations,
            hosts: store.hosts,
            projects: store.projects,
            query: trimmed,
            live: ConversationSearch.liveCorpus(from: session)
        )
    }

    private var card: some View {
        VStack(spacing: 0) {
            SwitcherQueryField(text: $query, onMove: move, onConfirm: confirmSelection, onCancel: {
                commands.quickSwitcherPresented = false
            })
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if rows.isEmpty {
                Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "还没有对话" : "没有匹配的对话")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(rows) { hit in
                                row(hit)
                                    .id(hit.id)
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: min(CGFloat(rows.count) * 58 + 12, 360))
                    .onChange(of: selectedID) { _, id in
                        guard let id else { return }
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }

            Divider()
            Text("↑↓ 选择   ↩ 打开   esc 关闭")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(width: 560)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .shadow(color: .black.opacity(0.18), radius: 24, y: 12)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onAppear { selectedID = rows.first?.id }
        .onChange(of: rows.map(\.id)) { _, ids in
            if let selectedID, ids.contains(selectedID) { return }
            selectedID = ids.first
        }
    }

    private func row(_ hit: ConversationSearch.Hit) -> some View {
        let selected = hit.id == selectedID
        return Button {
            open(hit.id)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                AgentKindIcon(kind: hit.agentKind)
                    .foregroundStyle(selected ? Color.white : Color.secondary)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(hit.title)
                        .font(.body)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .lineLimit(1)
                    if !hit.place.isEmpty {
                        Text(hit.place)
                            .font(.caption)
                            .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                            .lineLimit(1)
                    }
                    if let snippet = hit.snippet, !snippet.isEmpty {
                        Text(snippet)
                            .font(.caption)
                            .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if session.busyConversationIDs.contains(hit.id) {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .selectedContentBackgroundColor))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { selectedID = hit.id }
        }
    }

    private func move(_ delta: Int) {
        let ids = rows.map(\.id)
        guard !ids.isEmpty else { return }
        let index = selectedID.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        let next = (index + delta + ids.count) % ids.count
        selectedID = ids[next]
    }

    private func confirmSelection() {
        guard let id = selectedID ?? rows.first?.id else { return }
        open(id)
    }

    private func open(_ id: UUID) {
        if let conversation = store.conversation(id: id) {
            store.expandedHostIDs.insert(conversation.hostID)
            store.expandedProjectIDs.insert(conversation.projectID)
        }
        session.selectConversation(id: id, store: store)
        commands.quickSwitcherPresented = false
    }
}

/// 输入框要吃下方向键和回车，系统文本框默认会把它们留给光标。
private struct SwitcherQueryField: NSViewRepresentable {
    @Binding var text: String
    var onMove: (Int) -> Void
    var onConfirm: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: "")
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 16)
        field.placeholderString = "搜索标题或消息内容"
        field.delegate = context.coordinator
        field.setAccessibilityLabel("快速切换")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
        guard !context.coordinator.didFocus, field.window != nil else { return }
        context.coordinator.didFocus = true
        DispatchQueue.main.async { [weak field] in
            guard let field else { return }
            field.window?.makeFirstResponder(field)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SwitcherQueryField
        var didFocus = false

        init(_ parent: SwitcherQueryField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // 组字时方向键和 Esc 属于输入法。
            if textView.hasMarkedText() { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onConfirm()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
