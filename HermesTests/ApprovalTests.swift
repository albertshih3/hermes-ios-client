import Testing
@testable import Hermes

struct ApprovalTests {
    private let scope = AccountScope(
        accountID: "account-a",
        origin: "origin-a",
        profileID: "profile-a",
        storedSessionID: "stored-a"
    )
    private let otherScope = AccountScope(
        accountID: "account-b",
        origin: "origin-b",
        profileID: "profile-a",
        storedSessionID: "stored-a"
    )
    private let epoch = "epoch-1"

    private func offer(
        rpcRequestID: String = "rpc-1",
        id: String = "approval-1",
        scope: AccountScope? = nil,
        conversationID: String = "conv-1",
        choices: [ApprovalChoice] = [.allowOnce, .deny],
        expiresAt: Int = 100
    ) -> ApprovalOffer {
        ApprovalOffer(
            id: id,
            rpcRequestID: rpcRequestID,
            scope: scope ?? self.scope,
            conversationID: conversationID,
            title: "Run fixture action",
            detail: "Fixture approval",
            choices: choices,
            expiresAt: expiresAt
        )
    }

    @Test func explicitAllowOnceResolvesAndDoubleTapIsRejected() {
        var center = ApprovalCenter()
        let offered = center.offer(offer(), connectionEpoch: epoch)
        #expect(offered)
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) != nil)

        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 10
        )
        #expect(decision == .accepted(rpcRequestID: "rpc-1", choice: .allowOnce))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == nil)
        #expect(center.resolution(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == .allowOnce)

        let secondTap = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 11
        )
        #expect(secondTap == .rejected(.alreadyResolved))
    }

    @Test func denyResolvesExplicitly() {
        var center = ApprovalCenter()
        _ = center.offer(offer(), connectionEpoch: epoch)
        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .deny,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 10
        )
        #expect(decision == .accepted(rpcRequestID: "rpc-1", choice: .deny))
        #expect(center.resolution(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == .deny)
    }

    @Test func choiceNotOfferedIsRejectedAndOfferStaysActive() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-deny", choices: [.deny]), connectionEpoch: epoch)
        let decision = center.decide(
            rpcRequestID: "rpc-deny",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 10
        )
        #expect(decision == .rejected(.choiceNotOffered))
        #expect(center.activeOffer(rpcRequestID: "rpc-deny", connectionEpoch: epoch, scope: scope) != nil)
        #expect(center.resolution(rpcRequestID: "rpc-deny", connectionEpoch: epoch, scope: scope) == nil)
    }

    @Test func wrongScopeConversationAndEpochAreRejected() {
        var center = ApprovalCenter()
        _ = center.offer(offer(), connectionEpoch: epoch)

        let wrongScope = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: otherScope,
            conversationID: "conv-1",
            now: 10
        )
        #expect(wrongScope == .rejected(.wrongScope))

        let wrongConversation = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-other",
            now: 10
        )
        #expect(wrongConversation == .rejected(.wrongConversation))

        let wrongEpoch = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: "epoch-2",
            scope: scope,
            conversationID: "conv-1",
            now: 10
        )
        #expect(wrongEpoch == .rejected(.wrongEpoch))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) != nil)
        #expect(center.activeOffers(for: scope, conversationID: "conv-1", connectionEpoch: epoch).count == 1)
        #expect(center.activeOffers(for: scope, conversationID: "conv-other", connectionEpoch: epoch).isEmpty)
    }

    @Test func expiryRejectsDecisionAndExpireCleansActiveOffers() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-early", expiresAt: 50), connectionEpoch: epoch)
        _ = center.offer(offer(rpcRequestID: "rpc-late", expiresAt: 500), connectionEpoch: epoch)

        let expiredDecision = center.decide(
            rpcRequestID: "rpc-early",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 50
        )
        #expect(expiredDecision == .rejected(.expired))
        #expect(center.isClosed(rpcRequestID: "rpc-early", connectionEpoch: epoch, scope: scope))
        #expect(center.activeOffer(rpcRequestID: "rpc-early", connectionEpoch: epoch, scope: scope) == nil)

        let repeated = center.decide(
            rpcRequestID: "rpc-early",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 51
        )
        #expect(repeated == .rejected(.alreadyResolved))

        _ = center.offer(offer(rpcRequestID: "rpc-expiring", expiresAt: 60), connectionEpoch: epoch)
        let expiredIDs = center.expire(now: 60)
        #expect(expiredIDs == ["rpc-expiring"])
        #expect(center.activeOffer(rpcRequestID: "rpc-expiring", connectionEpoch: epoch, scope: scope) == nil)
        #expect(center.activeOffer(rpcRequestID: "rpc-late", connectionEpoch: epoch, scope: scope) != nil)
    }

    @Test func unknownApprovalCannotBeAuthorized() {
        var center = ApprovalCenter()
        let decision = center.decide(
            rpcRequestID: "not-offered",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 0
        )
        #expect(decision == .rejected(.notOffered))
    }

    @Test func genericChatTextNeverAuthorizesAnOffer() {
        var center = ApprovalCenter()
        _ = center.offer(offer(), connectionEpoch: epoch)

        // There is no text authorization API on ApprovalCenter. Sending a chat
        // message whose body reads like approval is just fixture chat state.
        let key = SessionKey(scope: scope, conversationID: "conv-1")
        var chat = ChatState(sessionKey: key, connection: .fixtureOffline)
        chat.updateDraft("yes allow once forever")
        let outgoing = chat.beginSend(clientMessageID: "m1", now: .distantPast)
        #expect(outgoing?.text == "yes allow once forever")

        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) != nil)
        #expect(center.resolution(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == nil)
        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 20
        )
        #expect(decision == .accepted(rpcRequestID: "rpc-1", choice: .allowOnce))
    }

    @Test func duplicateOfferDoesNotReopenResolvedApproval() {
        var center = ApprovalCenter()
        let firstOffer = center.offer(offer(), connectionEpoch: epoch)
        #expect(firstOffer)
        _ = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 1
        )
        let duplicateOffer = center.offer(offer(), connectionEpoch: epoch)
        #expect(!duplicateOffer)
        #expect(center.resolution(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == .allowOnce)
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == nil)
    }

    @Test func withdrawRejectsAllowOnce() {
        var center = ApprovalCenter()
        _ = center.offer(offer(), connectionEpoch: epoch)
        let withdrawn = center.withdraw(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope)
        #expect(withdrawn)
        let secondWithdraw = center.withdraw(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope)
        #expect(!secondWithdraw)
        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 5
        )
        #expect(decision == .rejected(.alreadyResolved))
    }

    @Test func disconnectRejectsAllowOnceForActiveOffers() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-1"), connectionEpoch: epoch)
        center.disconnect()
        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 5
        )
        #expect(decision == .rejected(.alreadyResolved))
        #expect(center.activeOffers(for: scope, conversationID: "conv-1", connectionEpoch: epoch).isEmpty)

        var epochCenter = ApprovalCenter()
        _ = epochCenter.offer(offer(rpcRequestID: "rpc-old"), connectionEpoch: "epoch-old")
        _ = epochCenter.offer(offer(rpcRequestID: "rpc-new"), connectionEpoch: "epoch-new")
        epochCenter.disconnect(connectionEpoch: "epoch-old")
        #expect(epochCenter.activeOffer(rpcRequestID: "rpc-old", connectionEpoch: "epoch-old", scope: scope) == nil)
        #expect(epochCenter.activeOffer(rpcRequestID: "rpc-new", connectionEpoch: "epoch-new", scope: scope) != nil)
    }

    @Test func reconcileSnapshotWithoutOfferRejectsAllowOnce() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-1", id: "approval-1"), connectionEpoch: epoch)
        _ = center.offer(offer(rpcRequestID: "rpc-2", id: "approval-2"), connectionEpoch: epoch)

        // Authoritative refresh keeps rpc-1 and drops rpc-2.
        center.reconcile(openRequestIDs: ["rpc-1"], connectionEpoch: epoch, scope: scope)

        let missingDecision = center.decide(
            rpcRequestID: "rpc-2",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 5
        )
        #expect(missingDecision == .rejected(.alreadyResolved))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) != nil)

        let keptDecision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 6
        )
        #expect(keptDecision == .accepted(rpcRequestID: "rpc-1", choice: .allowOnce))
    }

    @Test func reconcileOnlyAffectsMatchingScopeAndEpoch() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-1", scope: scope), connectionEpoch: epoch)
        _ = center.offer(offer(rpcRequestID: "rpc-1", scope: otherScope), connectionEpoch: epoch)
        center.reconcile(openRequestIDs: [], connectionEpoch: epoch, scope: scope)
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == nil)
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: otherScope) != nil)
    }

    @Test func sameRPCIDStaysIndependentAcrossScopesAndEpochs() {
        var center = ApprovalCenter()
        let offeredA = center.offer(offer(rpcRequestID: "rpc-1", scope: scope), connectionEpoch: epoch)
        #expect(offeredA)
        let offeredB = center.offer(offer(rpcRequestID: "rpc-1", scope: otherScope), connectionEpoch: epoch)
        #expect(offeredB)
        #expect(center.activeOffers(for: scope, conversationID: "conv-1", connectionEpoch: epoch).count == 1)
        #expect(center.activeOffers(for: otherScope, conversationID: "conv-1", connectionEpoch: epoch).count == 1)

        let decisionA = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 1
        )
        #expect(decisionA == .accepted(rpcRequestID: "rpc-1", choice: .allowOnce))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: otherScope) != nil)

        let decisionB = center.decide(
            rpcRequestID: "rpc-1",
            choice: .deny,
            connectionEpoch: epoch,
            scope: otherScope,
            conversationID: "conv-1",
            now: 2
        )
        #expect(decisionB == .accepted(rpcRequestID: "rpc-1", choice: .deny))

        // After a server restart/new epoch the same RPC ID can be offered again.
        let restarted = center.offer(offer(rpcRequestID: "rpc-1", scope: scope), connectionEpoch: "epoch-2")
        #expect(restarted)
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: "epoch-2", scope: scope) != nil)
    }

    @Test func suspendInvalidatesPendingOffersAndRejectsDecisions() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-1"), connectionEpoch: epoch)
        center.suspend(scope: scope, conversationID: "conv-1")
        #expect(center.isSuspended(scope: scope, conversationID: "conv-1"))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == nil)

        // Offers received while suspended are not actionable.
        let suspendedOffer = center.offer(offer(rpcRequestID: "rpc-2"), connectionEpoch: epoch)
        #expect(!suspendedOffer)

        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 5
        )
        #expect(decision == .rejected(.suspended))

        // Authoritative snapshot re-offers the request and resumes the channel.
        center.reconcileAuthoritative(
            offers: [offer(rpcRequestID: "rpc-1")],
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1"
        )
        #expect(!center.isSuspended(scope: scope, conversationID: "conv-1"))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) != nil)
        let accepted = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 6
        )
        #expect(accepted == .accepted(rpcRequestID: "rpc-1", choice: .allowOnce))
    }

    @Test func reconcileAuthoritativeWithoutOfferWithdrawsPendingApproval() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-1"), connectionEpoch: epoch)
        center.suspend(scope: scope, conversationID: "conv-1")
        center.reconcileAuthoritative(
            offers: [],
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1"
        )
        #expect(!center.isSuspended(scope: scope, conversationID: "conv-1"))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == nil)
        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 5
        )
        #expect(decision == .rejected(.notOffered))
    }

    @Test func reconcileAuthoritativeEpochChangeWithdrawsOldKeyAndOffersNewKey() {
        var center = ApprovalCenter()
        _ = center.offer(offer(rpcRequestID: "rpc-1", id: "old"), connectionEpoch: "epoch-1")
        center.withdrawAll(connectionEpoch: "epoch-1", scope: scope, conversationID: "conv-1")
        center.suspend(scope: scope, conversationID: "conv-1")
        center.reconcileAuthoritative(
            offers: [offer(rpcRequestID: "rpc-1", id: "new")],
            connectionEpoch: "epoch-2",
            scope: scope,
            conversationID: "conv-1"
        )
        #expect(center.isClosed(rpcRequestID: "rpc-1", connectionEpoch: "epoch-1", scope: scope))
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: "epoch-1", scope: scope) == nil)
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: "epoch-2", scope: scope)?.id == "new")

        let oldDecision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: "epoch-1",
            scope: scope,
            conversationID: "conv-1",
            now: 5
        )
        #expect(oldDecision == .rejected(.alreadyResolved))
        let newDecision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: "epoch-2",
            scope: scope,
            conversationID: "conv-1",
            now: 6
        )
        #expect(newDecision == .accepted(rpcRequestID: "rpc-1", choice: .allowOnce))
    }

    @Test func duplicateSameKeyOfferWithChangedContentReplacesOldActionableOffer() {
        var center = ApprovalCenter()
        let original = offer(rpcRequestID: "rpc-1", id: "business-A", conversationID: "conv-1")
        let firstOffer = center.offer(original, connectionEpoch: epoch)
        #expect(firstOffer)

        // Identical duplicate is idempotent and keeps the same offer.
        let identicalDuplicate = center.offer(original, connectionEpoch: epoch)
        #expect(!identicalDuplicate)
        #expect(center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope) == original)

        // Same scope/epoch/RPC key with changed business ID/content must not
        // silently retain the previous actionable offer.
        let changed = ApprovalOffer(
            id: "business-B",
            rpcRequestID: "rpc-1",
            scope: scope,
            conversationID: "conv-1",
            title: "Changed approval",
            detail: "New business request content",
            choices: [.allowOnce, .deny],
            expiresAt: 100
        )
        let replaced = center.offer(changed, connectionEpoch: epoch)
        #expect(replaced)
        let active = center.activeOffer(rpcRequestID: "rpc-1", connectionEpoch: epoch, scope: scope)
        #expect(active == changed)
        #expect(active?.id == "business-B")
        #expect(active != original)

        let decision = center.decide(
            rpcRequestID: "rpc-1",
            choice: .allowOnce,
            connectionEpoch: epoch,
            scope: scope,
            conversationID: "conv-1",
            now: 10
        )
        #expect(decision == .accepted(rpcRequestID: "rpc-1", choice: .allowOnce))
    }
}
