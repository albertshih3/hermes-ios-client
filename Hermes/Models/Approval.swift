import Foundation

/// The only two choices an approval offer may present: allow once or deny.
/// There is no "always" or free-form authorization path.
enum ApprovalChoice: String, CaseIterable, Equatable, Sendable, Codable {
    case allowOnce = "allow_once"
    case deny = "deny"
}

struct ApprovalOffer: Equatable, Sendable, Identifiable {
    let id: String
    /// RPC request identifier that answers must reference.
    let rpcRequestID: String
    let scope: AccountScope
    let conversationID: String
    let title: String
    let detail: String
    let choices: [ApprovalChoice]
    /// Optional expiry. `nil` means the server manages the request lifetime.
    let expiresAt: Int?
    /// False when the request supplied no command or only whitespace, so the
    /// description is shown instead and the UI must not present it as a command.
    let hasCommand: Bool
    /// Escaped machine/backend the command will run on, when supplied.
    let runsOn: String?

    init(
        id: String,
        rpcRequestID: String,
        scope: AccountScope,
        conversationID: String,
        title: String,
        detail: String,
        choices: [ApprovalChoice],
        expiresAt: Int? = nil,
        hasCommand: Bool = true,
        runsOn: String? = nil
    ) {
        self.id = id
        self.rpcRequestID = rpcRequestID
        self.scope = scope
        self.conversationID = conversationID
        self.title = title
        self.detail = detail
        self.choices = choices
        self.expiresAt = expiresAt
        self.hasCommand = hasCommand
        self.runsOn = runsOn
    }
}

/// Approval identity is scoped by account scope, conversation, connection epoch
/// and RPC request ID so the same ID in another scope, conversation or epoch is
/// independent even when one center is shared.
struct ApprovalKey: Hashable, Sendable {
    let scope: AccountScope
    let conversationID: String
    let connectionEpoch: String
    let rpcRequestID: String
}

private struct ApprovalChannel: Hashable, Sendable {
    let scope: AccountScope
    let conversationID: String
}

enum ApprovalRejection: Equatable, Sendable {
    case notOffered
    case wrongScope
    case wrongConversation
    case wrongEpoch
    case choiceNotOffered
    case alreadyResolved
    case expired
    case suspended
    case staleDecisionToken
}

enum ApprovalDecision: Equatable, Sendable {
    case accepted(rpcRequestID: String, choice: ApprovalChoice)
    case rejected(ApprovalRejection)
}

/// Pure approval state machine. Authorization happens only by choosing one of
/// the explicit choices on an active offer for the matching scope, epoch and
/// conversation. Generic chat text has no path into this type.
struct ApprovalCenter: Equatable, Sendable {
    private var active: [ApprovalKey: ApprovalOffer] = [:]
    private var resolved: [ApprovalKey: ApprovalChoice] = [:]
    private var closed: Set<ApprovalKey> = []
    private var suspendedChannels: Set<ApprovalChannel> = []

    init() {}

    func isSuspended(scope: AccountScope, conversationID: String) -> Bool {
        suspendedChannels.contains(ApprovalChannel(scope: scope, conversationID: conversationID))
    }

    /// Suspends a channel after truncation, gap, epoch mismatch or disconnect.
    /// Offers awaiting a decision are invalidated (removed without being marked
    /// resolved) so an authoritative snapshot must explicitly re-offer them.
    /// All decisions on the channel are rejected with `.suspended` until then.
    mutating func suspend(scope: AccountScope, conversationID: String) {
        let channel = ApprovalChannel(scope: scope, conversationID: conversationID)
        suspendedChannels.insert(channel)
        let pendingKeys = active.keys.filter { key in
            key.scope == scope && key.conversationID == conversationID
        }
        for key in pendingKeys {
            active.removeValue(forKey: key)
        }
    }

    /// Registers an explicitly offered approval for a connection epoch. Offers
    /// with no supported choices or an empty RPC request ID are ignored.
    /// Duplicate keys do not reset an active, resolved or withdrawn approval.
    @discardableResult
    mutating func offer(_ offer: ApprovalOffer, connectionEpoch: String) -> Bool {
        let allowed = Set(ApprovalChoice.allCases)
        guard !offer.rpcRequestID.isEmpty,
              !offer.choices.isEmpty,
              offer.choices.allSatisfy({ allowed.contains($0) })
        else {
            return false
        }
        if isSuspended(scope: offer.scope, conversationID: offer.conversationID) {
            return false
        }
        let key = ApprovalKey(
            scope: offer.scope,
            conversationID: offer.conversationID,
            connectionEpoch: connectionEpoch,
            rpcRequestID: offer.rpcRequestID
        )
        if let existing = active[key] {
            if existing == offer {
                return false
            }
            // Same key with changed business identity/content must not silently
            // retain the previous actionable offer. Replace it deterministically;
            // callers invalidate presentation tokens for changed offers.
            active[key] = offer
            return true
        }
        if resolved[key] != nil || closed.contains(key) {
            return false
        }
        active[key] = offer
        return true
    }

    func activeOffer(
        rpcRequestID: String,
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String
    ) -> ApprovalOffer? {
        let key = ApprovalKey(
            scope: scope,
            conversationID: conversationID,
            connectionEpoch: connectionEpoch,
            rpcRequestID: rpcRequestID
        )
        return active[key]
    }

    func activeOffers(
        for scope: AccountScope,
        conversationID: String,
        connectionEpoch: String
    ) -> [ApprovalOffer] {
        active.compactMap { key, offer in
            guard key.scope == scope,
                  key.conversationID == conversationID,
                  key.connectionEpoch == connectionEpoch,
                  offer.conversationID == conversationID
            else { return nil }
            return offer
        }
        .sorted { $0.rpcRequestID < $1.rpcRequestID }
    }

    func resolution(
        rpcRequestID: String,
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String
    ) -> ApprovalChoice? {
        let key = ApprovalKey(
            scope: scope,
            conversationID: conversationID,
            connectionEpoch: connectionEpoch,
            rpcRequestID: rpcRequestID
        )
        return resolved[key]
    }

    func isClosed(
        rpcRequestID: String,
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String
    ) -> Bool {
        let key = ApprovalKey(
            scope: scope,
            conversationID: conversationID,
            connectionEpoch: connectionEpoch,
            rpcRequestID: rpcRequestID
        )
        return closed.contains(key) || resolved[key] != nil
    }

    /// Clears choices recorded by explicit client answers so a reconnect can
    /// re-present a still-open request. Server-resolved and withdrawn keys stay
    /// closed because they live in the separate closed set.
    mutating func forgetAnsweredChoices() {
        resolved.removeAll()
    }

    /// Keeps only closed keys in the current epoch that an authoritative
    /// snapshot still lists, bounding the closed set and dropping old epochs.
    mutating func retainClosed(
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String,
        ids: Set<String>
    ) {
        closed = Set(closed.filter { key in
            guard key.scope == scope,
                  key.conversationID == conversationID
            else { return true }
            return key.connectionEpoch == connectionEpoch && ids.contains(key.rpcRequestID)
        })
    }

    /// Withdraws an active offer, for example after `request.cancel` or a replay
    /// resolution event. A withdrawn approval can never be answered.
    @discardableResult
    mutating func withdraw(
        rpcRequestID: String,
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String
    ) -> Bool {
        let key = ApprovalKey(
            scope: scope,
            conversationID: conversationID,
            connectionEpoch: connectionEpoch,
            rpcRequestID: rpcRequestID
        )
        guard active.removeValue(forKey: key) != nil else { return false }
        closed.insert(key)
        return true
    }

    /// Withdraws every active offer for one epoch/scope/conversation, for
    /// example when an epoch change invalidates old keys.
    mutating func withdrawAll(
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String
    ) {
        let keys = active.keys.filter { key in
            key.connectionEpoch == connectionEpoch
                && key.scope == scope
                && key.conversationID == conversationID
        }
        for key in keys {
            active.removeValue(forKey: key)
            closed.insert(key)
        }
    }

    /// Reconciles one channel against an authoritative open-request snapshot:
    /// old-epoch and missing offers are withdrawn, snapshot offers are offered
    /// (unless already resolved/closed), and the channel is unsuspended.
    mutating func reconcileAuthoritative(
        offers: [ApprovalOffer],
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String
    ) {
        let allowed = Set(ApprovalChoice.allCases)
        var expected: [String: ApprovalOffer] = [:]
        for offer in offers where offer.scope == scope && offer.conversationID == conversationID {
            guard !offer.rpcRequestID.isEmpty,
                  !offer.choices.isEmpty,
                  offer.choices.allSatisfy({ allowed.contains($0) })
            else { continue }
            if expected[offer.rpcRequestID] == nil {
                expected[offer.rpcRequestID] = offer
            }
        }

        let channelActiveKeys = active.keys.filter { key in
            key.scope == scope && key.conversationID == conversationID
        }
        for key in channelActiveKeys {
            if key.connectionEpoch != connectionEpoch || expected[key.rpcRequestID] == nil {
                active.removeValue(forKey: key)
                closed.insert(key)
            }
        }
        for (rpcRequestID, offer) in expected {
            let key = ApprovalKey(
                scope: scope,
                conversationID: conversationID,
                connectionEpoch: connectionEpoch,
                rpcRequestID: rpcRequestID
            )
            if let existing = active[key] {
                if existing != offer {
                    // Replace changed content rather than retaining a stale actionable offer.
                    active[key] = offer
                }
                continue
            }
            if resolved[key] != nil || closed.contains(key) {
                continue
            }
            active[key] = offer
        }
        suspendedChannels.remove(ApprovalChannel(scope: scope, conversationID: conversationID))
    }

    /// Reconciles active offers for one scope/epoch against an authoritative
    /// open-request snapshot. Any active offer missing from the snapshot is
    /// withdrawn and becomes non-actionable.
    mutating func reconcile(
        openRequestIDs: Set<String>,
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String
    ) {
        let staleKeys = active.keys.filter {
            $0.connectionEpoch == connectionEpoch
                && $0.scope == scope
                && $0.conversationID == conversationID
                && !openRequestIDs.contains($0.rpcRequestID)
        }
        for key in staleKeys {
            active.removeValue(forKey: key)
            closed.insert(key)
        }
    }

    /// Closes all active offers, for example on disconnect.
    mutating func disconnect() {
        for key in active.keys {
            closed.insert(key)
        }
        active.removeAll()
    }

    /// Disconnects one channel: closes its active offers and suspends it until
    /// an authoritative recovery snapshot re-enables it.
    mutating func disconnect(scope: AccountScope, conversationID: String) {
        let keys = active.keys.filter { key in
            key.scope == scope && key.conversationID == conversationID
        }
        for key in keys {
            active.removeValue(forKey: key)
            closed.insert(key)
        }
        suspendedChannels.insert(ApprovalChannel(scope: scope, conversationID: conversationID))
    }

    /// Closes active offers bound to one connection epoch.
    mutating func disconnect(connectionEpoch: String) {
        let keys = active.keys.filter { $0.connectionEpoch == connectionEpoch }
        for key in keys {
            active.removeValue(forKey: key)
            closed.insert(key)
        }
    }

    /// Expires offers whose deadline has been reached and returns their RPC IDs.
    @discardableResult
    mutating func expire(now: Int) -> [String] {
        let expiredKeys = active.filter { offer in
            guard let expiresAt = offer.value.expiresAt else { return false }
            return now >= expiresAt
        }.map(\.key)
        for key in expiredKeys {
            active.removeValue(forKey: key)
            closed.insert(key)
        }
        return expiredKeys.map(\.rpcRequestID).sorted()
    }

    /// Applies a tap on an explicit once/deny choice of an active offer.
    mutating func decide(
        rpcRequestID: String,
        choice: ApprovalChoice,
        connectionEpoch: String,
        scope: AccountScope,
        conversationID: String,
        now: Int
    ) -> ApprovalDecision {
        let channel = ApprovalChannel(scope: scope, conversationID: conversationID)
        if suspendedChannels.contains(channel) {
            return .rejected(.suspended)
        }
        let key = ApprovalKey(
            scope: scope,
            conversationID: conversationID,
            connectionEpoch: connectionEpoch,
            rpcRequestID: rpcRequestID
        )
        if resolved[key] != nil || closed.contains(key) {
            return .rejected(.alreadyResolved)
        }
        guard let offer = active[key] else {
            if active.keys.contains(where: {
                $0.rpcRequestID == rpcRequestID
                    && $0.connectionEpoch == connectionEpoch
                    && $0.scope != scope
            }) {
                return .rejected(.wrongScope)
            }
            if active.keys.contains(where: {
                $0.rpcRequestID == rpcRequestID
                    && $0.connectionEpoch == connectionEpoch
                    && $0.scope == scope
                    && $0.conversationID != conversationID
            }) {
                return .rejected(.wrongConversation)
            }
            if active.keys.contains(where: {
                $0.rpcRequestID == rpcRequestID
                    && $0.scope == scope
                    && $0.conversationID == conversationID
                    && $0.connectionEpoch != connectionEpoch
            }) {
                return .rejected(.wrongEpoch)
            }
            return .rejected(.notOffered)
        }
        guard offer.scope == scope else {
            return .rejected(.wrongScope)
        }
        guard offer.conversationID == conversationID else {
            return .rejected(.wrongConversation)
        }
        if let expiresAt = offer.expiresAt, now >= expiresAt {
            active.removeValue(forKey: key)
            closed.insert(key)
            return .rejected(.expired)
        }
        guard offer.choices.contains(choice) else {
            return .rejected(.choiceNotOffered)
        }
        active.removeValue(forKey: key)
        resolved[key] = choice
        return .accepted(rpcRequestID: rpcRequestID, choice: choice)
    }
}
