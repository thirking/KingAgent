import SwiftUI

/// Top-aligned height clip. `revealed` is animatable so the parent height
/// interpolates without re-fitting the child to every in-between frame
/// (`frame(height:)` + ScrollView did that, and collapsing dropped frames).
struct HeightClipLayout: Layout, Animatable {
    var revealed: CGFloat

    var animatableData: CGFloat {
        get { revealed }
        set { revealed = newValue }
    }

    func makeCache(subviews: Subviews) -> CGSize { .zero }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CGSize) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let childSize = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        cache = childSize
        return CGSize(
            width: proposal.width ?? childSize.width,
            height: childSize.height * revealed
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CGSize) {
        guard let child = subviews.first else { return }
        let height = cache.height > 0
            ? cache.height
            : child.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            proposal: ProposedViewSize(width: bounds.width, height: height)
        )
    }
}

/// Width always takes the proposal, so only height interpolates.
struct ClipReveal: ViewModifier {
    var isExpanded: Bool

    func body(content: Content) -> some View {
        HeightClipLayout(revealed: isExpanded ? 1 : 0) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .clipped()
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
    }
}

extension View {
    func clipReveal(isExpanded: Bool) -> some View {
        modifier(ClipReveal(isExpanded: isExpanded))
    }
}
