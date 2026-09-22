import SwiftUI

/// Grok 会话摘要，时间线上的一条消息（与工具卡同一套视觉语言，点标题展开）。
///
/// 每次重新生成都是一条**新消息**：最新那一份默认展开，被它顶下来的旧摘要默认收缩，
/// 留在它当时出现的位置上。所以摘要行不是「末尾的活快照」，而是按生成顺序排进历史。
///
/// 只有 grok 会发摘要（`ConversationItem.recap` 那一侧的快照仍是判断「是否需要重新生成」
/// 和「正在生成」的依据）。
struct RecapPanel: View, Equatable {
    let recap: String
    let updatedAt: Date?
    /// 只有最新那一份展开；历史摘要点开才看。
    let isLatest: Bool
    let onRefresh: () -> Void

    /// 刷新闭包不参与比较：它每次新建，但调用的是同一个 session。
    nonisolated static func == (lhs: RecapPanel, rhs: RecapPanel) -> Bool {
        lhs.recap == rhs.recap && lhs.updatedAt == rhs.updatedAt && lhs.isLatest == rhs.isLatest
    }

    @State private var isExpanded: Bool
    /// 展开过一次后保持挂载，折叠时才是对真实内容做高度裁剪（同 `ToolListRow`）。
    @State private var holdsBody: Bool

    private static let expandAnimation = Animation.easeInOut(duration: 0.22)

    init(recap: String, updatedAt: Date?, isLatest: Bool, onRefresh: @escaping () -> Void) {
        self.recap = recap
        self.updatedAt = updatedAt
        self.isLatest = isLatest
        self.onRefresh = onRefresh
        _isExpanded = State(initialValue: isLatest)
        _holdsBody = State(initialValue: isLatest)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .zIndex(1)

            Group {
                if holdsBody {
                    Text(recap)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                        .transition(.identity)
                        // 到最终尺寸再出现，动画交给 ClipReveal（只动高度）。
                        .transaction { $0.disablesAnimations = true }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipReveal(isExpanded: isExpanded)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "text.book.closed")
                .font(.system(size: 12))
            Text("会话摘要")
                .font(.body)
            if let updatedAt {
                Text(relativeTime(updatedAt))
                    .font(.caption)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10))
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
            Spacer(minLength: 8)
            // 只有展开时才给刷新按钮留位置，否则标题行会被一个按钮撑出噪声。
            if isExpanded {
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .help("重新生成摘要")
            }
        }
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            if !isExpanded { holdsBody = true }
            withAnimation(Self.expandAnimation) {
                isExpanded.toggle()
            }
        }
    }

    /// 「3 分钟前」这类相对时间。摘要的价值随时间衰减，绝对时间戳反而要用户自己算。
    private func relativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
