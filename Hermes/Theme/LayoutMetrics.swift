import CoreGraphics

/// Pure layout and scroll rules shared by views and unit tests.
enum ChatLayoutMetrics {
    static let sideMarginFraction: CGFloat = 0.04
    static let userBubbleMaxWidthFraction: CGFloat = 0.73
    static let assistantBubbleMaxWidthFraction: CGFloat = 0.86
    static let mascotWidthFraction: CGFloat = 0.18
    static let expandedMascotHeight: CGFloat = 82
    static let composerHeight: CGFloat = 60
    static let hitTarget: CGFloat = 44
    static let drawerRowHeight: CGFloat = 52
    static let expandedHeaderHeight: CGFloat = 164
    static let compactHeaderHeight: CGFloat = 62
    static let headerCollapseThreshold: CGFloat = 0
    static let autoScrollNearBottomThreshold: CGFloat = 72

    static func sideMargin(for width: CGFloat) -> CGFloat {
        max(12, width * sideMarginFraction)
    }

    static func mascotWidth(for width: CGFloat) -> CGFloat {
        width * mascotWidthFraction
    }

    static func bubbleMaxWidth(for role: MessageRole, containerWidth: CGFloat) -> CGFloat {
        let contentWidth = max(0, containerWidth - 2 * sideMargin(for: containerWidth))
        let fraction = role == .user ? userBubbleMaxWidthFraction : assistantBubbleMaxWidthFraction
        return contentWidth * fraction
    }

    static func shouldCollapseHeader(
        contentOffsetY: CGFloat,
        isAccessibilitySize _: Bool = false
    ) -> Bool {
        // Collapse as soon as content moves under the clear expanded header at
        // every text size; the compact header backdrop is opaque.
        contentOffsetY > headerCollapseThreshold
    }

    /// Auto-scroll only for the reader's own send or when already near bottom;
    /// a reader scrolled up keeps their place when replies arrive.
    static func shouldAutoScroll(distanceFromBottom: CGFloat, sentByUser: Bool) -> Bool {
        sentByUser || distanceFromBottom < autoScrollNearBottomThreshold
    }

    /// A reader moving upward away from the bottom cancels pending reply-follow
    /// so a delayed reply cannot pull them back.
    static func shouldClearFollowReply(previousDistance: CGFloat, newDistance: CGFloat) -> Bool {
        newDistance > previousDistance + 1
            && newDistance >= autoScrollNearBottomThreshold
    }
}
