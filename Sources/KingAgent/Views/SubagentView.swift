import SwiftUI

/// The inline card standing where a Task call was issued. Tapping it opens the inspector
/// holding that subagent's own transcript.
struct SubagentCardView: View {
    let card: SubagentCard
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    SubagentGlyph(size: 22)
                    Text(card.name)
                        .font(.body)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("查看子代理执行记录")

            HStack(spacing: 5) {
                if card.status == .running {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(card.status.label)
                    .font(.callout)
            }
            .foregroundStyle(card.status == .failed ? Color.orange : Color.secondary)

            Spacer(minLength: 0)
        }
    }
}

private struct SubagentGlyph: View {
    var size: CGFloat = 24

    var body: some View {
        Image(systemName: "circle.hexagongrid.fill")
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(Color.teal)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.teal.opacity(0.16)))
    }
}

/// Right-hand inspector: a subagent's prompt and the transcript it produced. With more than
/// one subagent in the conversation the header gets a back button onto the list.
struct SubagentPanelView: View {
    @ObservedObject var session: SessionController
    @State private var showList = false

    private var current: SubagentRun? { session.openSubagent }

    private var isListing: Bool {
        showList || current == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if isListing {
                SubagentListView(session: session) { id in
                    session.openSubagent(id: id)
                    showList = false
                }
            } else if let run = current {
                SubagentDetailView(run: run)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 和 detail 栏一样吃掉顶部安全区，否则标题栏被隐藏标题栏的留白顶下来一大条。
        .ignoresSafeArea(.container, edges: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        // Picking a card in the transcript always means "show me that one".
        .onChange(of: session.openSubagentID) { _, _ in
            showList = false
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if session.subagents.count > 1 {
                Button {
                    showList = true
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isListing)
                .help("返回子代理列表")
            }

            SubagentGlyph(size: 24)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !isListing, let run = current {
                statusBadge(run.status)
            }

            Button {
                session.closeSubagentPanel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
        .padding(.horizontal, 12)
        // 与 HeaderView 同为 56pt 的标题栏带，两栏标题才能落在同一条水平线上。
        .frame(height: 56)
    }

    private var title: String {
        if isListing { return session.subagents.count == 1 ? "子代理" : "子代理 · \(session.subagents.count) 个" }
        return current?.name ?? "子代理"
    }

    private var subtitle: String {
        guard !isListing else { return "共 \(session.subagents.count) 个" }
        guard let run = current, !run.subagentType.isEmpty else { return "执行记录" }
        return run.subagentType
    }

    private func statusBadge(_ status: SubagentStatus) -> some View {
        Text(status.label)
            .font(.caption)
            .foregroundStyle(status == .failed ? Color.orange : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}

private struct SubagentListView: View {
    @ObservedObject var session: SessionController
    let onSelect: (UUID) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(session.subagents) { run in
                    SubagentListRow(run: run, isSelected: run.id == session.openSubagentID)
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(run.id) }
                }
            }
            .padding(10)
        }
    }
}

private struct SubagentListRow: View {
    let run: SubagentRun
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            SubagentGlyph(size: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(run.name)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(run.status.label)
                    .font(.caption)
                    .foregroundStyle(run.status == .failed ? Color.orange : Color.secondary)
            }

            Spacer(minLength: 4)

            if run.status == .running {
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.primary.opacity(0.10) : Color.clear)
        )
    }
}

private struct SubagentDetailView: View {
    let run: SubagentRun

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                initialTask
                Divider()
                transcript
                if let elapsed = run.elapsed {
                    Text("已处理 \(Self.duration(elapsed))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: MarkdownBody.maxContentWidth, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var initialTask: some View {
        if !run.prompt.isEmpty {
            VStack(alignment: .trailing, spacing: 6) {
                Text("初始任务")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(run.prompt)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
            }
        }
    }

    /// A stretch of work is one batch: consecutive rounds of thinking and tool calls stay
    /// together, and only a text block closes the batch. Rendering this transcript message by
    /// message broke it apart — each round of parallel tools became a card of its own.
    private enum Section {
        case thinking(String)
        case text(String)
        case tools([ToolCallRecord])
    }

    private var sections: [Section] {
        var out: [Section] = []
        var pendingThinking: [String] = []
        var pendingTools: [ToolCallRecord] = []

        func flush() {
            if !pendingThinking.isEmpty {
                out.append(.thinking(pendingThinking.joined(separator: "\n\n")))
                pendingThinking = []
            }
            if !pendingTools.isEmpty {
                out.append(.tools(pendingTools))
                pendingTools = []
            }
        }

        for message in run.messages {
            // Within one message the thinking precedes the text it explains.
            if !message.thinking.isEmpty {
                pendingThinking.append(message.thinking)
            }
            if !message.text.isEmpty {
                flush()
                out.append(.text(message.text))
            }
            if !message.toolCalls.isEmpty {
                pendingTools.append(contentsOf: message.toolCalls)
            }
        }
        flush()
        return out
    }

    @ViewBuilder
    private var transcript: some View {
        if run.messages.isEmpty {
            HStack(spacing: 6) {
                if run.status == .running {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(run.status == .running ? "子代理正在处理…" : "子代理没有留下输出")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(sections.indices, id: \.self) { index in
                    switch sections[index] {
                    case .thinking(let text):
                        ThinkingBlock(text: text)
                    case .text(let text):
                        MarkdownBody(source: text)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    case .tools(let tools):
                        ToolBatchCard(tools: tools)
                    }
                }
            }
        }
    }

    /// `67` → `"1m 7s"`, matching how the round is reported elsewhere.
    private static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        guard total >= 60 else { return "\(total)s" }
        return "\(total / 60)m \(total % 60)s"
    }
}

/// Collapsed by default: a subagent's reasoning is worth keeping, not worth scrolling past.
private struct ThinkingBlock: View {
    let text: String
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11))
                Text("思考过程")
                    .font(.callout)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9))
            }
            .foregroundStyle(.tertiary)
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.toggle() }

            if isExpanded {
                ScrollView(.vertical) {
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Without this the block stays height-flexible and the enclosing stack splits
                // the height with it, clipping the text.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: 220, alignment: .top)
                .padding(.all, 6)
                .background(Color.secondary.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}
