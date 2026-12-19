#if DEBUG
import Foundation

/// Deterministic, typed fixture transport. No network, no clock, no randomness,
/// no delay. Identical inputs always produce identical outputs, and duplicate
/// client message IDs return the cached response without advancing sequence.
actor FixtureChatTransport: ChatTransport {
    private let scenario: FixtureScenario
    private var responsesByClientID: [String: TransportSendResponse] = [:]
    private var seqBySession: [SessionKey: Int] = [:]

    init(scenario: FixtureScenario) {
        self.scenario = scenario
    }

    func send(_ outgoing: OutgoingMessage) async -> TransportSendResponse {
        if let cached = responsesByClientID[outgoing.clientMessageID] {
            return cached
        }
        let response: TransportSendResponse
        switch scenario {
        case .busy:
            response = TransportSendResponse(
                result: .rejected(.sessionOwnerBusy),
                reply: nil
            )
        case .unconfirmed:
            response = TransportSendResponse(
                result: .rejected(.sessionOwnerUnconfirmed),
                reply: nil
            )
        case .standard:
            let nextSequence = (seqBySession[outgoing.session] ?? 0) + 1
            seqBySession[outgoing.session] = nextSequence
            let reply = ChatMessage(
                id: "fixture-reply-\(outgoing.clientMessageID)",
                role: .assistant,
                text: FixtureContent.replyText(for: outgoing.session, text: outgoing.text),
                timestamp: outgoing.timestamp.addingTimeInterval(1),
                delivery: .delivered
            )
            response = TransportSendResponse(
                result: .delivered(seq: nextSequence),
                reply: reply
            )
        }
        responsesByClientID[outgoing.clientMessageID] = response
        return response
    }
}
#endif
