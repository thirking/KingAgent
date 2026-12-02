import SwiftUI

/// Agent 提问时浮在输入框上方的面板。
///
/// 问题只对发出请求的进程有效。同一请求里的多个问题逐个作答。
struct AskQuestionPanel: View {
    let ask: PendingAsk
    let onAnswer: ([String]) -> Void
    let onSkip: () -> Void

    /// ChatView 按请求和题号重置当前问题的编辑状态。
    @State private var selected: [String] = []
    @State private var customText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let question = ask.current {
                // 短问题直接按内容高度；超出父级给的上限再滚动。
                // 表头和底栏留在滚动外面，关闭 / 自定义输入始终够得到。
                ViewThatFits(in: .vertical) {
                    questionBlock(question)
                    ScrollView {
                        questionBlock(question)
                    }
                    .frame(minHeight: 0)
                }
                footer(question)
            }
        }
        .padding(14)
        // 阴影必须在背景**之外**：`shadow` 会把模糊半径算进这一层的理想尺寸，放进
        // `.background` 那串里会让面板比输入框宽出一圈，被父级的 `maxWidth` 居中后整体左溢。
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.12))
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .compositingGroup()
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }

    @ViewBuilder
    private func questionBlock(_ question: AgentAskQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.question)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            if !question.options.isEmpty {
                options(question)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 13))
            Text(title)
                .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 8)
            Button(action: onSkip) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("跳过这个提问")
        }
        .foregroundStyle(.secondary)
    }

    /// 「单选 · 表头 · 1/2」——表头与进度都只在有时才出现。
    private var title: String {
        let mode = ask.current?.options.isEmpty == true ? "提问" : (ask.current?.multiSelect == true ? "多选" : "单选")
        var parts = [mode]
        if let header = ask.current?.header, !header.isEmpty {
            parts.append(header)
        }
        if ask.questions.count > 1 {
            parts.append("\(ask.index + 1)/\(ask.questions.count)")
        }
        return parts.joined(separator: " · ")
    }

    private func options(_ question: AgentAskQuestion) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                optionRow(index: index, option: option, question: question)
                if index < question.options.count - 1 {
                    Divider().opacity(0.5)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    private func optionRow(index: Int, option: AgentAskOption, question: AgentAskQuestion) -> some View {
        let isSelected = selected.contains(option.label)
        return Button {
            guard requiresConfirmation(question) else {
                onAnswer([option.label])
                return
            }
            if let existing = selected.firstIndex(of: option.label) {
                selected.remove(at: existing)
            } else if question.multiSelect {
                selected.append(option.label)
            } else {
                selected = [option.label]
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
                        .frame(width: 22, height: 22)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                    } else {
                        Text("\(index + 1)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(.body)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if !option.description.isEmpty {
                        Text(option.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(AskOptionRowStyle())
    }

    private func footer(_ question: AgentAskQuestion) -> some View {
        HStack(spacing: 8) {
            if question.allowsCustomAnswer {
                Image(systemName: "pencil")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                let placeholder = question.options.isEmpty ? "输入答案…" : "或自定义输入…"
                Group {
                    if question.isSecret {
                        SecureField(placeholder, text: $customText)
                    } else {
                        TextField(placeholder, text: $customText)
                    }
                }
                .textFieldStyle(.plain)
                .font(.body)
                .onSubmit(submit)
            } else {
                Spacer()
            }
            if requiresConfirmation(question) {
                AskActionButton(title: "确定", isProminent: true, isEnabled: hasAnswer, action: submit)
            }
            AskActionButton(title: "跳过", isProminent: false, isEnabled: true, action: onSkip)
        }
    }

    private var hasAnswer: Bool {
        !selected.isEmpty || !customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func requiresConfirmation(_ question: AgentAskQuestion) -> Bool {
        question.multiSelect || (question.id != nil && question.allowsCustomAnswer)
    }

    private func submit() {
        let text = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = selected
        if !text.isEmpty { parts.append(text) }
        guard !parts.isEmpty else { return }
        onAnswer(parts)
    }
}

struct ToolApprovalPanel: View {
    let approval: PendingToolApproval
    let onDecision: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(approval.agent.displayName) 请求审批 · \(approval.tool)", systemImage: "shield")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            ViewThatFits(in: .vertical) {
                details
                ScrollView { details }
                    .frame(minHeight: 0)
            }
            HStack {
                Spacer()
                ForEach(Array(approval.options.enumerated()), id: \.offset) { index, title in
                    AskActionButton(title: title, isProminent: title.hasPrefix("允许"), isEnabled: true) {
                        onDecision(index)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.12))
        )
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !approval.detail.isEmpty {
                Text(approval.detail)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            if let reason = approval.reason, !reason.isEmpty {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 悬停高亮，让一列选项读起来是可点的。
private struct AskOptionRowStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(isHovered ? 0.05 : 0))
            )
            .onHover { isHovered = $0 }
    }
}

/// 面板底部的小胶囊按钮（确定 / 跳过）。
private struct AskActionButton: View {
    let title: String
    let isProminent: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: isProminent ? .medium : .regular))
                .foregroundStyle(isProminent ? Color.accentColor : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(
                        isProminent
                            ? Color.accentColor.opacity(0.15)
                            : Color.primary.opacity(0.05)
                    )
                )
                .overlay(
                    Capsule().strokeBorder(
                        isProminent ? Color.clear : Color.primary.opacity(0.12)
                    )
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
    }
}
