import Foundation

/// Typed transport failure. Fixture models only; no speculative wire schema.
/// `rpcCode` is an application RPC error code (for example 4090), not an HTTP status.
struct TransportError: Error, Equatable, Sendable {
    let rpcCode: Int?
    let code: String?
}

/// Normalized session-owner failure classification.
enum SessionOwnershipOutcome: Equatable, Sendable {
    case sessionOwnerBusy
    case sessionOwnerUnconfirmed
    case unknown(rpcCode: Int?, code: String?)
}

/// What the client is allowed to do with a failed send.
///
/// - `unsent`: the server definitively rejected the send because another owner
///   holds the session (only RPC 4090 with `SESSION_OWNER_BUSY`). The message is
///   visibly not sent; manual retry is allowed, automatic retry never is.
/// - `unconfirmed`: every other failure, including 4090 with an unconfirmed,
///   missing, or unknown reason. Delivery may have happened, so no retry of any
///   kind is allowed until a replay/reconcile resolves the state.
enum DeliveryDisposition: Equatable, Sendable {
    case delivered
    case unsent(manualRetryAllowed: Bool, automaticRetryAllowed: Bool)
    case unconfirmed(manualRetryAllowed: Bool, automaticRetryAllowed: Bool)
}

enum OwnershipPolicy {
    static let busyRPC = 4090
    static let busyCode = "SESSION_OWNER_BUSY"
    static let unconfirmedCode = "SESSION_OWNER_UNCONFIRMED"

    static func classify(rpcCode: Int?, code: String?) -> SessionOwnershipOutcome {
        if rpcCode == busyRPC, code == busyCode {
            return .sessionOwnerBusy
        }
        if code == unconfirmedCode {
            return .sessionOwnerUnconfirmed
        }
        return .unknown(rpcCode: rpcCode, code: code)
    }

    static func classify(_ error: TransportError) -> SessionOwnershipOutcome {
        classify(rpcCode: error.rpcCode, code: error.code)
    }

    /// Only 4090 + SESSION_OWNER_BUSY is definitively unsent. Every other failure
    /// is unconfirmed and must never be retried (automatically or manually).
    static func disposition(for outcome: SessionOwnershipOutcome) -> DeliveryDisposition {
        switch outcome {
        case .sessionOwnerBusy:
            return .unsent(manualRetryAllowed: true, automaticRetryAllowed: false)
        case .sessionOwnerUnconfirmed, .unknown:
            return .unconfirmed(manualRetryAllowed: false, automaticRetryAllowed: false)
        }
    }
}
