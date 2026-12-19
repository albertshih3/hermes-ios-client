import Foundation

/// Transport boundary. State and UI depend on this protocol; the only concrete
/// implementation available in this slice is the DEBUG-only deterministic
/// fixture transport. There is no network transport.
protocol ChatTransport: Sendable {
    func send(_ outgoing: OutgoingMessage) async -> TransportSendResponse
}
