import Foundation
@testable import Hermes

/// Test-target-only helper: feeds scripted JSON into a `GatewayConversation`
/// and records outgoing JSON frames. It is never compiled into the app target.
final class RecordingGatewayTransport {
    private(set) var recorded: [String] = []

    func record(_ effects: [GatewayEffect]) {
        for effect in effects {
            if case .send(let text, _) = effect {
                recorded.append(text)
            }
        }
    }

    @discardableResult
    func deliver(
        _ json: String,
        to conversation: inout GatewayConversation,
        on socket: SocketID
    ) -> [GatewayEffect] {
        let effects = conversation.receive(json, on: socket)
        record(effects)
        return effects
    }

    @discardableResult
    func deliver(
        _ json: String,
        to lookup: inout BotChatLookup,
        on socket: SocketID
    ) -> [GatewayEffect] {
        let effects = lookup.receive(json, on: socket)
        record(effects)
        return effects
    }

    @discardableResult
    func deliver(
        _ json: String,
        to conversation: inout AuthorityConversation,
        on socket: SocketID
    ) -> [GatewayEffect] {
        let effects = conversation.receive(json, on: socket)
        record(effects)
        return effects
    }
}
