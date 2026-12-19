#if DEBUG
import SwiftUI

/// Visible indicator shown whenever DEBUG-only fixtures are active.
struct DebugModeBadge: View {
    var compact: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var debugIdentifier: String {
        #if DEBUG
        return FixtureContent.exclusionMarker
        #else
        return ""
        #endif
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "wrench.and.screwdriver.fill")
                .font(.system(size: compact ? 8 : 9, weight: .bold))
                .accessibilityHidden(true)
            Text(compact ? "DEBUG" : UnavailableCopy.debugBadge)
                .font(.caption2.weight(.bold))
                .tracking(compact ? 0.3 : 0.5)
                .lineLimit(1)
        }
        .foregroundStyle(theme.debugBadgeText.color)
        .padding(.horizontal, compact ? 6 : 9)
        .padding(.vertical, compact ? 3 : 4)
        .background(Capsule().fill(theme.debugBadgeBackground.color))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Debug fixtures active. Offline synthetic content only.")
        .accessibilityIdentifier(debugIdentifier)
    }
}
#endif
