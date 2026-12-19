import SwiftUI

/// Floating 60pt rounded composer: paperclip, mic when empty, send while
/// typing. Unavailable live actions explain themselves instead of pretending.
struct ComposerBar: View {
    let model: AppModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var isFocused: Bool
    @State private var appliedInitialFocus = false
    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var draftBinding: Binding<String> {
        Binding(
            get: { model.chat.draft },
            set: { model.updateDraft($0) }
        )
    }

    private var placeholder: String {
        ComposerPlaceholder.text(
            agentName: model.activeAgent?.displayName,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

    private var trimmedIsEmpty: Bool {
        model.chat.trimmedDraft.isEmpty
    }

    var body: some View {
        HStack(spacing: 2) {
            Button {
                model.attachmentTapped()
            } label: {
                Image(systemName: "paperclip")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(theme.secondaryText.color)
                    .frame(width: ChatLayoutMetrics.hitTarget, height: ChatLayoutMetrics.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Attachments unavailable")
            .accessibilityHint(UnavailableCopy.attachments)

            ZStack(alignment: .leading) {
                if model.chat.draft.isEmpty {
                    Text(placeholder)
                        .font(.body)
                        .foregroundStyle(theme.secondaryText.color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: draftBinding, axis: .vertical)
                    .font(.body)
                    .foregroundStyle(theme.primaryText.color)
                    .lineLimit(1...4)
                    .focused($isFocused)
                    .submitLabel(.send)
                    .onSubmit {
                        model.sendDraft()
                    }
                    .padding(.vertical, 8)
                    .accessibilityLabel("Message")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if trimmedIsEmpty {
                Button {
                    model.microphoneTapped()
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.secondaryText.color)
                        .frame(width: ChatLayoutMetrics.hitTarget, height: ChatLayoutMetrics.hitTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Live audio unavailable")
                .accessibilityHint(UnavailableCopy.liveAudio)
            } else {
                Button {
                    model.sendDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(theme.onAccent.color)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(theme.accent(for: model.activeTone).color))
                        .frame(width: ChatLayoutMetrics.hitTarget, height: ChatLayoutMetrics.hitTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send message")
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: ChatLayoutMetrics.composerHeight)
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(theme.surface.color)
                .overlay {
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .stroke(theme.hairline.color.opacity(0.7), lineWidth: 0.75)
                }
                .shadow(color: theme.shadow.color.opacity(0.12), radius: 14, x: 0, y: 6)
        )
        .task {
            guard model.initialFocusComposer, !appliedInitialFocus else { return }
            appliedInitialFocus = true
            try? await Task.sleep(nanoseconds: 350_000_000)
            isFocused = true
        }
    }
}
