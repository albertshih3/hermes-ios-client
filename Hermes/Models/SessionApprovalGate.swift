import Foundation

/// Immutable token captured when an approval offer is presented. A decision
/// must carry the exact session, epoch, RPC ID, presentation generation and
/// offer snapshot that were displayed; stale tokens are rejected without
/// consuming a newer offer.
struct ApprovalDecisionToken: Equatable, Sendable {
    let session: SessionKey
    let epoch: String
    let rpcRequestID: String
    let presentationGeneration: Int
    let offer: ApprovalOffer
}

struct PresentedApproval: Equatable, Sendable {
    let offer: ApprovalOffer
    let token: ApprovalDecisionToken
}

/// Combined replay + approval decision path for one explicit session bound to
/// one scope and conversation. Replay suppression and ApprovalCenter suspension
/// are driven together so approvals can never be acted on while reconciliation
/// is required. Decisions require a presentation token; there is no bare-ID
/// decision shortcut.
struct SessionApprovalGate: Equatable, Sendable {
    let session: SessionKey
    private(set) var replay: ReplayState
    private(set) var approvals: ApprovalCenter
    private(set) var lastGatewayReady: GatewayReadyOutcome?
    /// Incremented on suspension, recovery, disconnect and presentation
    /// changes; every previously presented token becomes stale.
    private(set) var presentationGeneration: Int = 0

    init(session: SessionKey) {
        self.session = session
        self.replay = ReplayState(session: session)
        self.approvals = ApprovalCenter()
    }

    var isSuspended: Bool {
        replay.needsReconciliation
            || approvals.isSuspended(
                scope: session.scope,
                conversationID: session.conversationID
            )
    }

    var activeApprovalIDs: [String] {
        activeApprovals().map(\.rpcRequestID)
    }

    func activeApprovals() -> [ApprovalOffer] {
        guard !isSuspended, let epoch = replay.epoch else { return [] }
        return approvals.activeOffers(
            for: session.scope,
            conversationID: session.conversationID,
            connectionEpoch: epoch
        )
    }

    /// Immutable presentation snapshots for the currently actionable offers.
    /// UI actions must capture and return one of these tokens.
    func presentedApprovals() -> [PresentedApproval] {
        guard !isSuspended, let epoch = replay.epoch else { return [] }
        return approvals.activeOffers(
            for: session.scope,
            conversationID: session.conversationID,
            connectionEpoch: epoch
        ).map { offer in
            PresentedApproval(
                offer: offer,
                token: ApprovalDecisionToken(
                    session: session,
                    epoch: epoch,
                    rpcRequestID: offer.rpcRequestID,
                    presentationGeneration: presentationGeneration,
                    offer: offer
                )
            )
        }
    }

    /// Captures a presentation token for a specific currently active offer.
    func decisionToken(for offer: ApprovalOffer) -> ApprovalDecisionToken? {
        guard !isSuspended, let epoch = replay.epoch else { return nil }
        guard let active = approvals.activeOffer(
            rpcRequestID: offer.rpcRequestID,
            connectionEpoch: epoch,
            scope: session.scope,
            conversationID: session.conversationID
        ), active == offer else { return nil }
        return ApprovalDecisionToken(
            session: session,
            epoch: epoch,
            rpcRequestID: offer.rpcRequestID,
            presentationGeneration: presentationGeneration,
            offer: active
        )
    }

    /// Applies `gateway.ready`, which only announces an opaque epoch. A new
    /// epoch withdraws every old approval key for this channel and suspends
    /// approvals until an authoritative recovery snapshot is applied.
    @discardableResult
    mutating func applyGatewayReady(epoch: String) -> GatewayReadyOutcome {
        let outcome = replay.applyGatewayReady(epoch: epoch)
        lastGatewayReady = outcome
        switch outcome {
        case .newEpoch(let previous, _):
            if let previous {
                approvals.withdrawAll(
                    connectionEpoch: previous,
                    scope: session.scope,
                    conversationID: session.conversationID
                )
            }
            suspendApprovals()
        case .sameEpoch:
            if replay.needsReconciliation {
                suspendApprovals()
            }
        }
        return outcome
    }

    /// Applies a normal replay response. Truncation, gaps, malformed batches
    /// and epoch mismatches suspend approvals; live open/closed entries are
    /// synced into approvals only while the channel is actionable.
    @discardableResult
    mutating func apply(_ batch: ReplayBatch) -> ReplayResult {
        let result = replay.apply(batch)
        switch result {
        case .applied(let applied):
            if replay.needsReconciliation {
                suspendApprovals()
            } else if let epoch = replay.epoch {
                var presentationChanged = false
                for request in applied.openedRequests {
                    if offerFromReplay(request, epoch: epoch) {
                        presentationChanged = true
                    }
                }
                for closedID in applied.closedRequestIDs {
                    if approvals.withdraw(
                        rpcRequestID: closedID,
                        connectionEpoch: epoch,
                        scope: session.scope,
                        conversationID: session.conversationID
                    ) {
                        presentationChanged = true
                    }
                }
                if presentationChanged {
                    invalidatePresentation()
                }
            }
        case .refetchRequired, .gap, .staleGeneration, .recoveryRejected, .malformedBatch:
            suspendApprovals()
        case .staleCursor:
            if replay.needsReconciliation {
                suspendApprovals()
            }
        }
        return result
    }

    /// Applies an explicit authoritative history-and-open-requests recovery.
    /// Only a covering, valid recovery snapshot clears suspension and replaces
    /// the channel's actionable approvals with the snapshot's offers. Every
    /// recovery invalidates previously presented decision tokens.
    @discardableResult
    mutating func applyRecovery(_ recovery: AuthoritativeRecovery) -> ReplayResult {
        let result = replay.applyRecovery(recovery)
        switch result {
        case .applied:
            // Replay.applyRecovery already validated every snapshot envelope.
            let offers: [ApprovalOffer] = recovery.openRequests.compactMap { request in
                guard case .approval(let offer) = request.payload else { return nil }
                return offer
            }
            approvals.reconcileAuthoritative(
                offers: offers,
                connectionEpoch: recovery.epoch,
                scope: session.scope,
                conversationID: session.conversationID
            )
            invalidatePresentation()
        default:
            suspendApprovals()
        }
        return result
    }

    /// Drops closed ids an authoritative snapshot no longer lists so the
    /// per-epoch closed set stays bounded.
    mutating func retainClosedPromptIDs(_ ids: Set<String>) {
        guard let epoch = replay.epoch else { return }
        approvals.retainClosed(
            connectionEpoch: epoch,
            scope: session.scope,
            conversationID: session.conversationID,
            ids: ids
        )
    }

    /// Offers one live approval request on the confirmed epoch while the gate
    /// is actionable. Presentation changes invalidate earlier tokens.
    @discardableResult
    mutating func offerLive(_ offer: ApprovalOffer) -> Bool {
        guard !isSuspended, let epoch = replay.epoch else { return false }
        let changed = approvals.offer(offer, connectionEpoch: epoch)
        if changed {
            invalidatePresentation()
        }
        return changed
    }

    /// Withdraws one live request by its outer RPC ID, for example after a
    /// `request.cancel` event. Withdrawal is safe in every state.
    @discardableResult
    mutating func withdrawLive(rpcRequestID: String) -> Bool {
        guard let epoch = replay.epoch else { return false }
        let changed = approvals.withdraw(
            rpcRequestID: rpcRequestID,
            connectionEpoch: epoch,
            scope: session.scope,
            conversationID: session.conversationID
        )
        if changed {
            invalidatePresentation()
        }
        return changed
    }

    /// Prepares a fresh socket: earlier decision tokens are invalidated,
    /// approvals are suspended until a covering read, and choices answered on
    /// the previous socket are forgotten while terminal resolutions remain.
    mutating func prepareNewSocket() {
        approvals.forgetAnsweredChoices()
        disconnect()
    }

    /// Disconnect closes active approvals and suppresses the channel until an
    /// authoritative recovery snapshot re-enables it.
    mutating func disconnect() {
        replay.disconnect()
        suspendApprovals()
    }

    /// The actual combined decision path. Requires the token captured when the
    /// offer was presented; stale session/epoch/generation/offer tokens are
    /// rejected without consuming any current offer.
    mutating func decide(
        token: ApprovalDecisionToken,
        choice: ApprovalChoice,
        now: Int
    ) -> ApprovalDecision {
        guard !replay.needsReconciliation, let epoch = replay.epoch else {
            return .rejected(.suspended)
        }
        guard !approvals.isSuspended(
            scope: session.scope,
            conversationID: session.conversationID
        ) else {
            return .rejected(.suspended)
        }
        guard token.session == session,
              token.epoch == epoch,
              token.presentationGeneration == presentationGeneration,
              token.rpcRequestID == token.offer.rpcRequestID,
              token.offer.scope == session.scope,
              token.offer.conversationID == session.conversationID
        else {
            return .rejected(.staleDecisionToken)
        }
        if let active = approvals.activeOffer(
            rpcRequestID: token.rpcRequestID,
            connectionEpoch: token.epoch,
            scope: session.scope,
            conversationID: session.conversationID
        ) {
            guard active == token.offer else {
                return .rejected(.staleDecisionToken)
            }
            return approvals.decide(
                rpcRequestID: token.rpcRequestID,
                choice: choice,
                connectionEpoch: token.epoch,
                scope: session.scope,
                conversationID: session.conversationID,
                now: now
            )
        }
        // No active offer for this token: return the canonical rejection
        // (alreadyResolved/notOffered/expired) without touching other offers.
        return approvals.decide(
            rpcRequestID: token.rpcRequestID,
            choice: choice,
            connectionEpoch: token.epoch,
            scope: session.scope,
            conversationID: session.conversationID,
            now: now
        )
    }

    private mutating func invalidatePresentation() {
        presentationGeneration += 1
    }

    private mutating func suspendApprovals() {
        approvals.suspend(
            scope: session.scope,
            conversationID: session.conversationID
        )
        invalidatePresentation()
    }

    private mutating func offerFromReplay(_ request: ServerRequest, epoch: String) -> Bool {
        guard request.hasValidEnvelope(for: session),
              case .approval(let offer) = request.payload
        else { return false }
        return approvals.offer(offer, connectionEpoch: epoch)
    }
}
