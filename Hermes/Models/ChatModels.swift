import Foundation

/// Stable visual identity for an agent: color family and mascot silhouette shape.
enum AgentTone: String, Hashable, Sendable, Codable, CaseIterable {
    case plum
    case mintTeal
    case citrusOrange
}

/// Fixture-only agent profile model. Sample profiles live exclusively in
/// DEBUG-only fixture content, never in Release.
struct AgentProfile: Equatable, Sendable, Identifiable {
    let id: String
    let displayName: String
    let tone: AgentTone
    let tagline: String
}

enum MessageRole: Equatable, Sendable {
    case user
    case assistant
}

/// Delivery state of a transcript message. Only fixture outcomes are modeled.
enum MessageDelivery: Equatable, Sendable {
    case delivered
    case pending
    case busyUnsent
    case unconfirmed
    case failed
}

struct ChatMessage: Equatable, Sendable, Identifiable {
    let id: String
    let role: MessageRole
    let text: String
    let timestamp: Date
    let delivery: MessageDelivery

    init(
        id: String,
        role: MessageRole,
        text: String,
        timestamp: Date,
        delivery: MessageDelivery = .delivered
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.delivery = delivery
    }

    func withDelivery(_ delivery: MessageDelivery) -> ChatMessage {
        ChatMessage(id: id, role: role, text: text, timestamp: timestamp, delivery: delivery)
    }
}

/// Accessibility actions exposed by a message. Only a confirmed-busy
/// (definitely unsent) message exposes Retry; pending, unconfirmed, failed and
/// delivered messages do not.
enum MessageAccessibilityAction: String, Equatable, Sendable {
    case retrySend
}

extension ChatMessage {
    var availableAccessibilityActions: [MessageAccessibilityAction] {
        delivery == .busyUnsent ? [.retrySend] : []
    }
}

/// Composer placeholder rules shared by the view and tests. The disconnected
/// state always says "Not connected"; fixture agents shorten to "Message" at
/// accessibility sizes so the placeholder is not truncated.
enum ComposerPlaceholder {
    static func text(agentName: String?, isAccessibilitySize: Bool) -> String {
        guard let agentName else { return "Not connected" }
        return isAccessibilitySize ? "Message" : "Message \(agentName)"
    }

    static func text(agentName: String?, isReadOnly: Bool, isAccessibilitySize: Bool) -> String {
        if isReadOnly { return "Read-only" }
        return text(agentName: agentName, isAccessibilitySize: isAccessibilitySize)
    }
}

/// Bubble timestamp text. Same-day messages keep the existing time-only appearance;
/// older messages add the date.
enum MessageTimestampText {
    static func text(
        for timestamp: Date,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String {
        if calendar.isDate(timestamp, inSameDayAs: now) {
            return timestamp.formatted(
                Date.FormatStyle(
                    date: .omitted,
                    time: .shortened,
                    locale: locale,
                    calendar: calendar,
                    timeZone: calendar.timeZone
                )
            )
        }
        return timestamp.formatted(
            Date.FormatStyle(
                date: .abbreviated,
                time: .shortened,
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
        )
    }
}
