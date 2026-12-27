import Foundation

enum ConnectionStatus: Equatable, Sendable {
    case disconnected
    case fixtureOffline
    case liveReadOnly
}

/// Outgoing message handed to a transport. State never performs transport work.
struct OutgoingMessage: Equatable, Sendable {
    let clientMessageID: String
    let session: SessionKey
    let text: String
    let timestamp: Date
}

enum SendResult: Equatable, Sendable {
    case delivered(seq: Int)
    case rejected(SessionOwnershipOutcome)
}

struct TransportSendResponse: Equatable, Sendable {
    let result: SendResult
    let reply: ChatMessage?

    init(result: SendResult, reply: ChatMessage? = nil) {
        self.result = result
        self.reply = reply
    }
}

/// Pure chat state reducer. Transport responses are applied as values; nothing
/// here performs I/O or scheduling.
struct ChatState: Equatable, Sendable {
    var sessionKey: SessionKey?
    var agent: AgentProfile?
    var messages: [ChatMessage] = []
    var draft: String = ""
    var connection: ConnectionStatus = .disconnected
    var pendingClientIDs: Set<String> = []
    var inlineNotice: String?

    init(sessionKey: SessionKey? = nil, agent: AgentProfile? = nil, connection: ConnectionStatus = .disconnected) {
        self.sessionKey = sessionKey
        self.agent = agent
        self.connection = connection
    }

    var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Send is only possible in the explicit DEBUG fixture-offline mode.
    var canSend: Bool {
        connection == .fixtureOffline && sessionKey != nil && !trimmedDraft.isEmpty
    }

    /// The composer shows the send control while there is any typed text, even
    /// when the session is disconnected, so the tap can explain why nothing is
    /// sent rather than silently doing nothing.
    var composerShowsSend: Bool {
        !trimmedDraft.isEmpty
    }

    mutating func updateDraft(_ text: String) {
        draft = text
    }

    /// Starts a send in fixture-offline mode. Production disconnected state
    /// never creates an outgoing message and explains honestly.
    mutating func beginSend(clientMessageID: String, now: Date) -> OutgoingMessage? {
        if connection == .liveReadOnly {
            inlineNotice = UnavailableCopy.readOnlySend
            return nil
        }
        guard connection == .fixtureOffline, let key = sessionKey else {
            inlineNotice = "Not connected. Nothing was sent."
            return nil
        }
        let text = trimmedDraft
        guard !text.isEmpty else { return nil }
        guard !pendingClientIDs.contains(clientMessageID) else { return nil }
        guard !messages.contains(where: { $0.id == clientMessageID }) else { return nil }
        // Manually sending the restored busy text supersedes the old busy bubble
        // so the same text cannot remain separately retryable.
        if let busyIndex = messages.firstIndex(where: {
            $0.role == .user && $0.delivery == .busyUnsent && $0.text == text
        }) {
            messages[busyIndex] = messages[busyIndex].withDelivery(.failed)
        }
        let message = ChatMessage(
            id: clientMessageID,
            role: .user,
            text: text,
            timestamp: now,
            delivery: .pending
        )
        messages.append(message)
        pendingClientIDs.insert(clientMessageID)
        draft = ""
        inlineNotice = nil
        return OutgoingMessage(clientMessageID: clientMessageID, session: key, text: text, timestamp: now)
    }

    /// Applies a transport response by value, mapping ownership failures to
    /// visible delivery states and never auto-retrying.
    mutating func applySendResponse(_ response: TransportSendResponse, clientMessageID: String) {
        pendingClientIDs.remove(clientMessageID)
        switch response.result {
        case .delivered:
            updateDelivery(.delivered, for: clientMessageID)
        case .rejected(let outcome):
            switch OwnershipPolicy.disposition(for: outcome) {
            case .delivered:
                updateDelivery(.delivered, for: clientMessageID)
            case .unsent:
                updateDelivery(.busyUnsent, for: clientMessageID)
                inlineNotice = "Not sent: another session owns this send. Nothing was retried."
                // Confirmed-busy is definitely unsent, so restore the text for a
                // manual retry when the composer is otherwise empty.
                if trimmedDraft.isEmpty,
                   let message = messages.first(where: { $0.id == clientMessageID }) {
                    draft = message.text
                }
            case .unconfirmed:
                updateDelivery(.unconfirmed, for: clientMessageID)
                inlineNotice = "Delivery unconfirmed. Nothing was retried; replay will reconcile."
            }
        }
        if let reply = response.reply {
            appendUnique(reply)
        }
    }

    mutating func updateDelivery(_ delivery: MessageDelivery, for messageID: String) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages[index] = messages[index].withDelivery(delivery)
    }

    /// Appends a message unless its stable ID is already present.
    @discardableResult
    mutating func appendUnique(_ message: ChatMessage) -> Bool {
        guard !messages.contains(where: { $0.id == message.id }) else { return false }
        messages.append(message)
        return true
    }

    mutating func setNotice(_ notice: String?) {
        inlineNotice = notice
    }

    /// Manual retry for a confirmed-busy (definitely unsent) message. Never
    /// available for unconfirmed or unknown delivery outcomes.
    mutating func beginRetry(
        of messageID: String,
        clientMessageID: String,
        now: Date
    ) -> OutgoingMessage? {
        if connection == .liveReadOnly {
            inlineNotice = UnavailableCopy.readOnlySend
            return nil
        }
        guard connection == .fixtureOffline, let key = sessionKey else {
            inlineNotice = "Not connected. Nothing was sent."
            return nil
        }
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].role == .user,
              messages[index].delivery == .busyUnsent
        else { return nil }
        guard !pendingClientIDs.contains(clientMessageID),
              !messages.contains(where: { $0.id == clientMessageID })
        else { return nil }
        let text = messages[index].text
        messages[index] = messages[index].withDelivery(.failed)
        let retry = ChatMessage(
            id: clientMessageID,
            role: .user,
            text: text,
            timestamp: now,
            delivery: .pending
        )
        messages.append(retry)
        pendingClientIDs.insert(clientMessageID)
        if trimmedDraft == text {
            draft = ""
        }
        inlineNotice = nil
        return OutgoingMessage(
            clientMessageID: clientMessageID,
            session: key,
            text: text,
            timestamp: now
        )
    }
}
