import SwiftUI

/// Agent 提问时浮在输入框上方的面板（Claude `AskUserQuestion` / Grok `ask_user_question`）。
///
/// 它不进聊天记录，因为问题只对提出它的那个进程有效：CLI 正停在这个请求上，答完才继续。
/// 同一调用里的多个问题逐个问，多选的那个要点「确定」才提交。
struct AskQuestionPanel: View {
    let ask: PendingAsk
    /// 当前问题的答案。单选点一下就提交；多选由「确定」提交勾选项（外加自定义输入）。
    let onAnswer: (String) -> Void
    let onSkip: () -> Void

    /// 当前问题的勾选项与自定义输入。这两项是「屏幕上这个问题」的状态，所以跟着 `ask.index`
    /// 重置（见 body 末尾的 `id`）。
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
        .id(ask.index)
    }

    @ViewBuilder
    private func questionBlock(_ question: AgentAskQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question.question)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            options(question)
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
        var parts = [ask.current?.multiSelect == true ? "多选" : "单选"]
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
                optionRow(index: index, option: option, multiSelect: question.multiSelect)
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

    private func optionRow(index: Int, option: AgentAskOption, multiSelect: Bool) -> some View {
        let isSelected = selected.contains(option.label)
        return Button {
            guard multiSelect else {
                onAnswer(option.label)
                return
            }
            if let existing = selected.firstIndex(of: option.label) {
                selected.remove(at: existing)
            } else {
                selected.append(option.label)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.06))
                        .frame(width: 22, height: 22)
                    if multiSelect, isSelected {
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
            Image(systemName: "pencil")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            TextField("或自定义输入…", text: $customText)
                .textFieldStyle(.plain)
                .font(.body)
                .onSubmit(submit)
            if question.multiSelect {
                AskActionButton(title: "确定", isProminent: true, isEnabled: hasAnswer, action: submit)
            }
            AskActionButton(title: "跳过", isProminent: false, isEnabled: true, action: onSkip)
        }
    }

    private var hasAnswer: Bool {
        !selected.isEmpty || !customText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 多选把勾选项和自定义输入拼在一起；单选只取自定义输入那一段。
    private func submit() {
        let text = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = ask.current?.multiSelect == true ? selected : []
        if !text.isEmpty { parts.append(text) }
        guard !parts.isEmpty else { return }
        onAnswer(parts.joined(separator: ", "))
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
