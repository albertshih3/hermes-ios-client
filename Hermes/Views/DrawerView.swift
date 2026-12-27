import SwiftUI

/// Minimal functional drawer: active identity and a rounded checked list of
/// fixture agents. Pink glow is stronger here than on the chat surface.
struct DrawerView: View {
    let model: AppModel
    let screenWidth: CGFloat
    var closeFocus: AccessibilityFocusState<Bool>.Binding

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showSignOutConfirmation = false
    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var drawerWidth: CGFloat {
        min(screenWidth * 0.82, 330)
    }

    private var isAccessibilitySize: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                identityHeader
                    .padding(.top, 12)

                #if DEBUG
                if model.isFixtureMode {
                    DebugModeBadge(compact: isAccessibilitySize)
                        .padding(.top, 12)
                }
                #endif

                if !model.agents.isEmpty {
                    agentList
                        .padding(.top, 26)
                } else {
                    liveCard
                        .padding(.top, 26)
                }

                Text(model.drawerFooterText)
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryText.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 24)
                    .padding(.bottom, 16)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .frame(width: drawerWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(drawerBackground)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(theme.hairline.color.opacity(0.6))
                .frame(width: 0.75)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) {
            model.closeDrawer()
        }
        .sheet(
            isPresented: Binding(
                get: { model.isConnectSheetPresented },
                set: { isPresented in
                    if !isPresented { model.closeConnectSheet() }
                }
            )
        ) {
            ConnectSheet(
                model: model,
                initialAddress: model.live.prefillAddress ?? "",
                initialCloudflare: model.live.prefillCloudflare
            )
        }
    }

    private var drawerBackground: some View {
        ZStack {
            theme.drawerBackground.color
            RadialGradient(
                colors: [
                    theme.pinkGlow.color.opacity(colorScheme == .dark ? 0.55 : 0.85),
                    theme.pinkGlowSoft.color.opacity(colorScheme == .dark ? 0.35 : 0.55),
                    .clear
                ],
                center: .topLeading,
                startRadius: 6,
                endRadius: drawerWidth * 1.35
            )
            RadialGradient(
                colors: [
                    theme.pinkGlow.color.opacity(colorScheme == .dark ? 0.30 : 0.50),
                    .clear
                ],
                center: .bottomTrailing,
                startRadius: 10,
                endRadius: drawerWidth * 1.1
            )
        }
        .ignoresSafeArea()
    }

    private var identityHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            MascotView(tone: model.activeTone, width: 44, height: 48, animates: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.headerTitle)
                    .font(.headline)
                    .foregroundStyle(theme.primaryText.color)
                    .lineLimit(isAccessibilitySize ? 3 : 2)
                    .minimumScaleFactor(isAccessibilitySize ? 1.0 : 0.85)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(model.drawerSubtitle)
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryText.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button {
                model.closeDrawer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(theme.primaryText.color)
                    .frame(width: ChatLayoutMetrics.hitTarget, height: ChatLayoutMetrics.hitTarget)
                    .background(Circle().fill(theme.surface.color.opacity(0.85)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close menu")
            .accessibilityFocused(closeFocus)
        }
    }

    private var agentList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("AGENTS")
                .font(.caption.weight(.semibold))
                .tracking(1.2)
                .foregroundStyle(theme.secondaryText.color)
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                ForEach(Array(model.agents.enumerated()), id: \.element.id) { index, agent in
                    if index > 0 {
                        Rectangle()
                            .fill(theme.hairline.color.opacity(0.8))
                            .frame(height: 0.75)
                            .padding(.leading, 64)
                    }
                    AgentRow(
                        agent: agent,
                        isSelected: model.activeAgentID == agent.id,
                        theme: theme,
                        isAccessibilitySize: isAccessibilitySize
                    ) {
                        model.selectAgent(agent.id)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(theme.surface.color.opacity(0.94))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(theme.hairline.color.opacity(0.8), lineWidth: 0.75)
            }
            .shadow(color: theme.shadow.color.opacity(0.08), radius: 14, x: 0, y: 6)
        }
    }

    private var liveCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.isSignedIn {
                Text("Signed in")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.primaryText.color)
                if let origin = model.signedInOrigin {
                    Text(origin)
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let loaded = model.liveLastLoadedText {
                    Text("Last loaded \(loaded)")
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Read-only history of the main chat. Messages are not sent.")
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryText.color)
                    .fixedSize(horizontal: false, vertical: true)
                if let failure = model.liveFailure {
                    Text(failure.message)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(theme.warning.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(failure.message)
                }
                if model.isOpeningLiveChat {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Opening…")
                            .font(.footnote)
                            .foregroundStyle(theme.secondaryText.color)
                    }
                }
                VStack(spacing: 8) {
                    if model.hasLoadedLiveHistory {
                        drawerActionButton("Refresh", prominent: true) {
                            Task { await model.refreshLiveChat() }
                        }
                        .disabled(model.isOpeningLiveChat)
                    } else {
                        drawerActionButton("Open chat", prominent: true) {
                            Task { await model.openLiveChat() }
                        }
                        .disabled(model.isOpeningLiveChat)
                    }
                    if model.isOpeningLiveChat {
                        drawerActionButton("Cancel") {
                            Task { await model.cancelOpen() }
                        }
                    }
                    Button(role: .destructive) {
                        showSignOutConfirmation = true
                    } label: {
                        Text("Sign out")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.warning.color)
                            .frame(maxWidth: .infinity, minHeight: ChatLayoutMetrics.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text("Connect to Hermes")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.primaryText.color)
                Text(UnavailableCopy.connectCard)
                    .font(.footnote)
                    .foregroundStyle(theme.secondaryText.color)
                    .fixedSize(horizontal: false, vertical: true)
                drawerActionButton("Connect", prominent: true) {
                    model.openConnectSheet()
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(theme.surface.color.opacity(0.92))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(theme.hairline.color.opacity(0.8), lineWidth: 0.75)
        }
        .confirmationDialog(
            "Sign out?",
            isPresented: $showSignOutConfirmation,
            titleVisibility: .visible
        ) {
            Button("Sign out", role: .destructive) {
                Task { await model.signOut() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device will forget the saved sign-in.")
        }
    }

    private func drawerActionButton(
        _ title: String,
        prominent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(prominent ? theme.onAccent.color : theme.primaryText.color)
                .frame(maxWidth: .infinity, minHeight: ChatLayoutMetrics.hitTarget)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(prominent ? theme.accent(for: .plum).color : theme.background.color)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AgentRow: View {
    let agent: AgentProfile
    let isSelected: Bool
    let theme: HermesTheme
    let isAccessibilitySize: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                MascotView(tone: agent.tone, width: 32, height: 36, animates: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(theme.primaryText.color)
                        .lineLimit(isAccessibilitySize ? 2 : 1)
                        .minimumScaleFactor(isAccessibilitySize ? 1.0 : 0.8)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(agent.tagline)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText.color)
                        .lineLimit(isAccessibilitySize ? 4 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(
                        isSelected
                            ? theme.accent(for: agent.tone).color
                            : theme.secondaryText.color.opacity(0.55)
                    )
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minHeight: ChatLayoutMetrics.drawerRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(agent.displayName). \(agent.tagline)")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
    }
}
