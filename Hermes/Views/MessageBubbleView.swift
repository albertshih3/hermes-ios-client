import SwiftUI

struct MessageBubbleView: View {
    let message: ChatMessage
    let containerWidth: CGFloat
    let tone: AgentTone
    var onRetry: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    private var theme: HermesTheme { .palette(for: colorScheme) }

    private var isUser: Bool {
        message.role == .user
    }

    private var maxWidth: CGFloat {
        ChatLayoutMetrics.bubbleMaxWidth(for: message.role, containerWidth: containerWidth)
    }

    private var bubbleColor: Color {
        isUser ? theme.accent(for: tone).color : theme.assistantBubble.color
    }

    private var textColor: Color {
        isUser ? theme.onAccent.color : theme.primaryText.color
    }

    private var bubbleShape: UnevenRoundedRectangle {
        if isUser {
            return UnevenRoundedRectangle(
                topLeadingRadius: 22,
                bottomLeadingRadius: 22,
                bottomTrailingRadius: 8,
                topTrailingRadius: 22,
                style: .continuous
            )
        }
        return UnevenRoundedRectangle(
            topLeadingRadius: 22,
            bottomLeadingRadius: 8,
            bottomTrailingRadius: 22,
            topTrailingRadius: 22,
            style: .continuous
        )
    }

    private var timeText: String {
        MessageTimestampText.text(
            for: message.timestamp,
            now: Date(),
            calendar: .current,
            locale: .current
        )
    }

    private var deliveryText: String? {
        switch message.delivery {
        case .delivered:
            return nil
        case .pending:
            return "Sending…"
        case .busyUnsent:
            return "Not sent · session busy"
        case .unconfirmed:
            return "Unconfirmed · not retried"
        case .failed:
            return "Not sent"
        }
    }

    private var deliveryIsWarning: Bool {
        switch message.delivery {
        case .busyUnsent, .unconfirmed, .failed:
            return true
        case .delivered, .pending:
            return false
        }
    }

    private var speakerName: String {
        isUser ? "You" : "Assistant"
    }

    private var metadataAccessibilityText: String {
        var parts = ["Sent at \(timeText)"]
        if let deliveryText {
            parts.append(deliveryText)
        }
        return parts.joined(separator: ". ")
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if isUser {
                Spacer(minLength: 0)
            }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 5) {
                Text(message.text)
                    .font(.body)
                    .foregroundStyle(textColor)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityLabel("\(speakerName): \(message.text)")
                    .padding(.horizontal, 15)
                    .padding(.vertical, 11)
                    .background(bubbleShape.fill(bubbleColor))
                    .overlay {
                        if !isUser {
                            bubbleShape
                                .stroke(theme.hairline.color.opacity(0.55), lineWidth: 0.75)
                        }
                    }
                    .frame(maxWidth: maxWidth, alignment: isUser ? .trailing : .leading)

                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        if let deliveryText {
                            Text(deliveryText)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(deliveryIsWarning ? theme.warning.color : theme.secondaryText.color)
                        }
                        Text(timeText)
                            .font(.caption2)
                            .foregroundStyle(theme.secondaryText.color)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(metadataAccessibilityText)

                    if message.availableAccessibilityActions.contains(.retrySend), let onRetry {
                        Button(action: onRetry) {
                            Text("Retry")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(theme.accentText(for: tone).color)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .stroke(theme.accentText(for: tone).color, lineWidth: 1)
                                )
                                .frame(minWidth: ChatLayoutMetrics.hitTarget, minHeight: ChatLayoutMetrics.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Retry send")
                        .accessibilityHint("Resends this message manually because it was confirmed unsent.")
                    }
                }
                .padding(.horizontal, 4)
            }
            if !isUser {
                Spacer(minLength: 0)
            }
        }
    }
}
