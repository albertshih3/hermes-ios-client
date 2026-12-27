import SwiftUI

struct ChatHeaderView: View {
    let model: AppModel
    let isCollapsed: Bool
    let screenWidth: CGFloat
    var menuFocus: AccessibilityFocusState<Bool>.Binding
    let onExpandedHeightChange: (CGFloat) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var sideMargin: CGFloat {
        ChatLayoutMetrics.sideMargin(for: screenWidth)
    }

    private var mascotWidth: CGFloat {
        ChatLayoutMetrics.mascotWidth(for: screenWidth)
    }

    private var isAccessibilitySize: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var mascotAnimates: Bool {
        #if DEBUG
        return model.isFixtureMode
        #else
        return false
        #endif
    }

    var body: some View {
        ZStack(alignment: .top) {
            if isCollapsed {
                compactHeader
                    .transition(.opacity)
            } else {
                expandedHeader
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .background(headerBackground)
    }

    @ViewBuilder
    private var headerBackground: some View {
        if isCollapsed {
            theme.background.color
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(theme.hairline.color.opacity(0.8))
                        .frame(height: 0.75)
                }
                .ignoresSafeArea(edges: .top)
        } else {
            // Expanded header is transparent so the soft halo behind the mascot
            // continues seamlessly through the status bar with no hard edge.
            Color.clear
        }
    }

    private var expandedHeader: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 4) {
                MascotView(
                    tone: model.activeTone,
                    width: mascotWidth,
                    height: ChatLayoutMetrics.expandedMascotHeight,
                    animates: mascotAnimates
                )
                Text(model.headerTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.primaryText.color)
                    .multilineTextAlignment(.center)
                    .lineLimit(isAccessibilitySize ? 3 : 1)
                    .minimumScaleFactor(isAccessibilitySize ? 1.0 : 0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        Capsule(style: .continuous)
                            .fill(theme.surface.color)
                            .shadow(color: theme.shadow.color.opacity(0.10), radius: 8, x: 0, y: 3)
                    )
                    .frame(maxWidth: max(160, screenWidth - 2 * sideMargin - 104))
                    .accessibilityAddTraits(.isHeader)
                if model.headerShowsReadOnly {
                    readOnlyBadge
                }
                #if DEBUG
                if model.isFixtureMode {
                    DebugModeBadge(compact: isAccessibilitySize)
                }
                #endif
            }
            .padding(.top, 2)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                onExpandedHeightChange(newHeight)
            }

            HStack {
                menuButton
                Spacer(minLength: 0)
                phoneButton
            }
            .padding(.horizontal, sideMargin)
            .padding(.top, 2)
        }
    }

    private var compactHeader: some View {
        VStack(spacing: isAccessibilitySize ? 4 : 0) {
            HStack(spacing: 8) {
                menuButton
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    MascotView(tone: model.activeTone, width: 28, height: 31, animates: false)
                    Text(model.headerTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.primaryText.color)
                        .multilineTextAlignment(.center)
                        .lineLimit(isAccessibilitySize ? 3 : 1)
                        .minimumScaleFactor(isAccessibilitySize ? 1.0 : 0.75)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(theme.surface.color)
                                .shadow(color: theme.shadow.color.opacity(0.08), radius: 6, x: 0, y: 2)
                        )
                        .accessibilityAddTraits(.isHeader)
                    if !isAccessibilitySize {
                        if model.headerShowsReadOnly {
                            readOnlyBadge
                        }
                        #if DEBUG
                        if model.isFixtureMode {
                            DebugModeBadge(compact: true)
                        }
                        #endif
                    }
                }
                Spacer(minLength: 4)
                phoneButton
            }
            if isAccessibilitySize, model.headerShowsReadOnly {
                readOnlyBadge
            }
            #if DEBUG
            if isAccessibilitySize, model.isFixtureMode {
                DebugModeBadge(compact: true)
            }
            #endif
        }
        .padding(.horizontal, sideMargin)
        .padding(.vertical, isAccessibilitySize ? 4 : 0)
        .frame(minHeight: ChatLayoutMetrics.compactHeaderHeight)
    }

    private var readOnlyBadge: some View {
        Text(UnavailableCopy.readOnlyBadge)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(theme.secondaryText.color)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(theme.surface.color))
            .accessibilityLabel(UnavailableCopy.readOnlyBadge)
    }

    private var menuButton: some View {
        Button {
            model.openDrawer()
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.primaryText.color)
                .frame(width: ChatLayoutMetrics.hitTarget, height: ChatLayoutMetrics.hitTarget)
                .background(
                    Circle()
                        .fill(theme.surface.color)
                        .shadow(color: theme.shadow.color.opacity(0.10), radius: 8, x: 0, y: 3)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open menu")
        .accessibilityHint("Shows the active identity and available agents.")
        .accessibilityFocused(menuFocus)
    }

    /// Distinct unavailable phone control: muted with a diagonal slash.
    private var phoneButton: some View {
        Button {
            model.phoneTapped()
        } label: {
            ZStack {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 15, weight: .semibold))
                Rectangle()
                    .fill(theme.secondaryText.color)
                    .frame(width: 22, height: 1.8)
                    .rotationEffect(.degrees(-42))
            }
            .foregroundStyle(theme.secondaryText.color)
            .frame(width: ChatLayoutMetrics.hitTarget, height: ChatLayoutMetrics.hitTarget)
            .background(
                Circle()
                    .fill(theme.surface.color)
                    .shadow(color: theme.shadow.color.opacity(0.08), radius: 8, x: 0, y: 3)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Live calls unavailable")
        .accessibilityHint(UnavailableCopy.liveCalls)
    }
}
