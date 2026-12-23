import Foundation
import Testing
@testable import Hermes

struct SessionApprovalGateTests {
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
    private var session: SessionKey {
        SessionKey(scope: scope, conversationID: "conv-1")
    }

    private func makeGate(conversationID: String = "conv-1") -> SessionApprovalGate {
        SessionApprovalGate(session: SessionKey(scope: scope, conversationID: conversationID))
    }

    private func request(
        _ rpcID: String,
        offerID: String? = nil,
        title: String = "Approve fixture action",
        detail: String = "Deterministic test offer",
        scope: AccountScope? = nil,
        conversationID: String = "conv-1",
        choices: [ApprovalChoice] = [.allowOnce, .deny]
    ) -> ServerRequest {
        let requestScope = scope ?? self.scope
        let offer = ApprovalOffer(
            id: offerID ?? "business-\(rpcID)",
            rpcRequestID: rpcID,
            scope: requestScope,
            conversationID: conversationID,
            title: title,
            detail: detail,
            choices: choices,
            expiresAt: 1_000
        )
        return ServerRequest(
            id: rpcID,
            scope: requestScope,
            conversationID: conversationID,
            payload: .approval(offer)
        )
    }

    private func requestEntry(
        _ id: String,
        seq: Int,
        epoch: String,
        rpcID: String = "req-1",
        title: String = "Approve fixture action"
    ) -> StreamEntry {
        StreamEntry(
            id: id,
            epoch: epoch,
            seq: seq,
            payload: .serverRequest(request(rpcID, title: title))
        )
    }

    private func recovery(
        epoch: String,
        latestSeq: Int,
        entries: [StreamEntry] = [],
        openRequests: [ServerRequest],
        session: SessionKey? = nil
    ) -> AuthoritativeRecovery {
        AuthoritativeRecovery(
            session: session ?? self.session,
            epoch: epoch,
            latestSeq: latestSeq,
            entries: entries,
            openRequests: openRequests
        )
    }

    private func presentedToken(
        _ gate: SessionApprovalGate,
        rpcRequestID: String
    ) -> ApprovalDecisionToken? {
        gate.presentedApprovals()
            .first { $0.offer.rpcRequestID == rpcRequestID }?
            .token
    }

    private func decideFresh(
        _ gate: inout SessionApprovalGate,
        rpcRequestID: String,
        choice: ApprovalChoice = .allowOnce,
        now: Int
    ) -> ApprovalDecision {
        guard let token = presentedToken(gate, rpcRequestID: rpcRequestID) else {
            return .rejected(.staleDecisionToken)
        }
        return gate.decide(token: token, choice: choice, now: now)
    }

    @Test func presentedTokenIsRequiredAndAcceptedOnce() {
        var gate = makeGate()
        let readyOutcome = gate.applyGatewayReady(epoch: epoch)
        #expect(readyOutcome == .newEpoch(previous: nil, epoch: epoch))
        #expect(gate.isSuspended)
        #expect(gate.presentedApprovals().isEmpty)

        let recoveryResult = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1")])
        )
        guard case .applied = recoveryResult else {
            Issue.record("Expected covering recovery to apply")
            return
        }
        #expect(!gate.isSuspended)
        #expect(gate.activeApprovalIDs == ["req-1"])
        let presented = gate.presentedApprovals()
        #expect(presented.count == 1)
        guard let token = presented.first?.token else {
            Issue.record("Expected a presented approval token")
            return
        }
        #expect(token.session == gate.session)
        #expect(token.epoch == epoch)
        #expect(token.rpcRequestID == "req-1")
        #expect(token.presentationGeneration == gate.presentationGeneration)
        #expect(token.offer == presented.first?.offer)

        let accepted = gate.decide(token: token, choice: .allowOnce, now: 2)
        #expect(accepted == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
        let duplicate = gate.decide(token: token, choice: .allowOnce, now: 3)
        #expect(duplicate == .rejected(.alreadyResolved))
        #expect(gate.activeApprovalIDs.isEmpty)
    }

    @Test func delayedTokenFromEpochACannotAuthorizeReplacementSameRPCIDInEpochB() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: "epoch-A")
        _ = gate.applyRecovery(
            recovery(
                epoch: "epoch-A",
                latestSeq: 1,
                openRequests: [request("req-1", title: "A", detail: "first offer")]
            )
        )
        guard let tokenA = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token A")
            return
        }
        #expect(tokenA.offer.title == "A")

        _ = gate.applyGatewayReady(epoch: "epoch-B")
        let recoveryB = gate.applyRecovery(
            recovery(
                epoch: "epoch-B",
                latestSeq: 1,
                openRequests: [request("req-1", title: "B", detail: "second offer")]
            )
        )
        guard case .applied = recoveryB else {
            Issue.record("Expected epoch B recovery")
            return
        }
        #expect(gate.activeApprovalIDs == ["req-1"])
        #expect(gate.activeApprovals().first?.title == "B")

        // Delayed tap carrying A's immutable token must be rejected without
        // consuming the current B offer.
        let delayedA = gate.decide(token: tokenA, choice: .allowOnce, now: 1)
        #expect(delayedA == .rejected(.staleDecisionToken))
        #expect(gate.activeApprovalIDs == ["req-1"])
        #expect(gate.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: "epoch-B", scope: scope, conversationID: "conv-1") == nil)
        #expect(gate.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: "epoch-A", scope: scope, conversationID: "conv-1") == nil)

        guard let tokenB = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected fresh token B")
            return
        }
        #expect(tokenB.presentationGeneration > tokenA.presentationGeneration)
        #expect(tokenB.offer.title == "B")

        let acceptedB = gate.decide(token: tokenB, choice: .allowOnce, now: 2)
        #expect(acceptedB == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
        let duplicateB = gate.decide(token: tokenB, choice: .allowOnce, now: 3)
        #expect(duplicateB == .rejected(.alreadyResolved))
        #expect(gate.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: "epoch-B", scope: scope, conversationID: "conv-1") == .allowOnce)
        #expect(gate.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: "epoch-A", scope: scope, conversationID: "conv-1") == nil)
        #expect(gate.approvals.isClosed(rpcRequestID: "req-1", connectionEpoch: "epoch-A", scope: scope, conversationID: "conv-1"))
    }

    @Test func changedSameKeyOfferReplacesOldAndInvalidatesOldToken() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        _ = gate.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 1,
                openRequests: [request("req-1", offerID: "business-A", title: "A")]
            )
        )
        guard let tokenA = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token A")
            return
        }

        // Same key (scope/epoch/RPC ID) with changed business ID/title/content.
        let changedRecovery = gate.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 2,
                openRequests: [request("req-1", offerID: "business-B", title: "B", detail: "changed")]
            )
        )
        guard case .applied = changedRecovery else {
            Issue.record("Expected changed recovery to apply")
            return
        }
        let active = gate.activeApprovals()
        #expect(active.count == 1)
        #expect(active.first?.id == "business-B")
        #expect(active.first?.title == "B")
        #expect(gate.presentationGeneration > tokenA.presentationGeneration)

        let staleA = gate.decide(token: tokenA, choice: .allowOnce, now: 1)
        #expect(staleA == .rejected(.staleDecisionToken))
        #expect(gate.activeApprovals().first?.id == "business-B")
        #expect(gate.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: epoch, scope: scope, conversationID: "conv-1") == nil)

        let freshB = decideFresh(&gate, rpcRequestID: "req-1", now: 2)
        #expect(freshB == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
    }

    @Test func sameEpochDisconnectAndRecoveryInvalidateOldTokens() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        _ = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1", title: "A")])
        )
        guard let tokenA = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token A")
            return
        }

        gate.disconnect()
        #expect(gate.isSuspended)
        #expect(gate.presentedApprovals().isEmpty)
        let duringSuspension = gate.decide(token: tokenA, choice: .allowOnce, now: 1)
        #expect(duringSuspension == .rejected(.suspended))

        let recovered = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1", title: "A")])
        )
        guard case .applied = recovered else {
            Issue.record("Expected same-epoch recovery")
            return
        }
        #expect(!gate.isSuspended)
        #expect(gate.activeApprovalIDs == ["req-1"])

        let staleAfterReconnect = gate.decide(token: tokenA, choice: .allowOnce, now: 2)
        #expect(staleAfterReconnect == .rejected(.staleDecisionToken))
        #expect(gate.activeApprovalIDs == ["req-1"])

        guard let tokenB = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected fresh token after reconnect")
            return
        }
        #expect(tokenB.presentationGeneration > tokenA.presentationGeneration)
        let accepted = gate.decide(token: tokenB, choice: .deny, now: 3)
        #expect(accepted == .accepted(rpcRequestID: "req-1", choice: .deny))
        let duplicate = gate.decide(token: tokenB, choice: .deny, now: 4)
        #expect(duplicate == .rejected(.alreadyResolved))
    }

    @Test func crossSessionDelayedTokenCannotTargetNewRequest() {
        var gateA = makeGate(conversationID: "conv-1")
        var gateB = makeGate(conversationID: "conv-2")
        _ = gateA.applyGatewayReady(epoch: epoch)
        _ = gateB.applyGatewayReady(epoch: epoch)
        _ = gateA.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 1,
                openRequests: [request("req-1", title: "A", conversationID: "conv-1")],
                session: SessionKey(scope: scope, conversationID: "conv-1")
            )
        )
        _ = gateB.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 1,
                openRequests: [request("req-1", title: "B", conversationID: "conv-2")],
                session: SessionKey(scope: scope, conversationID: "conv-2")
            )
        )
        guard let tokenA = presentedToken(gateA, rpcRequestID: "req-1") else {
            Issue.record("Expected token A")
            return
        }
        #expect(tokenA.session == gateA.session)
        #expect(tokenA.session != gateB.session)

        // Delayed cross-session tap with A's token cannot target B's request.
        let crossSession = gateB.decide(token: tokenA, choice: .allowOnce, now: 1)
        #expect(crossSession == .rejected(.staleDecisionToken))
        #expect(gateB.activeApprovalIDs == ["req-1"])
        #expect(
            gateB.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: epoch, scope: scope, conversationID: "conv-2")
                == nil
        )
        #expect(gateA.activeApprovalIDs == ["req-1"])

        // Fresh B token still works exactly once.
        guard let tokenB = presentedToken(gateB, rpcRequestID: "req-1") else {
            Issue.record("Expected fresh token B")
            return
        }
        let acceptedB = gateB.decide(token: tokenB, choice: .allowOnce, now: 2)
        #expect(acceptedB == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
        let duplicateB = gateB.decide(token: tokenB, choice: .allowOnce, now: 3)
        #expect(duplicateB == .rejected(.alreadyResolved))
    }

    @Test func truncationThenSameCursorAndContiguousBatchesStayDisabledUntilCoveringSnapshot() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        let initialRecovery = gate.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 2,
                entries: [
                    requestEntry("e1", seq: 1, epoch: epoch, rpcID: "req-1"),
                    requestEntry("e2", seq: 2, epoch: epoch, rpcID: "req-2")
                ],
                openRequests: [request("req-1"), request("req-2")]
            )
        )
        guard case .applied = initialRecovery else {
            Issue.record("Expected initial recovery")
            return
        }
        guard let tokenReq1 = presentedToken(gate, rpcRequestID: "req-1"),
              let tokenReq2 = presentedToken(gate, rpcRequestID: "req-2")
        else {
            Issue.record("Expected initial tokens")
            return
        }
        #expect(gate.activeApprovalIDs == ["req-1", "req-2"])

        // Truncated at 10: disabled and tokens invalidated by suspension.
        let truncatedResult = gate.apply(
            ReplayBatch(epoch: epoch, latestSeq: 10, truncated: true, entries: [])
        )
        #expect(truncatedResult == .refetchRequired(reason: .truncated, epoch: epoch))
        #expect(gate.isSuspended)
        #expect(gate.activeApprovalIDs.isEmpty)
        #expect(gate.presentedApprovals().isEmpty)
        let decideAfterTruncation = gate.decide(token: tokenReq2, choice: .allowOnce, now: 1)
        #expect(decideAfterTruncation == .rejected(.suspended))

        // Same-cursor empty batch with no snapshot must not re-enable.
        let sameCursorResult = gate.apply(ReplayBatch(epoch: epoch, latestSeq: 2, entries: []))
        guard case .applied(let sameCursorApplied) = sameCursorResult else {
            Issue.record("Expected same-cursor no-op")
            return
        }
        #expect(!sameCursorApplied.openRequestsActionable)
        #expect(gate.isSuspended)
        let decideAfterSameCursor = gate.decide(token: tokenReq2, choice: .allowOnce, now: 2)
        #expect(decideAfterSameCursor == .rejected(.suspended))

        // Contiguous batch to 3 with no snapshot still disabled.
        let contiguousResult = gate.apply(
            ReplayBatch(
                epoch: epoch,
                latestSeq: 3,
                entries: [
                    StreamEntry(
                        id: "e3",
                        epoch: epoch,
                        seq: 3,
                        payload: .event(.agentActivity("still working"))
                    )
                ]
            )
        )
        guard case .applied(let contiguousApplied) = contiguousResult else {
            Issue.record("Expected contiguous batch")
            return
        }
        #expect(!contiguousApplied.openRequestsActionable)
        #expect(gate.isSuspended)
        let decideAfterContiguous = gate.decide(token: tokenReq2, choice: .allowOnce, now: 3)
        #expect(decideAfterContiguous == .rejected(.suspended))

        // Recovery to 3 does not cover high-water 10: still disabled.
        let incompleteResult = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 3, openRequests: [request("req-2")])
        )
        #expect(
            incompleteResult
                == .recoveryRejected(.incompleteCoverage(requiredSeq: 10, receivedSeq: 3))
        )
        #expect(gate.isSuspended)
        let decideAfterIncomplete = gate.decide(token: tokenReq2, choice: .allowOnce, now: 4)
        #expect(decideAfterIncomplete == .rejected(.suspended))

        // Covering snapshot at 10: old tokens are stale, fresh snapshot token works.
        let coveringResult = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 10, openRequests: [request("req-2")])
        )
        guard case .applied(let coveringApplied) = coveringResult else {
            Issue.record("Expected covering recovery")
            return
        }
        #expect(coveringApplied.openRequestsActionable)
        #expect(!gate.isSuspended)
        #expect(gate.activeApprovalIDs == ["req-2"])
        let staleReq2 = gate.decide(token: tokenReq2, choice: .allowOnce, now: 5)
        #expect(staleReq2 == .rejected(.staleDecisionToken))
        let staleReq1 = gate.decide(token: tokenReq1, choice: .allowOnce, now: 5)
        #expect(staleReq1 == .rejected(.staleDecisionToken))
        #expect(gate.activeApprovalIDs == ["req-2"])
        let accepted = decideFresh(&gate, rpcRequestID: "req-2", now: 6)
        #expect(accepted == .accepted(rpcRequestID: "req-2", choice: .allowOnce))
        let removedDecision = decideFresh(&gate, rpcRequestID: "req-1", now: 7)
        #expect(removedDecision == .rejected(.staleDecisionToken))
    }

    @Test func everyGapShapeSuspendsCombinedDecisionAndSameEpochReadyDoesNotReenable() {
        struct GapCase {
            let name: String
            let batch: ReplayBatch
            let highWater: Int
        }
        let cases: [GapCase] = [
            GapCase(
                name: "leading",
                batch: ReplayBatch(
                    epoch: epoch,
                    latestSeq: 4,
                    entries: [
                        StreamEntry(
                            id: "e4",
                            epoch: epoch,
                            seq: 4,
                            payload: .event(.agentActivity("x"))
                        )
                    ]
                ),
                highWater: 4
            ),
            GapCase(
                name: "internal",
                batch: ReplayBatch(
                    epoch: epoch,
                    latestSeq: 5,
                    entries: [
                        StreamEntry(id: "e2", epoch: epoch, seq: 2, payload: .event(.agentActivity("a"))),
                        StreamEntry(id: "e4", epoch: epoch, seq: 4, payload: .event(.agentActivity("b")))
                    ]
                ),
                highWater: 5
            ),
            GapCase(
                name: "tail",
                batch: ReplayBatch(
                    epoch: epoch,
                    latestSeq: 5,
                    entries: [
                        StreamEntry(id: "e2", epoch: epoch, seq: 2, payload: .event(.agentActivity("a")))
                    ]
                ),
                highWater: 5
            ),
            GapCase(
                name: "empty",
                batch: ReplayBatch(epoch: epoch, latestSeq: 5, entries: []),
                highWater: 5
            )
        ]

        for gapCase in cases {
            var gate = makeGate()
            _ = gate.applyGatewayReady(epoch: epoch)
            _ = gate.applyRecovery(
                recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1")])
            )
            guard let token = presentedToken(gate, rpcRequestID: "req-1") else {
                Issue.record("Expected token for gap case \(gapCase.name)")
                continue
            }
            let cursorBefore = gate.replay.cursor
            let gapResult = gate.apply(gapCase.batch)
            guard case .gap = gapResult else {
                Issue.record("Expected gap for \(gapCase.name)")
                continue
            }
            #expect(gate.replay.cursor == cursorBefore, "gap case \(gapCase.name)")
            #expect(gate.isSuspended, "gap case \(gapCase.name)")
            #expect(gate.activeApprovalIDs.isEmpty, "gap case \(gapCase.name)")
            let blocked = gate.decide(token: token, choice: .allowOnce, now: 1)
            #expect(blocked == .rejected(.suspended), "gap case \(gapCase.name)")

            // Same-epoch gateway.ready announces no sequence/snapshot and never clears.
            let ready = gate.applyGatewayReady(epoch: epoch)
            #expect(ready == .sameEpoch(needsReconciliation: true), "gap case \(gapCase.name)")
            #expect(gate.isSuspended, "gap case \(gapCase.name)")
            let stillBlocked = gate.decide(token: token, choice: .allowOnce, now: 2)
            #expect(stillBlocked == .rejected(.suspended), "gap case \(gapCase.name)")

            // Recovery below high-water stays disabled.
            let incomplete = gate.applyRecovery(
                recovery(epoch: epoch, latestSeq: gapCase.highWater - 1, openRequests: [request("req-1")])
            )
            #expect(
                incomplete
                    == .recoveryRejected(
                        .incompleteCoverage(
                            requiredSeq: gapCase.highWater,
                            receivedSeq: gapCase.highWater - 1
                        )
                    ),
                "gap case \(gapCase.name)"
            )
            #expect(gate.isSuspended, "gap case \(gapCase.name)")

            // Covering snapshot re-enables with a fresh token; old token is stale.
            let recovered = gate.applyRecovery(
                recovery(epoch: epoch, latestSeq: gapCase.highWater, openRequests: [request("req-1")])
            )
            guard case .applied = recovered else {
                Issue.record("Expected covering recovery for \(gapCase.name)")
                continue
            }
            #expect(!gate.isSuspended, "gap case \(gapCase.name)")
            let staleToken = gate.decide(token: token, choice: .allowOnce, now: 3)
            #expect(staleToken == .rejected(.staleDecisionToken), "gap case \(gapCase.name)")
            let accepted = decideFresh(&gate, rpcRequestID: "req-1", now: 4)
            #expect(
                accepted == .accepted(rpcRequestID: "req-1", choice: .allowOnce),
                "gap case \(gapCase.name)"
            )
        }
    }

    @Test func replayResolutionClosesApprovalAndOpenedEntryPresentsFreshToken() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        _ = gate.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 2,
                entries: [
                    requestEntry("e1", seq: 1, epoch: epoch, rpcID: "req-1"),
                    requestEntry("e2", seq: 2, epoch: epoch, rpcID: "req-2")
                ],
                openRequests: [request("req-1"), request("req-2")]
            )
        )
        guard let tokenReq1 = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token req-1")
            return
        }
        #expect(gate.activeApprovalIDs == ["req-1", "req-2"])

        // A normal replay resolution event closes req-1 and invalidates tokens.
        let closeResult = gate.apply(
            ReplayBatch(
                epoch: epoch,
                latestSeq: 3,
                entries: [
                    StreamEntry(
                        id: "e3",
                        epoch: epoch,
                        seq: 3,
                        payload: .event(.requestResolved(requestID: "req-1"))
                    )
                ]
            )
        )
        guard case .applied = closeResult else {
            Issue.record("Expected resolution replay")
            return
        }
        #expect(gate.activeApprovalIDs == ["req-2"])
        let closedTokenDecision = gate.decide(token: tokenReq1, choice: .allowOnce, now: 1)
        #expect(closedTokenDecision == .rejected(.staleDecisionToken))
        #expect(gate.activeApprovalIDs == ["req-2"])

        // A normal replay request entry opens req-3 and presents a fresh token.
        let openResult = gate.apply(
            ReplayBatch(
                epoch: epoch,
                latestSeq: 4,
                entries: [
                    StreamEntry(
                        id: "e4",
                        epoch: epoch,
                        seq: 4,
                        payload: .serverRequest(request("req-3"))
                    )
                ]
            )
        )
        guard case .applied = openResult else {
            Issue.record("Expected open request replay")
            return
        }
        #expect(gate.activeApprovalIDs == ["req-2", "req-3"])
        let accepted = decideFresh(&gate, rpcRequestID: "req-3", now: 2)
        #expect(accepted == .accepted(rpcRequestID: "req-3", choice: .allowOnce))
        #expect(gate.activeApprovalIDs == ["req-2"])
    }

    @Test func malformedBatchSuspendsCombinedDecision() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        _ = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1")])
        )
        guard let token = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token")
            return
        }
        let malformed = gate.apply(
            ReplayBatch(epoch: epoch, latestSeq: -1, entries: [])
        )
        #expect(malformed == .malformedBatch(.negativeLatestSeq))
        #expect(gate.isSuspended)
        #expect(gate.activeApprovalIDs.isEmpty)
        #expect(gate.replay.cursor == StreamCursor(epoch: epoch, lastSeq: 1))
        let blocked = gate.decide(token: token, choice: .allowOnce, now: 1)
        #expect(blocked == .rejected(.suspended))

        let recovered = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1")])
        )
        guard case .applied = recovered else {
            Issue.record("Expected recovery after malformed batch")
            return
        }
        let stale = gate.decide(token: token, choice: .allowOnce, now: 2)
        #expect(stale == .rejected(.staleDecisionToken))
        let fresh = decideFresh(&gate, rpcRequestID: "req-1", now: 3)
        #expect(fresh == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
    }

    @Test func epochMismatchSuspendsAndLateRecoveryIsDiscarded() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: "epoch-B")
        _ = gate.applyRecovery(
            recovery(epoch: "epoch-B", latestSeq: 0, openRequests: [request("req-1")])
        )
        guard let token = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token")
            return
        }
        #expect(gate.activeApprovalIDs == ["req-1"])

        let staleBatch = gate.apply(
            ReplayBatch(
                epoch: "epoch-A",
                latestSeq: 4,
                entries: [requestEntry("old", seq: 4, epoch: "epoch-A", rpcID: "req-old")]
            )
        )
        #expect(staleBatch == .staleGeneration(currentEpoch: "epoch-B", receivedEpoch: "epoch-A"))
        #expect(gate.isSuspended)
        #expect(gate.replay.cursor == StreamCursor(epoch: "epoch-B", lastSeq: 0))
        let blocked = gate.decide(token: token, choice: .allowOnce, now: 1)
        #expect(blocked == .rejected(.suspended))

        let lateRecovery = gate.applyRecovery(
            recovery(epoch: "epoch-A", latestSeq: 4, openRequests: [request("req-old")])
        )
        #expect(
            lateRecovery
                == .recoveryRejected(.staleGeneration(currentEpoch: "epoch-B", receivedEpoch: "epoch-A"))
        )
        #expect(gate.isSuspended)
        let stillBlocked = gate.decide(token: token, choice: .allowOnce, now: 2)
        #expect(stillBlocked == .rejected(.suspended))

        let otherSession = SessionKey(scope: scope, conversationID: "conv-2")
        let wrongSession = gate.applyRecovery(
            recovery(
                epoch: "epoch-B",
                latestSeq: 0,
                openRequests: [request("req-1")],
                session: otherSession
            )
        )
        #expect(
            wrongSession
                == .recoveryRejected(.wrongSession(expected: session, received: otherSession))
        )
        #expect(gate.isSuspended)

        let valid = gate.applyRecovery(
            recovery(epoch: "epoch-B", latestSeq: 0, openRequests: [request("req-1")])
        )
        guard case .applied = valid else {
            Issue.record("Expected valid recovery after mismatch")
            return
        }
        #expect(!gate.isSuspended)
        let stale = gate.decide(token: token, choice: .allowOnce, now: 3)
        #expect(stale == .rejected(.staleDecisionToken))
        let accepted = decideFresh(&gate, rpcRequestID: "req-1", now: 4)
        #expect(accepted == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
    }

    @Test func scopeAndConversationIsolationAcrossGatesAndStreams() {
        var gateA = makeGate(conversationID: "conv-1")
        var gateB = makeGate(conversationID: "conv-2")
        _ = gateA.applyGatewayReady(epoch: epoch)
        _ = gateB.applyGatewayReady(epoch: epoch)
        _ = gateA.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1", conversationID: "conv-1")])
        )
        _ = gateB.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 1,
                openRequests: [request("req-1", conversationID: "conv-2")],
                session: SessionKey(scope: scope, conversationID: "conv-2")
            )
        )

        // Scope B request in scope A gate recovery is rejected.
        let foreignRequest = request("req-foreign", scope: otherScope, conversationID: "conv-1")
        let foreignRecovery = gateA.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 2,
                openRequests: [foreignRequest],
                session: session
            )
        )
        #expect(foreignRecovery == .recoveryRejected(.invalidEnvelope))
        #expect(gateA.isSuspended)

        // Gate B remains unaffected by A's failure.
        #expect(!gateB.isSuspended)
        let decisionB = decideFresh(&gateB, rpcRequestID: "req-1", now: 1)
        #expect(decisionB == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
    }

    @Test func ordinaryReplayChangedOpenRequestContentSuspendsAndRequiresCoveringRecovery() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        let seed = gate.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 1,
                entries: [requestEntry("e1", seq: 1, epoch: epoch, rpcID: "req-1", title: "A")],
                openRequests: [request("req-1", title: "A")]
            )
        )
        guard case .applied = seed else {
            Issue.record("Expected seed recovery")
            return
        }
        guard let tokenA = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token A")
            return
        }
        #expect(gate.activeApprovals().first?.title == "A")

        // Ordinary contiguous entry with changed content under the open RPC ID.
        let conflictBatch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                StreamEntry(
                    id: "e2",
                    epoch: epoch,
                    seq: 2,
                    payload: .serverRequest(request("req-1", title: "B"))
                )
            ]
        )
        let conflictResult = gate.apply(conflictBatch)
        #expect(conflictResult == .malformedBatch(.conflictingRequest))
        #expect(gate.replay.cursor == StreamCursor(epoch: epoch, lastSeq: 1))
        #expect(gate.isSuspended)
        #expect(gate.activeApprovalIDs.isEmpty)
        #expect(gate.presentedApprovals().isEmpty)
        let blockedDuringSuspension = gate.decide(token: tokenA, choice: .allowOnce, now: 1)
        #expect(blockedDuringSuspension == .rejected(.suspended))
        #expect(gate.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: epoch, scope: scope, conversationID: "conv-1") == nil)

        // Recovery below observed high-water 2 is rejected.
        let incomplete = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1", title: "A")])
        )
        #expect(
            incomplete
                == .recoveryRejected(.incompleteCoverage(requiredSeq: 2, receivedSeq: 1))
        )
        #expect(gate.isSuspended)
        let blockedAfterIncomplete = gate.decide(token: tokenA, choice: .allowOnce, now: 2)
        #expect(blockedAfterIncomplete == .rejected(.suspended))

        // Covering recovery re-offers authoritative A; old token is stale and
        // does not consume the fresh presentation.
        let covering = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 2, openRequests: [request("req-1", title: "A")])
        )
        guard case .applied = covering else {
            Issue.record("Expected covering recovery after conflict")
            return
        }
        #expect(!gate.isSuspended)
        #expect(gate.replay.cursor == StreamCursor(epoch: epoch, lastSeq: 2))
        #expect(gate.activeApprovals().first?.title == "A")
        let staleA = gate.decide(token: tokenA, choice: .allowOnce, now: 3)
        #expect(staleA == .rejected(.staleDecisionToken))
        #expect(gate.activeApprovalIDs == ["req-1"])
        #expect(gate.approvals.resolution(rpcRequestID: "req-1", connectionEpoch: epoch, scope: scope, conversationID: "conv-1") == nil)
        guard let freshToken = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected fresh token")
            return
        }
        let accepted = gate.decide(token: freshToken, choice: .allowOnce, now: 4)
        #expect(accepted == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
        let duplicate = gate.decide(token: freshToken, choice: .allowOnce, now: 5)
        #expect(duplicate == .rejected(.alreadyResolved))
    }

    @Test func conflictingOpenRequestWithinSingleBatchSuspendsAndRequiresCoveringRecovery() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        let seed = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 0, openRequests: [])
        )
        guard case .applied = seed else {
            Issue.record("Expected empty seed recovery")
            return
        }

        let conflictBatch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                StreamEntry(
                    id: "e1",
                    epoch: epoch,
                    seq: 1,
                    payload: .serverRequest(request("req-1", title: "A"))
                ),
                StreamEntry(
                    id: "e2",
                    epoch: epoch,
                    seq: 2,
                    payload: .serverRequest(request("req-1", title: "B"))
                )
            ]
        )
        let result = gate.apply(conflictBatch)
        #expect(result == .malformedBatch(.conflictingRequest))
        #expect(gate.replay.cursor == StreamCursor(epoch: epoch, lastSeq: 0))
        #expect(gate.isSuspended)
        #expect(gate.activeApprovalIDs.isEmpty)

        let incomplete = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1", title: "A")])
        )
        #expect(
            incomplete
                == .recoveryRejected(.incompleteCoverage(requiredSeq: 2, receivedSeq: 1))
        )
        #expect(gate.isSuspended)

        let covering = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 2, openRequests: [request("req-1", title: "A")])
        )
        guard case .applied = covering else {
            Issue.record("Expected covering recovery")
            return
        }
        #expect(gate.activeApprovals().first?.title == "A")
        let accepted = decideFresh(&gate, rpcRequestID: "req-1", now: 1)
        #expect(accepted == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
    }

    @Test func conflictingSequenceInOrdinaryBatchSuspendsAndInvalidatesOldToken() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        let seed = gate.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 1,
                entries: [requestEntry("e1", seq: 1, epoch: epoch, rpcID: "req-1", title: "A")],
                openRequests: [request("req-1", title: "A")]
            )
        )
        guard case .applied = seed else {
            Issue.record("Expected seed recovery")
            return
        }
        guard let tokenA = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token A")
            return
        }

        // Sequence 2 holds two different entries: reply a and resolution b.
        let conflictingBatch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                StreamEntry(
                    id: "a",
                    epoch: epoch,
                    seq: 2,
                    payload: .reply(
                        ChatMessage(
                            id: "reply-a",
                            role: .assistant,
                            text: "a",
                            timestamp: Date(timeIntervalSince1970: 10)
                        )
                    )
                ),
                StreamEntry(
                    id: "b",
                    epoch: epoch,
                    seq: 2,
                    payload: .event(.requestResolved(requestID: "req-1"))
                )
            ]
        )
        let result = gate.apply(conflictingBatch)
        #expect(result == .malformedBatch(.conflictingSequence))
        #expect(gate.replay.cursor == StreamCursor(epoch: epoch, lastSeq: 1))
        #expect(gate.isSuspended)
        #expect(gate.activeApprovalIDs.isEmpty)
        #expect(gate.presentedApprovals().isEmpty)
        let blocked = gate.decide(token: tokenA, choice: .allowOnce, now: 1)
        #expect(blocked == .rejected(.suspended))

        // req-1 was not silently resolved by the dropped resolution entry.
        #expect(gate.approvals.isClosed(rpcRequestID: "req-1", connectionEpoch: epoch, scope: scope, conversationID: "conv-1") == false)

        let recovered = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1", title: "A")])
        )
        guard case .applied = recovered else {
            Issue.record("Expected recovery after conflicting sequence")
            return
        }
        #expect(gate.activeApprovals().first?.title == "A")
        let stale = gate.decide(token: tokenA, choice: .allowOnce, now: 2)
        #expect(stale == .rejected(.staleDecisionToken))
        let accepted = decideFresh(&gate, rpcRequestID: "req-1", now: 3)
        #expect(accepted == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
    }

    @Test func rejectedDuplicateSequenceRecoveryAtOneThenResolutionAtTwoClosesFreshToken() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        let seed = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1")])
        )
        guard case .applied = seed else {
            Issue.record("Expected seed recovery")
            return
        }
        let cursorBefore = gate.replay.cursor

        // Structurally malformed duplicate-sequence batch at declared latest 2.
        let malformed = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                requestEntry("e1", seq: 1, epoch: epoch, rpcID: "req-1"),
                StreamEntry(
                    id: "e2",
                    epoch: epoch,
                    seq: 1,
                    payload: .event(.agentActivity("duplicate seq"))
                )
            ]
        )
        #expect(gate.apply(malformed) == .malformedBatch(.conflictingSequence))
        #expect(gate.replay.cursor == cursorBefore)
        #expect(gate.isSuspended)
        #expect(gate.presentedApprovals().isEmpty)
        // F1: a structurally malformed batch is not evidence of coverage, so
        // it does not raise the high-water mark.
        #expect(gate.replay.recoveryHighWaterByEpoch[epoch] == 1)

        // Recovery at 1 still covers because the malformed batch did not raise high-water.
        let recovered = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 1, openRequests: [request("req-1")])
        )
        guard case .applied = recovered else {
            Issue.record("Expected recovery at 1 after malformed duplicate sequence")
            return
        }
        guard let freshToken = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected freshly presented token")
            return
        }

        // A valid resolution at 2 closes the offer and invalidates the fresh token.
        let resolution = gate.apply(
            ReplayBatch(
                epoch: epoch,
                latestSeq: 2,
                entries: [
                    StreamEntry(
                        id: "e2",
                        epoch: epoch,
                        seq: 2,
                        payload: .event(.requestResolved(requestID: "req-1"))
                    )
                ]
            )
        )
        guard case .applied = resolution else {
            Issue.record("Expected valid resolution at 2")
            return
        }
        #expect(gate.activeApprovalIDs.isEmpty)
        #expect(gate.presentedApprovals().isEmpty)
        let rejected = gate.decide(token: freshToken, choice: .allowOnce, now: 1)
        #expect(rejected == .rejected(.staleDecisionToken))
    }

    @Test func sameEpochRecoveryWithResolvedSnapshotRejectsAndKeepsOfferClosed() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        let seed = gate.applyRecovery(
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 2,
                entries: [
                    requestEntry("e1", seq: 1, epoch: epoch, rpcID: "req-1"),
                    StreamEntry(
                        id: "e2",
                        epoch: epoch,
                        seq: 2,
                        payload: .event(.requestResolved(requestID: "req-1"))
                    )
                ],
                openRequests: []
            )
        )
        guard case .applied = seed else {
            Issue.record("Expected seed recovery")
            return
        }
        #expect(gate.activeApprovalIDs.isEmpty)

        let resurrect = gate.applyRecovery(
            recovery(epoch: epoch, latestSeq: 2, openRequests: [request("req-1")])
        )
        #expect(resurrect == .recoveryRejected(.invalidSnapshot))
        #expect(gate.isSuspended)
        #expect(gate.activeApprovalIDs.isEmpty)
        #expect(gate.presentedApprovals().isEmpty)
    }

    @Test func identicalOpenRequestRedeliveryStaysHarmlessDuplicateAndKeepsTokenValid() {
        var gate = makeGate()
        _ = gate.applyGatewayReady(epoch: epoch)
        let seed = gate.applyRecovery(
            recovery(
                epoch: epoch,
                latestSeq: 1,
                entries: [requestEntry("e1", seq: 1, epoch: epoch, rpcID: "req-1", title: "A")],
                openRequests: [request("req-1", title: "A")]
            )
        )
        guard case .applied = seed else {
            Issue.record("Expected seed recovery")
            return
        }
        guard let tokenA = presentedToken(gate, rpcRequestID: "req-1") else {
            Issue.record("Expected token A")
            return
        }
        let generationBefore = gate.presentationGeneration

        let duplicateBatch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [requestEntry("e2", seq: 2, epoch: epoch, rpcID: "req-1", title: "A")]
        )
        let result = gate.apply(duplicateBatch)
        guard case .applied(let applied) = result else {
            Issue.record("Expected identical redelivery to apply as duplicate")
            return
        }
        #expect(applied.duplicateCount == 1)
        #expect(applied.openedRequests.isEmpty)
        #expect(applied.closedRequestIDs.isEmpty)
        #expect(gate.replay.cursor == StreamCursor(epoch: epoch, lastSeq: 2))
        #expect(!gate.isSuspended)
        #expect(gate.presentationGeneration == generationBefore)
        #expect(gate.activeApprovals().first?.title == "A")
        let accepted = gate.decide(token: tokenA, choice: .allowOnce, now: 1)
        #expect(accepted == .accepted(rpcRequestID: "req-1", choice: .allowOnce))
    }
}
