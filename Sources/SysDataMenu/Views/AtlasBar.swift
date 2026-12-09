import SwiftUI

/// The bar under a category header: how big the category is next to the
/// largest one, split by how much thought deleting it needs.
///
/// Read down the folded list, the bars are a map of the disk — which group is
/// big, and how much of it is safe to take. The colours are the badges' own,
/// so green means Safe here exactly as it does on a row.
///
/// Built with a custom `Layout` and vector fills rather than `Canvas`: each
/// `Canvas` inside a `ScrollView` allocates a RenderBox image-queue surface
/// (`RBImageQueueLayer`), and updating 14 of them while scrolling or scanning
/// stalls the main thread inside `RB::SurfacePool::wait_image_queue`.
struct AtlasBar: View, Equatable {
    let safe: Int64
    let review: Int64
    let manual: Int64
    /// The largest category's total; this bar's length is its share of that.
    let scale: Int64

    var body: some View {
        let total = safe + review + manual
        let filledFraction: CGFloat = total > 0
            ? min(max(CGFloat(total) / CGFloat(max(scale, 1)), 0), 1)
            : 0
        let safeFraction: CGFloat = total > 0 ? CGFloat(safe) / CGFloat(total) : 0
        let reviewFraction: CGFloat = total > 0 ? CGFloat(review) / CGFloat(total) : 0
        let manualFraction: CGFloat = total > 0 ? CGFloat(manual) / CGFloat(total) : 0

        ZStack(alignment: .leading) {
            Capsule()
                .fill(.secondary.opacity(0.14))
            if filledFraction > 0 {
                AtlasSegmentsLayout(
                    filledFraction: filledFraction,
                    safeFraction: safeFraction,
                    reviewFraction: reviewFraction,
                    manualFraction: manualFraction
                ) {
                    segmentFill(.green)
                    segmentFill(.orange)
                    segmentFill(.secondary)
                    // A highlight along the top edge, so the bar has the same
                    // light from above as the icons.
                    Capsule()
                        .fill(.white.opacity(0.22))
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityLabel(L("%@ safe · %@ to review · %@ manual",
                              safe.byteString, review.byteString, manual.byteString))
    }

    private func segmentFill(_ color: Color) -> some View {
        LinearGradient(
            colors: [color.opacity(0.92), color],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

private struct AtlasSegmentsLayout: Layout {
    let filledFraction: CGFloat
    let safeFraction: CGFloat
    let reviewFraction: CGFloat
    let manualFraction: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 6)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 4 else { return }
        let length = bounds.width * filledFraction
        let safeWidth = length * safeFraction
        let reviewWidth = length * reviewFraction
        let manualWidth = length * manualFraction

        var x = bounds.minX
        for (index, width) in [(0, safeWidth), (1, reviewWidth), (2, manualWidth)] {
            subviews[index].place(
                at: CGPoint(x: x, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: bounds.height)
            )
            x += width
        }
        subviews[3].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + 0.5),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: length, height: min(1.5, bounds.height))
        )
    }
}
