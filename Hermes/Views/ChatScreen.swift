import SwiftUI

private struct ScrollMetrics: Equatable {
    let contentOffsetY: CGFloat
    let distanceFromBottom: CGFloat
}

struct ChatScreen: View {
    let model: AppModel
    let screenWidth: CGFloat
    var menuFocus: AccessibilityFocusState<Bool>.Binding

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isHeaderCollapsed = false
    @State private var distanceFromBottom: CGFloat = 0
    @State private var followReply = false
    @State private var expandedHeaderHeight: CGFloat = ChatLayoutMetrics.expandedHeaderHeight
    @State private var lastAnnouncedNotice: String?

    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var sideMargin: CGFloat {
        ChatLayoutMetrics.sideMargin(for: screenWidth)
    }

    var body: some View {
        ZStack(alignment: .top) {
            background
            if model.chat.messages.isEmpty {
                emptyState
            } else {
                transcript
            }
            ChatHeaderView(
                model: model,
                isCollapsed: isHeaderCollapsed,
                screenWidth: screenWidth,
                menuFocus: menuFocus,
                onExpandedHeightChange: { newHeight in
                    if abs(newHeight - expandedHeaderHeight) > 0.5 {
                        expandedHeaderHeight = newHeight
                    }
                }
            )
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomArea
        }
        .onChange(of: model.notice) { _, newNotice in
            announceNotice(newNotice)
        }
    }

    private var background: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let mascotCenterY = proxy.safeAreaInsets.top
                + 2
                + ChatLayoutMetrics.expandedMascotHeight / 2
            ZStack {
                theme.background.color
                RadialGradient(
                    colors: [
                        theme.pinkGlowSoft.color.opacity(colorScheme == .dark ? 0.55 : 0.85),
                        theme.pinkGlow.color.opacity(colorScheme == .dark ? 0.22 : 0.28),
                        .clear
                    ],
                    center: .center,
                    startRadius: 4,
                    endRadius: width * 0.58
                )
                .frame(width: width * 1.5, height: width * 1.15)
                .position(x: width / 2, y: mascotCenterY)
            }
            .frame(width: width, height: proxy.size.height, alignment: .top)
        }
        .ignoresSafeArea()
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 18) {
                    ForEach(model.chat.messages) { message in
                        MessageBubbleView(
                            message: message,
                            containerWidth: screenWidth,
                            tone: model.activeTone,
                            onRetry: message.delivery == .busyUnsent
                                ? { model.retry(messageID: message.id) }
                                : nil
                        )
                        .id(message.id)
                    }
                }
                .padding(.horizontal, sideMargin)
                .padding(.top, expandedHeaderHeight + 8)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                let offsetY = geometry.contentOffset.y + geometry.contentInsets.top
                let visibleBottom = geometry.contentOffset.y
                    + geometry.containerSize.height
                    - geometry.contentInsets.bottom
                let distance = max(0, geometry.contentSize.height - visibleBottom)
                return ScrollMetrics(contentOffsetY: offsetY, distanceFromBottom: distance)
            } action: { _, metrics in
                if ChatLayoutMetrics.shouldClearFollowReply(
                    previousDistance: distanceFromBottom,
                    newDistance: metrics.distanceFromBottom
                ) {
                    followReply = false
                }
                distanceFromBottom = metrics.distanceFromBottom
                let collapsed = ChatLayoutMetrics.shouldCollapseHeader(
                    contentOffsetY: metrics.contentOffsetY,
                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                )
                guard collapsed != isHeaderCollapsed else { return }
                if reduceMotion {
                    isHeaderCollapsed = collapsed
                } else {
                    withAnimation(.snappy(duration: 0.2)) {
                        isHeaderCollapsed = collapsed
                    }
                }
            }
            .onChange(of: model.chat.messages.last?.id) { _, newID in
                guard let newID, let last = model.chat.messages.last else { return }
                if last.role == .user {
                    followReply = true
                    scroll(proxy, to: newID)
                } else if followReply
                            || ChatLayoutMetrics.shouldAutoScroll(
                                distanceFromBottom: distanceFromBottom,
                                sentByUser: false
                            ) {
                    followReply = false
                    scroll(proxy, to: newID)
                }
            }
            .onChange(of: model.activeAgentID) { _, _ in
                isHeaderCollapsed = false
                followReply = false
                if let lastID = model.chat.messages.last?.id {
                    scroll(proxy, to: lastID)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack {
            Spacer(minLength: 0)
            VStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(theme.secondaryText.color)
                    .accessibilityHidden(true)
                Text("Hermes is offline")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.primaryText.color)
                    .accessibilityAddTraits(.isHeader)
                Text("No live connection is available in this build. Calls, voice, attachments and live sessions are disabled. Nothing was sent or attempted.")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryText.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: 360)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(theme.surface.color)
                    .shadow(color: theme.shadow.color.opacity(0.08), radius: 16, x: 0, y: 6)
            )
            .padding(.horizontal, sideMargin + 8)
            Spacer(minLength: 0)
        }
        .padding(.top, expandedHeaderHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomArea: some View {
        VStack(spacing: 8) {
            if let notice = model.notice {
                noticeBanner(notice)
            }
            ComposerBar(model: model)
        }
        .padding(.horizontal, sideMargin)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: model.notice)
    }

    private func noticeBanner(_ notice: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.accentText(for: model.activeTone).color)
                .accessibilityHidden(true)
            Text(notice)
                .font(.footnote)
                .foregroundStyle(theme.primaryText.color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                model.dismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(theme.secondaryText.color)
                    .frame(width: ChatLayoutMetrics.hitTarget, height: ChatLayoutMetrics.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.leading, 14)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(theme.surface.color)
                .shadow(color: theme.shadow.color.opacity(0.10), radius: 10, x: 0, y: 4)
        )
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private func announceNotice(_ notice: String?) {
        guard let notice, !notice.isEmpty, notice != lastAnnouncedNotice else { return }
        lastAnnouncedNotice = notice
        AccessibilityNotification.Announcement(notice).post()
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: String) {
        if reduceMotion {
            proxy.scrollTo(id, anchor: .bottom)
        } else {
            withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo(id, anchor: .bottom)
            }
        }
    }
}
