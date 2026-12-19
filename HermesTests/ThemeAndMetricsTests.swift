import CoreGraphics
import Testing
@testable import Hermes

struct ThemeAndMetricsTests {
    @Test func lightPaletteMeetsContrastTargets() {
        let theme = HermesTheme.light
        #expect(theme.background == RGBColor(hex: 0xF3F5F4))
        #expect(theme.primaryText.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.primaryText.contrastRatio(with: theme.assistantBubble) >= 4.5)
        #expect(theme.onPlum.contrastRatio(with: theme.userBubble) >= 4.5)
        #expect(theme.secondaryText.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.secondaryText.contrastRatio(with: theme.assistantBubble) >= 4.5)
        #expect(theme.secondaryText.contrastRatio(with: theme.surface) >= 4.5)
        #expect(theme.warning.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.plum.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.debugBadgeText.contrastRatio(with: theme.debugBadgeBackground) >= 4.5)
    }

    @Test func darkPaletteMeetsContrastTargets() {
        let theme = HermesTheme.dark
        #expect(theme.primaryText.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.primaryText.contrastRatio(with: theme.assistantBubble) >= 4.5)
        #expect(theme.onPlum.contrastRatio(with: theme.userBubble) >= 4.5)
        #expect(theme.secondaryText.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.secondaryText.contrastRatio(with: theme.assistantBubble) >= 4.5)
        #expect(theme.secondaryText.contrastRatio(with: theme.surface) >= 4.5)
        #expect(theme.warning.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.plum.contrastRatio(with: theme.background) >= 4.5)
        #expect(theme.debugBadgeText.contrastRatio(with: theme.debugBadgeBackground) >= 4.5)
    }

    @Test func everyToneAccentMeetsWhiteContrastInLightAndDark() {
        for theme in [HermesTheme.light, HermesTheme.dark] {
            for tone in AgentTone.allCases {
                let accent = theme.accent(for: tone)
                #expect(
                    accent.contrastRatio(with: theme.onAccent) >= 4.5,
                    "White-on-accent contrast too low for \(tone)"
                )
                #expect(
                    accent.contrastRatio(with: theme.surface) >= 3.0,
                    "Accent selection mark contrast too low for \(tone)"
                )
            }
        }
        // Sampled pink/plum accent with white contrast around 4.96:1.
        #expect(HermesTheme.light.accent(for: .plum) == RGBColor(hex: 0xC2378F))
        #expect(HermesTheme.dark.accent(for: .plum) == RGBColor(hex: 0xC2378F))
    }

    @Test func toneColorsStayStableAcrossAppearances() {
        let light = HermesTheme.light
        #expect(light.toneColors(for: .plum).primary == light.plumPink)
        #expect(light.toneColors(for: .plum).secondary == light.plumDeep)
        #expect(light.toneColors(for: .mintTeal).primary == light.mint)
        #expect(light.toneColors(for: .mintTeal).secondary == light.teal)
        #expect(light.toneColors(for: .citrusOrange).primary == light.citrus)
        #expect(light.toneColors(for: .citrusOrange).secondary == light.burntOrange)

        let dark = HermesTheme.dark
        #expect(dark.toneColors(for: .plum).primary == dark.plumPink)
        #expect(dark.toneColors(for: .mintTeal).primary == dark.mint)
        #expect(dark.toneColors(for: .citrusOrange).secondary == dark.burntOrange)
    }

    @Test func layoutMetricsAt412PointsMatchDesign() {
        let width: CGFloat = 412
        #expect(abs(ChatLayoutMetrics.sideMargin(for: width) - 16.48) < 0.01)
        #expect(abs(ChatLayoutMetrics.mascotWidth(for: width) - 74.16) < 0.01)
        #expect(ChatLayoutMetrics.expandedMascotHeight == 82)
        #expect(ChatLayoutMetrics.composerHeight == 60)
        #expect(ChatLayoutMetrics.drawerRowHeight == 52)
        #expect(ChatLayoutMetrics.hitTarget == 44)

        let contentWidth = width - 2 * ChatLayoutMetrics.sideMargin(for: width)
        let userWidth = ChatLayoutMetrics.bubbleMaxWidth(for: .user, containerWidth: width)
        let assistantWidth = ChatLayoutMetrics.bubbleMaxWidth(for: .assistant, containerWidth: width)
        #expect(abs(userWidth - contentWidth * 0.73) < 0.001)
        #expect(abs(assistantWidth - contentWidth * 0.86) < 0.001)
        #expect(userWidth < assistantWidth)
        #expect(assistantWidth <= contentWidth)
    }

    @Test func layoutMetricsScaleFor18ProMax() {
        let width: CGFloat = 440
        #expect(abs(ChatLayoutMetrics.mascotWidth(for: width) - 79.2) < 0.01)
        #expect(ChatLayoutMetrics.sideMargin(for: width) > ChatLayoutMetrics.sideMargin(for: 412))
        #expect(
            ChatLayoutMetrics.bubbleMaxWidth(for: .user, containerWidth: width)
                < ChatLayoutMetrics.bubbleMaxWidth(for: .assistant, containerWidth: width)
        )
    }

    @Test func headerCollapseAndAutoScrollRulesPreserveReadingPosition() {
        #expect(!ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 0))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 0.5))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 1))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 44))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 45))

        #expect(ChatLayoutMetrics.shouldAutoScroll(distanceFromBottom: 500, sentByUser: true))
        #expect(!ChatLayoutMetrics.shouldAutoScroll(distanceFromBottom: 500, sentByUser: false))
        #expect(ChatLayoutMetrics.shouldAutoScroll(distanceFromBottom: 20, sentByUser: false))
        #expect(!ChatLayoutMetrics.shouldAutoScroll(distanceFromBottom: 72, sentByUser: false))

        // A reader scrolling up clears pending reply-follow, so a delayed reply
        // does not auto-scroll them back to the bottom.
        #expect(ChatLayoutMetrics.shouldClearFollowReply(previousDistance: 120, newDistance: 300))
        #expect(!ChatLayoutMetrics.shouldClearFollowReply(previousDistance: 300, newDistance: 120))
        #expect(!ChatLayoutMetrics.shouldClearFollowReply(previousDistance: 10, newDistance: 40))
        #expect(!ChatLayoutMetrics.shouldClearFollowReply(previousDistance: 20, newDistance: 21))
    }

    @Test func accentTextMeetsContrastOnBackgroundAndSurfaceForEveryTone() {
        for theme in [HermesTheme.light, HermesTheme.dark] {
            for tone in AgentTone.allCases {
                let accentText = theme.accentText(for: tone)
                #expect(
                    accentText.contrastRatio(with: theme.background) >= 4.5,
                    "accentText on background too low for \(tone) dark=\(theme.isDarkAppearance)"
                )
                #expect(
                    accentText.contrastRatio(with: theme.surface) >= 4.5,
                    "accentText on surface too low for \(tone) dark=\(theme.isDarkAppearance)"
                )
                #expect(
                    accentText.contrastRatio(with: theme.assistantBubble) >= 4.5,
                    "accentText on bubble too low for \(tone) dark=\(theme.isDarkAppearance)"
                )
            }
        }
    }

    @Test func accessibilitySizesCollapseHeaderBeforeContentSlipsUnderIt() {
        #expect(!ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 0, isAccessibilitySize: true))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 1, isAccessibilitySize: true))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 45, isAccessibilitySize: true))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 10, isAccessibilitySize: false))
        #expect(ChatLayoutMetrics.shouldCollapseHeader(contentOffsetY: 45, isAccessibilitySize: false))
    }
}
