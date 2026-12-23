import Foundation
import Testing
@testable import Hermes

struct ReplayTests {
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
    private let date = Date(timeIntervalSince1970: 1_000)
    private let epoch = "epoch-1"

    private var session: SessionKey {
        SessionKey(scope: scope, conversationID: "conv-1")
    }

    private func makeReplay(conversationID: String = "conv-1") -> ReplayState {
        ReplayState(session: SessionKey(scope: scope, conversationID: conversationID))
    }

    private func message(_ id: String, text: String = "text") -> ChatMessage {
        ChatMessage(id: id, role: .assistant, text: text, timestamp: date)
    }

    private func replyEntry(
        id: String,
        seq: Int,
        epoch: String? = nil,
        messageID: String? = nil
    ) -> StreamEntry {
        StreamEntry(
            id: id,
            epoch: epoch ?? self.epoch,
            seq: seq,
            payload: .reply(message(messageID ?? "msg-\(seq)"))
        )
    }

    private func eventEntry(
        id: String,
        seq: Int,
        epoch: String? = nil,
        event: SessionEvent
    ) -> StreamEntry {
        StreamEntry(id: id, epoch: epoch ?? self.epoch, seq: seq, payload: .event(event))
    }

    private func request(
        _ id: String,
        scope: AccountScope? = nil,
        conversationID: String = "conv-1",
        offerID: String? = nil,
        rpcRequestID: String? = nil,
        title: String = "Approve fixture action",
        choices: [ApprovalChoice] = [.allowOnce, .deny]
    ) -> ServerRequest {
        let requestScope = scope ?? self.scope
        let offer = ApprovalOffer(
            id: offerID ?? "approval-\(id)",
            rpcRequestID: rpcRequestID ?? id,
            scope: requestScope,
            conversationID: "conv-1",
            title: title,
            detail: "Deterministic test offer",
            choices: choices,
            expiresAt: 1_000
        )
        return ServerRequest(
            id: id,
            scope: requestScope,
            conversationID: conversationID,
            payload: .approval(offer)
        )
    }

    private func requestTitle(_ request: ServerRequest) -> String? {
        guard case .approval(let offer) = request.payload else { return nil }
        return offer.title
    }

    private func requestEntry(
        id: String,
        seq: Int,
        epoch: String? = nil,
        requestID: String = "req-1"
    ) -> StreamEntry {
        StreamEntry(
            id: id,
            epoch: epoch ?? self.epoch,
            seq: seq,
            payload: .serverRequest(request(requestID))
        )
    }

    @Test func appliesLatestSequenceAndKeepsRepliesEventsAndRequestsDistinct() {
        var replay = makeReplay()
        let approvalRequest = request("req-1", offerID: "business-1")
        let batch = ReplayBatch(
            epoch: epoch,
            latestSeq: 3,
            entries: [
                replyEntry(id: "e1", seq: 1, messageID: "m1"),
                eventEntry(id: "e2", seq: 2, event: .agentActivity("working")),
                StreamEntry(id: "e3", epoch: epoch, seq: 3, payload: .serverRequest(approvalRequest))
            ]
        )
        guard case .applied(let result) = replay.apply(batch) else {
            Issue.record("Expected replay batch to apply")
            return
        }
        #expect(result.acceptedEntries.map(\.seq) == [1, 2, 3])
        #expect(result.messages.map(\.id) == ["m1"])
        #expect(result.events == [.agentActivity("working")])
        #expect(result.openedRequests == [approvalRequest])
        #expect(result.closedRequestIDs.isEmpty)
        #expect(result.openRequests == [approvalRequest])
        #expect(result.duplicateCount == 0)
        #expect(result.rejectedEnvelopeCount == 0)
        #expect(replay.cursor == StreamCursor(epoch: epoch, lastSeq: 3))
        #expect(replay.openRequests["req-1"] == approvalRequest)
        #expect(replay.actionableOpenRequests == [approvalRequest])
        #expect(replay.openRequestsActionable)
        #expect(!replay.needsReconciliation)
    }

    @Test func replayingSameBatchDeduplicatesEverything() {
        var replay = makeReplay()
        let batch = ReplayBatch(
            epoch: epoch,
            latestSeq: 3,
            entries: [
                replyEntry(id: "e1", seq: 1),
                eventEntry(id: "e2", seq: 2, event: .agentActivity("working")),
                requestEntry(id: "e3", seq: 3, requestID: "req-1")
            ]
        )
        _ = replay.apply(batch)
        let cursorAfterFirst = replay.cursor
        guard case .applied(let second) = replay.apply(batch) else {
            Issue.record("Expected duplicate batch to apply as no-op")
            return
        }
        #expect(second.acceptedEntries.isEmpty)
        #expect(second.messages.isEmpty)
        #expect(second.events.isEmpty)
        #expect(second.openedRequests.isEmpty)
        #expect(second.closedRequestIDs.isEmpty)
        #expect(second.openRequests.map(\.id) == ["req-1"])
        #expect(second.duplicateCount == 3)
        #expect(replay.cursor == cursorAfterFirst)
        #expect(replay.openRequests.count == 1)
    }

    @Test func conflictingSequenceWithinOneBatchFailsClosed() {
        var replay = makeReplay()
        _ = replay.apply(ReplayBatch(epoch: epoch, latestSeq: 0, entries: []))
        let cursorBefore = replay.cursor
        let batch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                replyEntry(id: "e1", seq: 1, messageID: "m1"),
                replyEntry(id: "e1-dup", seq: 1, messageID: "m1-dup"),
                eventEntry(id: "e2", seq: 2, event: .agentActivity("done"))
            ]
        )
        let result = replay.apply(batch)
        #expect(result == .malformedBatch(.conflictingSequence))
        #expect(replay.cursor == cursorBefore)
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.openRequests.isEmpty)
    }

    @Test func conflictingOpenRequestPayloadFailsClosedAndRequiresRecoveryCoverage() {
        var replay = makeReplay()
        _ = replay.applyGatewayReady(epoch: epoch)
        let initial = replay.applyRecovery(
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [
                    StreamEntry(
                        id: "e1",
                        epoch: epoch,
                        seq: 1,
                        payload: .serverRequest(request("req-1", title: "A"))
                    )
                ],
                openRequests: [request("req-1", title: "A")]
            )
        )
        guard case .applied = initial else {
            Issue.record("Expected initial recovery")
            return
        }
        let cursorBefore = replay.cursor

        // Ordinary contiguous entry with changed content under open req-1.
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
        let conflictResult = replay.apply(conflictBatch)
        #expect(conflictResult == .malformedBatch(.conflictingRequest))
        #expect(replay.cursor == cursorBefore)
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.openRequests["req-1"].flatMap(requestTitle) == "A")
        #expect(replay.recoveryHighWaterByEpoch[epoch] == 2)

        // Recovery below the observed sequence stays disabled.
        let incomplete = replay.applyRecovery(
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [],
                openRequests: [request("req-1", title: "A")]
            )
        )
        #expect(
            incomplete
                == .recoveryRejected(.incompleteCoverage(requiredSeq: 2, receivedSeq: 1))
        )
        #expect(replay.needsReconciliation)

        // Covering snapshot recovery re-offers authoritative content only.
        let recovered = replay.applyRecovery(
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 2,
                entries: [],
                openRequests: [request("req-1", title: "A")]
            )
        )
        guard case .applied(let recoveredApplied) = recovered else {
            Issue.record("Expected covering recovery after conflict")
            return
        }
        #expect(recoveredApplied.openRequests.map(\.id) == ["req-1"])
        #expect(recoveredApplied.openRequests.first?.payload == request("req-1", title: "A").payload)
        #expect(recoveredApplied.openRequests.first.flatMap(requestTitle) == "A")
        #expect(!replay.needsReconciliation)
        #expect(replay.cursor == StreamCursor(epoch: epoch, lastSeq: 2))
    }

    @Test func conflictingOpenRequestWithinOneBatchAndIdenticalRedelivery() {
        let contentA = request("req-1", title: "A")
        let contentB = request("req-1", title: "B")

        // A then B under the same RPC ID inside one batch: fail closed, cursor unchanged.
        var conflictReplay = makeReplay()
        _ = conflictReplay.apply(ReplayBatch(epoch: epoch, latestSeq: 0, entries: []))
        let cursorBefore = conflictReplay.cursor
        let conflictBatch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                StreamEntry(id: "e1", epoch: epoch, seq: 1, payload: .serverRequest(contentA)),
                StreamEntry(id: "e2", epoch: epoch, seq: 2, payload: .serverRequest(contentB))
            ]
        )
        let conflictResult = conflictReplay.apply(conflictBatch)
        #expect(conflictResult == .malformedBatch(.conflictingRequest))
        #expect(conflictReplay.cursor == cursorBefore)
        #expect(conflictReplay.needsReconciliation)
        #expect(conflictReplay.openRequests.isEmpty)

        // Identical redelivery at the next sequence is a harmless duplicate.
        var duplicateReplay = makeReplay()
        _ = duplicateReplay.applyGatewayReady(epoch: epoch)
        let seed = duplicateReplay.applyRecovery(
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [StreamEntry(id: "e1", epoch: epoch, seq: 1, payload: .serverRequest(contentA))],
                openRequests: [contentA]
            )
        )
        guard case .applied = seed else {
            Issue.record("Expected seed recovery")
            return
        }
        let duplicateBatch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                StreamEntry(id: "e2", epoch: epoch, seq: 2, payload: .serverRequest(contentA))
            ]
        )
        let duplicateResult = duplicateReplay.apply(duplicateBatch)
        guard case .applied(let duplicateApplied) = duplicateResult else {
            Issue.record("Expected identical redelivery to apply as duplicate")
            return
        }
        #expect(duplicateApplied.duplicateCount == 1)
        #expect(duplicateApplied.openedRequests.isEmpty)
        #expect(duplicateApplied.closedRequestIDs.isEmpty)
        #expect(duplicateApplied.openRequests.map(\.id) == ["req-1"])
        #expect(duplicateReplay.cursor == StreamCursor(epoch: epoch, lastSeq: 2))
        #expect(!duplicateReplay.needsReconciliation)
        #expect(duplicateReplay.openRequests["req-1"].flatMap(requestTitle) == "A")
    }

    @Test func unconfirmedEpochHighWaterIsRememberedForLaterRecovery() {
        var replay = makeReplay()
        _ = replay.applyGatewayReady(epoch: "epoch-A")
        let cursorBefore = replay.cursor

        // Valid batch for unconfirmed epoch B reports 10: record high-water for B.
        let unconfirmed = replay.apply(
            ReplayBatch(epoch: "epoch-B", latestSeq: 10, entries: [])
        )
        #expect(unconfirmed == .staleGeneration(currentEpoch: "epoch-A", receivedEpoch: "epoch-B"))
        #expect(replay.cursor == cursorBefore)
        #expect(replay.needsReconciliation)
        #expect(replay.recoveryHighWaterByEpoch["epoch-B"] == 10)

        // Basic validation still rejects malformed batches before recording high-water.
        let malformed = replay.apply(
            ReplayBatch(epoch: "epoch-B", latestSeq: -2, entries: [])
        )
        #expect(malformed == .malformedBatch(.negativeLatestSeq))
        #expect(replay.recoveryHighWaterByEpoch["epoch-B"] == 10)

        // gateway.ready confirms B; recovery below 10 is rejected.
        _ = replay.applyGatewayReady(epoch: "epoch-B")
        #expect(replay.cursor == StreamCursor(epoch: "epoch-B", lastSeq: 0))
        let incomplete = replay.applyRecovery(
            AuthoritativeRecovery(
                session: session,
                epoch: "epoch-B",
                latestSeq: 0,
                entries: [],
                openRequests: []
            )
        )
        #expect(
            incomplete
                == .recoveryRejected(.incompleteCoverage(requiredSeq: 10, receivedSeq: 0))
        )
        #expect(replay.needsReconciliation)

        let covering = replay.applyRecovery(
            AuthoritativeRecovery(
                session: session,
                epoch: "epoch-B",
                latestSeq: 10,
                entries: [],
                openRequests: []
            )
        )
        guard case .applied = covering else {
            Issue.record("Expected covering recovery for confirmed epoch B")
            return
        }
        #expect(replay.cursor == StreamCursor(epoch: "epoch-B", lastSeq: 10))
        #expect(!replay.needsReconciliation)
    }

    @Test func recoveryRejectsHistorySnapshotContradictions() {
        func readyReplay() -> ReplayState {
            var replay = makeReplay()
            _ = replay.applyGatewayReady(epoch: epoch)
            return replay
        }
        let reqA = request("req-1", title: "A")
        let reqB = request("req-1", title: "B")
        let requestAEntry = StreamEntry(
            id: "e1",
            epoch: epoch,
            seq: 1,
            payload: .serverRequest(reqA)
        )
        let resolutionEntry = StreamEntry(
            id: "e2",
            epoch: epoch,
            seq: 2,
            payload: .event(.requestResolved(requestID: "req-1"))
        )

        let contradictions: [AuthoritativeRecovery] = [
            // History resolves req-1, snapshot still lists it.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 2,
                entries: [requestAEntry, resolutionEntry],
                openRequests: [reqA]
            ),
            // History request content differs from snapshot content.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [requestAEntry],
                openRequests: [reqB]
            ),
            // History leaves req-1 open, snapshot omits it.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [requestAEntry],
                openRequests: []
            ),
            // Snapshot lists an open request absent from nonempty history.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [replyEntry(id: "e1", seq: 1)],
                openRequests: [reqA]
            )
        ]
        for recovery in contradictions {
            var replay = readyReplay()
            let cursorBefore = replay.cursor
            let result = replay.applyRecovery(recovery)
            #expect(result == .recoveryRejected(.historySnapshotConflict))
            #expect(replay.cursor == cursorBefore)
            #expect(replay.needsReconciliation)
            #expect(!replay.openRequestsActionable)
        }

        // Consistent history resolving req-1 with an empty snapshot applies.
        var resolvedReplay = readyReplay()
        let consistentResolved = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 2,
            entries: [requestAEntry, resolutionEntry],
            openRequests: []
        )
        guard case .applied(let resolvedApplied) = resolvedReplay.applyRecovery(consistentResolved) else {
            Issue.record("Expected consistent resolved history to apply")
            return
        }
        #expect(resolvedApplied.openRequests.isEmpty)
        #expect(resolvedReplay.cursor == StreamCursor(epoch: epoch, lastSeq: 2))
        #expect(!resolvedReplay.needsReconciliation)

        // Repeat request with different content inside authoritative history is rejected.
        var repeatedReplay = readyReplay()
        let repeatedConflict = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 2,
            entries: [
                requestAEntry,
                StreamEntry(id: "e2", epoch: epoch, seq: 2, payload: .serverRequest(reqB))
            ],
            openRequests: [reqB]
        )
        let repeatedResult = repeatedReplay.applyRecovery(repeatedConflict)
        #expect(repeatedResult == .recoveryRejected(.invalidEntries))
        #expect(repeatedReplay.needsReconciliation)

        // Snapshot-only fixture recovery (empty history) remains valid.
        var snapshotOnly = readyReplay()
        let snapshotOnlyRecovery = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 3,
            entries: [],
            openRequests: [reqB]
        )
        guard case .applied = snapshotOnly.applyRecovery(snapshotOnlyRecovery) else {
            Issue.record("Expected snapshot-only recovery to remain valid")
            return
        }
        #expect(snapshotOnly.openRequests["req-1"] == reqB)
        #expect(!snapshotOnly.needsReconciliation)
    }

    @Test func gapsKeepCursorAndDisableApprovalsForEveryGapShape() {
        struct GapCase {
            let name: String
            let batch: ReplayBatch
            let expected: ReplayResult
            let highWater: Int
        }
        let cases: [GapCase] = [
            GapCase(
                name: "leading",
                batch: ReplayBatch(epoch: epoch, latestSeq: 3, entries: [replyEntry(id: "e3", seq: 3)]),
                expected: .gap(expectedSeq: 2, receivedSeq: 3),
                highWater: 3
            ),
            GapCase(
                name: "internal",
                batch: ReplayBatch(
                    epoch: epoch,
                    latestSeq: 4,
                    entries: [replyEntry(id: "e2", seq: 2), replyEntry(id: "e4", seq: 4)]
                ),
                expected: .gap(expectedSeq: 3, receivedSeq: 4),
                highWater: 4
            ),
            GapCase(
                name: "tail",
                batch: ReplayBatch(epoch: epoch, latestSeq: 3, entries: [replyEntry(id: "e2", seq: 2)]),
                expected: .gap(expectedSeq: 3, receivedSeq: 4),
                highWater: 3
            ),
            GapCase(
                name: "empty",
                batch: ReplayBatch(epoch: epoch, latestSeq: 3, entries: []),
                expected: .gap(expectedSeq: 2, receivedSeq: 4),
                highWater: 3
            )
        ]

        for gapCase in cases {
            var replay = makeReplay()
            let initial = ReplayBatch(
                epoch: epoch,
                latestSeq: 1,
                entries: [requestEntry(id: "e1", seq: 1, requestID: "req-1")]
            )
            guard case .applied = replay.apply(initial) else {
                Issue.record("Expected initial batch for \(gapCase.name)")
                continue
            }
            let cursorBefore = replay.cursor
            let openBefore = replay.openRequests
            let result = replay.apply(gapCase.batch)
            #expect(result == gapCase.expected, "Gap shape \(gapCase.name)")
            #expect(replay.cursor == cursorBefore, "Cursor unchanged for \(gapCase.name)")
            #expect(replay.openRequests == openBefore, "Open requests unchanged for \(gapCase.name)")
            #expect(replay.needsReconciliation, "Gap disables approvals for \(gapCase.name)")
            #expect(!replay.openRequestsActionable)
            #expect(replay.actionableOpenRequests.isEmpty)
            #expect(replay.recoveryHighWaterByEpoch[epoch] == gapCase.highWater)
        }
    }

    @Test func truncatedReplayAndSubsequentBatchesKeepApprovalsDisabledUntilCoveringSnapshot() {
        var replay = makeReplay()
        let initial = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                requestEntry(id: "e1", seq: 1, requestID: "req-1"),
                requestEntry(id: "e2", seq: 2, requestID: "req-2")
            ]
        )
        guard case .applied = replay.apply(initial) else {
            Issue.record("Expected initial batch")
            return
        }
        let cursorAfterInitial = replay.cursor

        // Truncated response at 10: requires refetch, cursor unchanged, disabled.
        let truncated = ReplayBatch(
            epoch: epoch,
            latestSeq: 10,
            truncated: true,
            entries: [replyEntry(id: "e4", seq: 4), replyEntry(id: "e7", seq: 7)]
        )
        let truncatedResult = replay.apply(truncated)
        #expect(truncatedResult == .refetchRequired(reason: .truncated, epoch: epoch))
        #expect(replay.cursor == cursorAfterInitial)
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.actionableOpenRequests.isEmpty)
        #expect(replay.recoveryHighWaterByEpoch[epoch] == 10)

        // R1 case 1: empty same-cursor batch with no snapshot must not re-enable.
        let sameCursorEmpty = ReplayBatch(epoch: epoch, latestSeq: 2, entries: [])
        guard case .applied(let emptyApplied) = replay.apply(sameCursorEmpty) else {
            Issue.record("Expected empty same-cursor batch to apply as no-op")
            return
        }
        #expect(emptyApplied.acceptedEntries.isEmpty)
        #expect(emptyApplied.openRequests.map(\.id) == ["req-1", "req-2"])
        #expect(!emptyApplied.openRequestsActionable)
        #expect(replay.cursor == cursorAfterInitial)
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.actionableOpenRequests.isEmpty)

        // R1 case 2: contiguous batch to 3 without an authoritative snapshot still disabled.
        let contiguous = ReplayBatch(
            epoch: epoch,
            latestSeq: 3,
            entries: [eventEntry(id: "e3", seq: 3, event: .requestResolved(requestID: "req-1"))]
        )
        guard case .applied(let contiguousApplied) = replay.apply(contiguous) else {
            Issue.record("Expected contiguous batch to advance cursor while disabled")
            return
        }
        #expect(contiguousApplied.closedRequestIDs == ["req-1"])
        #expect(contiguousApplied.openRequests.map(\.id) == ["req-2"])
        #expect(!contiguousApplied.openRequestsActionable)
        #expect(replay.cursor == StreamCursor(epoch: epoch, lastSeq: 3))
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.actionableOpenRequests.isEmpty)

        // Recovery that does not cover high-water 10 is rejected and stays disabled.
        let incomplete = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 3,
            entries: [],
            openRequests: [request("req-2")]
        )
        let incompleteResult = replay.applyRecovery(incomplete)
        #expect(
            incompleteResult
                == .recoveryRejected(.incompleteCoverage(requiredSeq: 10, receivedSeq: 3))
        )
        #expect(replay.cursor == StreamCursor(epoch: epoch, lastSeq: 3))
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.actionableOpenRequests.isEmpty)

        // Covering snapshot-only recovery at 10 reconciles and re-enables only snapshot requests.
        let covering = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 10,
            entries: [],
            openRequests: [request("req-3")]
        )
        guard case .applied(let recovered) = replay.applyRecovery(covering) else {
            Issue.record("Expected covering recovery snapshot to apply")
            return
        }
        #expect(recovered.openRequests.map(\.id) == ["req-3"])
        #expect(recovered.openedRequests.map(\.id) == ["req-3"])
        #expect(recovered.closedRequestIDs == ["req-2"])
        #expect(recovered.openRequestsActionable)
        #expect(replay.cursor == StreamCursor(epoch: epoch, lastSeq: 10))
        #expect(!replay.needsReconciliation)
        #expect(replay.actionableOpenRequests.map(\.id) == ["req-3"])
    }

    @Test func sameEpochGatewayReadyNeverClearsReconciliation() {
        var replay = makeReplay()
        _ = replay.applyGatewayReady(epoch: epoch)
        _ = replay.apply(
            ReplayBatch(
                epoch: epoch,
                latestSeq: 2,
                entries: [replyEntry(id: "e1", seq: 1), replyEntry(id: "e2", seq: 2)]
            )
        )
        // Force reconciliation need via a gap first.
        let gapResult = replay.apply(
            ReplayBatch(epoch: epoch, latestSeq: 5, entries: [replyEntry(id: "e5", seq: 5)])
        )
        guard case .gap = gapResult else {
            Issue.record("Expected gap")
            return
        }
        let cursorBefore = replay.cursor
        let readyOutcome = replay.applyGatewayReady(epoch: epoch)
        #expect(readyOutcome == .sameEpoch(needsReconciliation: true))
        #expect(replay.cursor == cursorBefore)
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.recoveryHighWaterByEpoch[epoch] == 5)
    }

    @Test func gatewayReadyNewOpaqueEpochResetsCursorAndRequiresRecovery() {
        var replay = makeReplay()
        _ = replay.apply(
            ReplayBatch(
                epoch: "epoch-b",
                latestSeq: 2,
                entries: [
                    requestEntry(id: "e1", seq: 1, epoch: "epoch-b", requestID: "req-1"),
                    replyEntry(id: "e2", seq: 2, epoch: "epoch-b")
                ]
            )
        )
        #expect(replay.openRequests["req-1"] != nil)

        let outcome = replay.applyGatewayReady(epoch: "epoch-a")
        #expect(outcome == .newEpoch(previous: "epoch-b", epoch: "epoch-a"))
        #expect(replay.cursor == StreamCursor(epoch: "epoch-a", lastSeq: 0))
        #expect(replay.openRequests.isEmpty)
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.actionableOpenRequests.isEmpty)
    }

    @Test func differentEpochOnReplayResponseSuspendsWithoutAdvancingCursor() {
        var replay = makeReplay()
        _ = replay.apply(
            ReplayBatch(
                epoch: "epoch-b",
                latestSeq: 1,
                entries: [requestEntry(id: "e1", seq: 1, epoch: "epoch-b", requestID: "req-1")]
            )
        )
        let cursorBefore = replay.cursor
        let openBefore = replay.openRequests
        let stale = ReplayBatch(
            epoch: "epoch-a",
            latestSeq: 9,
            entries: [replyEntry(id: "old", seq: 9, epoch: "epoch-a")]
        )
        let result = replay.apply(stale)
        #expect(result == .staleGeneration(currentEpoch: "epoch-b", receivedEpoch: "epoch-a"))
        #expect(replay.cursor == cursorBefore)
        #expect(replay.openRequests == openBefore)
        #expect(replay.needsReconciliation)
        #expect(!replay.openRequestsActionable)
        #expect(replay.actionableOpenRequests.isEmpty)
    }

    @Test func recoveryDiscardsLateGenerationAndWrongSession() {
        var replay = makeReplay()
        _ = replay.apply(
            ReplayBatch(
                epoch: "epoch-1",
                latestSeq: 1,
                entries: [requestEntry(id: "e1", seq: 1, requestID: "req-1")]
            )
        )
        _ = replay.applyGatewayReady(epoch: "epoch-2")
        let cursorBefore = replay.cursor

        // Recovery for the old epoch is a late generation and is discarded.
        let late = AuthoritativeRecovery(
            session: session,
            epoch: "epoch-1",
            latestSeq: 5,
            entries: [],
            openRequests: [request("req-1")]
        )
        let lateResult = replay.applyRecovery(late)
        #expect(lateResult == .recoveryRejected(.staleGeneration(currentEpoch: "epoch-2", receivedEpoch: "epoch-1")))
        #expect(replay.cursor == cursorBefore)
        #expect(replay.needsReconciliation)

        // Recovery for another session is rejected.
        let otherSession = SessionKey(
            scope: AccountScope(
                accountID: "account-a",
                origin: "origin-a",
                profileID: "profile-a",
                storedSessionID: "stored-a"
            ),
            conversationID: "conv-2"
        )
        let wrongSessionRecovery = AuthoritativeRecovery(
            session: otherSession,
            epoch: "epoch-2",
            latestSeq: 0,
            entries: [],
            openRequests: []
        )
        let wrongSessionResult = replay.applyRecovery(wrongSessionRecovery)
        #expect(
            wrongSessionResult
                == .recoveryRejected(.wrongSession(expected: session, received: otherSession))
        )
        #expect(replay.needsReconciliation)

        // Covering recovery for the confirmed epoch clears reconciliation.
        let valid = AuthoritativeRecovery(
            session: session,
            epoch: "epoch-2",
            latestSeq: 0,
            entries: [],
            openRequests: [request("req-2")]
        )
        guard case .applied(let result) = replay.applyRecovery(valid) else {
            Issue.record("Expected valid recovery")
            return
        }
        #expect(result.openedRequests.map(\.id) == ["req-2"])
        #expect(replay.cursor == StreamCursor(epoch: "epoch-2", lastSeq: 0))
        #expect(!replay.needsReconciliation)
        #expect(replay.actionableOpenRequests.map(\.id) == ["req-2"])
    }

    @Test func highWaterMarksAreScopedBySession() {
        var sessionA = makeReplay(conversationID: "conv-a")
        var sessionB = makeReplay(conversationID: "conv-b")
        _ = sessionA.applyGatewayReady(epoch: epoch)
        _ = sessionB.applyGatewayReady(epoch: epoch)

        _ = sessionA.apply(
            ReplayBatch(epoch: epoch, latestSeq: 10, truncated: true, entries: [])
        )
        #expect(sessionA.recoveryHighWaterByEpoch[epoch] == 10)
        #expect(sessionB.recoveryHighWaterByEpoch[epoch] == 0)

        let recoveryB = AuthoritativeRecovery(
            session: SessionKey(scope: scope, conversationID: "conv-b"),
            epoch: epoch,
            latestSeq: 2,
            entries: [],
            openRequests: []
        )
        guard case .applied = sessionB.applyRecovery(recoveryB) else {
            Issue.record("Session B recovery should not be blocked by session A high-water")
            return
        }
        #expect(!sessionB.needsReconciliation)
        #expect(sessionA.needsReconciliation)
        #expect(sessionA.recoveryHighWaterByEpoch[epoch] == 10)
    }

    @Test func recoveryClosesAndOpensSameEpochRequestsFromFinalSnapshot() {
        var replay = makeReplay()
        _ = replay.applyGatewayReady(epoch: epoch)
        let first = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 2,
            entries: [
                requestEntry(id: "e1", seq: 1, requestID: "req-1"),
                requestEntry(id: "e2", seq: 2, requestID: "req-2")
            ],
            openRequests: [request("req-1"), request("req-2")]
        )
        guard case .applied(let firstApplied) = replay.applyRecovery(first) else {
            Issue.record("Expected first recovery")
            return
        }
        #expect(firstApplied.openedRequests.map(\.id) == ["req-1", "req-2"])

        // Same epoch snapshot keeps req-1, drops req-2, adds req-3.
        let second = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 3,
            entries: [],
            openRequests: [request("req-1"), request("req-3")]
        )
        guard case .applied(let secondApplied) = replay.applyRecovery(second) else {
            Issue.record("Expected second recovery")
            return
        }
        #expect(secondApplied.closedRequestIDs == ["req-2"])
        #expect(secondApplied.openedRequests.map(\.id) == ["req-3"])
        #expect(secondApplied.openRequests.map(\.id) == ["req-1", "req-3"])
        #expect(replay.actionableOpenRequests.map(\.id) == ["req-1", "req-3"])
    }

    @Test func mismatchedRPCIDsScopesAndEnvelopesAreRejected() {
        var replay = makeReplay()
        let mismatchedRPC = request("req-1", rpcRequestID: "rpc-other")
        let wrongScope = request("req-2", scope: otherScope)
        let wrongConversation = request("req-3", conversationID: "conv-2")
        let wrongNestedScopeOffer = ApprovalOffer(
            id: "approval-bad",
            rpcRequestID: "req-4",
            scope: otherScope,
            conversationID: "conv-1",
            title: "Approve",
            detail: "Fixture",
            choices: [.allowOnce, .deny],
            expiresAt: 100
        )
        let wrongNestedScope = ServerRequest(
            id: "req-4",
            scope: scope,
            conversationID: "conv-1",
            payload: .approval(wrongNestedScopeOffer)
        )
        let batch = ReplayBatch(
            epoch: epoch,
            latestSeq: 4,
            entries: [
                StreamEntry(id: "e1", epoch: epoch, seq: 1, payload: .serverRequest(mismatchedRPC)),
                StreamEntry(id: "e2", epoch: epoch, seq: 2, payload: .serverRequest(wrongScope)),
                StreamEntry(id: "e3", epoch: epoch, seq: 3, payload: .serverRequest(wrongConversation)),
                StreamEntry(id: "e4", epoch: epoch, seq: 4, payload: .serverRequest(wrongNestedScope))
            ]
        )
        guard case .applied(let result) = replay.apply(batch) else {
            Issue.record("Expected invalid envelopes to advance sequence without opening")
            return
        }
        #expect(result.rejectedEnvelopeCount == 4)
        #expect(result.acceptedEntries.isEmpty)
        #expect(result.openedRequests.isEmpty)
        #expect(result.openRequests.isEmpty)
        #expect(replay.openRequests.isEmpty)
        #expect(replay.cursor.lastSeq == 4)

        // Recovery with a mismatched RPC ID snapshot is rejected and remains disabled.
        let invalidRecovery = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 5,
            entries: [],
            openRequests: [mismatchedRPC]
        )
        let recoveryResult = replay.applyRecovery(invalidRecovery)
        #expect(recoveryResult == .recoveryRejected(.invalidEnvelope))
        #expect(replay.needsReconciliation)
        #expect(replay.cursor.lastSeq == 4)
    }

    @Test func mismatchedRPCInRecoveryEntriesIsRejected() {
        var replay = makeReplay()
        _ = replay.applyGatewayReady(epoch: epoch)
        let badEntry = StreamEntry(
            id: "e1",
            epoch: epoch,
            seq: 1,
            payload: .serverRequest(request("req-1", rpcRequestID: "rpc-other"))
        )
        let recovery = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 1,
            entries: [badEntry],
            openRequests: []
        )
        let result = replay.applyRecovery(recovery)
        #expect(result == .recoveryRejected(.invalidEnvelope))
        #expect(replay.needsReconciliation)
        #expect(replay.cursor.lastSeq == 0)
    }

    @Test func resolutionEventReconcilesOpenRequest() {
        var replay = makeReplay()
        let initial = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                requestEntry(id: "e1", seq: 1, requestID: "req-1"),
                requestEntry(id: "e2", seq: 2, requestID: "req-2")
            ]
        )
        _ = replay.apply(initial)
        let resolved = ReplayBatch(
            epoch: epoch,
            latestSeq: 3,
            entries: [
                eventEntry(id: "e3", seq: 3, event: .requestResolved(requestID: "req-1"))
            ]
        )
        guard case .applied(let result) = replay.apply(resolved) else {
            Issue.record("Expected resolution event to apply")
            return
        }
        #expect(result.closedRequestIDs == ["req-1"])
        #expect(result.openRequests.map(\.id) == ["req-2"])
        #expect(Set(replay.openRequests.keys) == ["req-2"])

        guard case .applied(let repeated) = replay.apply(resolved) else {
            Issue.record("Expected repeated resolution batch to be a no-op")
            return
        }
        #expect(repeated.acceptedEntries.isEmpty)
        #expect(repeated.closedRequestIDs.isEmpty)
    }

    @Test func requestOpenedAndResolvedWithinSameBatchIsNeitherOpenNorClosed() {
        var replay = makeReplay()
        let batch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [
                requestEntry(id: "e1", seq: 1, requestID: "req-1"),
                eventEntry(id: "e2", seq: 2, event: .requestResolved(requestID: "req-1"))
            ]
        )
        guard case .applied(let result) = replay.apply(batch) else {
            Issue.record("Expected batch")
            return
        }
        #expect(result.openedRequests.isEmpty)
        #expect(result.closedRequestIDs.isEmpty)
        #expect(result.openRequests.isEmpty)
        #expect(replay.openRequests.isEmpty)
    }

    @Test func olderLatestSequenceForCurrentEpochIsStale() {
        var replay = makeReplay()
        let batch = ReplayBatch(
            epoch: epoch,
            latestSeq: 2,
            entries: [replyEntry(id: "e1", seq: 1), replyEntry(id: "e2", seq: 2)]
        )
        _ = replay.apply(batch)
        let snapshot = replay
        let older = ReplayBatch(
            epoch: epoch,
            latestSeq: 1,
            entries: [replyEntry(id: "e1", seq: 1)]
        )
        let olderResult = replay.apply(older)
        #expect(olderResult == .staleCursor(current: 2, receivedLatest: 1))
        #expect(replay == snapshot)
    }

    @Test func entriesFromOtherEpochInsideBatchAreIgnored() {
        var replay = makeReplay()
        let initial = ReplayBatch(
            epoch: "epoch-2",
            latestSeq: 1,
            entries: [replyEntry(id: "e1", seq: 1, epoch: "epoch-2", messageID: "m1")]
        )
        _ = replay.apply(initial)
        let batch = ReplayBatch(
            epoch: "epoch-2",
            latestSeq: 2,
            entries: [
                replyEntry(id: "wrong-epoch", seq: 2, epoch: "epoch-1"),
                replyEntry(id: "right-epoch", seq: 2, epoch: "epoch-2", messageID: "m2")
            ]
        )
        guard case .applied(let result) = replay.apply(batch) else {
            Issue.record("Expected batch")
            return
        }
        #expect(result.messages.map(\.id) == ["m2"])
        #expect(result.duplicateCount == 1)
        #expect(replay.cursor.lastSeq == 2)
    }

    @Test func malformedBatchSequenceDataFailsClosedWithoutCursorMovementOrOverflow() {
        func seededReplay() -> ReplayState {
            var replay = makeReplay()
            let result = replay.apply(
                ReplayBatch(epoch: epoch, latestSeq: 1, entries: [replyEntry(id: "seed", seq: 1)])
            )
            guard case .applied = result else {
                Issue.record("Expected seed batch to apply")
                return replay
            }
            return replay
        }

        let malformedBatches: [(ReplayBatch, BatchRejection)] = [
            (ReplayBatch(epoch: epoch, latestSeq: -1, entries: []), .negativeLatestSeq),
            (
                ReplayBatch(epoch: epoch, latestSeq: 2, entries: [replyEntry(id: "zero", seq: 0)]),
                .invalidEntrySequence
            ),
            (
                ReplayBatch(epoch: epoch, latestSeq: 2, entries: [replyEntry(id: "neg", seq: -3)]),
                .invalidEntrySequence
            ),
            (
                ReplayBatch(epoch: epoch, latestSeq: 3, entries: [replyEntry(id: "past", seq: 4, epoch: epoch)]),
                .entryPastLatestSeq
            ),
            (
                ReplayBatch(
                    epoch: epoch,
                    latestSeq: 3,
                    entries: [replyEntry(id: "dup", seq: 2), replyEntry(id: "dup", seq: 3)]
                ),
                .duplicateEntryID
            ),
            (
                ReplayBatch(epoch: epoch, latestSeq: 0, entries: [replyEntry(id: "past-zero", seq: 1)]),
                .entryPastLatestSeq
            ),
            (
                ReplayBatch(epoch: epoch, latestSeq: 2, entries: [replyEntry(id: "id1", seq: 2), replyEntry(id: "id1", seq: 2)]),
                .duplicateEntryID
            )
        ]

        for (batch, expectedRejection) in malformedBatches {
            var replay = seededReplay()
            let cursorBefore = replay.cursor
            let result = replay.apply(batch)
            #expect(result == .malformedBatch(expectedRejection))
            #expect(replay.cursor == cursorBefore)
            #expect(replay.needsReconciliation)
            #expect(!replay.openRequestsActionable)
            // A structurally malformed batch is not evidence of coverage, so it
            // does not raise the high-water mark.
            #expect(replay.recoveryHighWaterByEpoch[epoch] == 1)
        }

        // Int.max with tiny input: no overflow, no cursor corruption.
        var tiny = makeReplay()
        let seedEmpty = tiny.apply(ReplayBatch(epoch: epoch, latestSeq: 0, entries: []))
        guard case .applied = seedEmpty else {
            Issue.record("Expected empty seed batch")
            return
        }
        let tinyCursor = tiny.cursor
        let hugeTail = tiny.apply(
            ReplayBatch(epoch: epoch, latestSeq: Int.max, entries: [replyEntry(id: "one", seq: 1)])
        )
        #expect(hugeTail == .malformedBatch(.sequenceOverflow))
        #expect(tiny.cursor == tinyCursor)
        #expect(tiny.needsReconciliation)

        // An entry at Int.max with declared latestSeq Int.max is a gap, not an overflow.
        var leading = makeReplay()
        _ = leading.apply(ReplayBatch(epoch: epoch, latestSeq: 0, entries: []))
        let leadingCursor = leading.cursor
        let leadingResult = leading.apply(
            ReplayBatch(
                epoch: epoch,
                latestSeq: Int.max,
                entries: [replyEntry(id: "max-entry", seq: Int.max)]
            )
        )
        #expect(leadingResult == .gap(expectedSeq: 1, receivedSeq: Int.max))
        #expect(leading.cursor == leadingCursor)
        #expect(leading.needsReconciliation)

        // Snapshot-only fixture recovery at Int.max remains valid, and later
        // batches never overflow or corrupt the cursor.
        var maxState = makeReplay()
        _ = maxState.applyGatewayReady(epoch: epoch)
        let maxRecovery = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: Int.max,
            entries: [],
            openRequests: [request("req-1")]
        )
        let maxRecoveryResult = maxState.applyRecovery(maxRecovery)
        guard case .applied(let maxApplied) = maxRecoveryResult else {
            Issue.record("Expected snapshot-only Int.max recovery to apply")
            return
        }
        #expect(maxApplied.openRequests.map(\.id) == ["req-1"])
        #expect(maxState.cursor == StreamCursor(epoch: epoch, lastSeq: Int.max))
        #expect(!maxState.needsReconciliation)

        let noOp = maxState.apply(ReplayBatch(epoch: epoch, latestSeq: Int.max, entries: []))
        guard case .applied(let noOpApplied) = noOp else {
            Issue.record("Expected same-cursor Int.max batch to apply as no-op")
            return
        }
        #expect(noOpApplied.acceptedEntries.isEmpty)
        #expect(maxState.cursor == StreamCursor(epoch: epoch, lastSeq: Int.max))

        let older = maxState.apply(
            ReplayBatch(epoch: epoch, latestSeq: Int.max - 1, entries: [])
        )
        #expect(older == .staleCursor(current: Int.max, receivedLatest: Int.max - 1))
        #expect(maxState.cursor == StreamCursor(epoch: epoch, lastSeq: Int.max))

        let duplicateMaxEntry = maxState.apply(
            ReplayBatch(
                epoch: epoch,
                latestSeq: Int.max,
                entries: [replyEntry(id: "max-dup", seq: Int.max)]
            )
        )
        guard case .applied(let dupApplied) = duplicateMaxEntry else {
            Issue.record("Expected Int.max duplicate sequence to be ignored")
            return
        }
        #expect(dupApplied.acceptedEntries.isEmpty)
        #expect(maxState.cursor == StreamCursor(epoch: epoch, lastSeq: Int.max))
    }

    @Test func malformedRecoveryHistoryFailsClosedWithoutTrappingOrAllocating() {
        func readyReplay() -> ReplayState {
            var replay = makeReplay()
            _ = replay.applyGatewayReady(epoch: epoch)
            return replay
        }

        let malformed: [AuthoritativeRecovery] = [
            // Negative latest sequence.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: -1,
                entries: [],
                openRequests: []
            ),
            // Nonempty history with latestSeq 0 (previously trapped building 1...0).
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 0,
                entries: [replyEntry(id: "e1", seq: 1)],
                openRequests: []
            ),
            // Int.max with tiny input (previously attempted huge allocation).
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: Int.max,
                entries: [replyEntry(id: "e1", seq: 1)],
                openRequests: []
            ),
            // Duplicate history entry IDs.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 2,
                entries: [replyEntry(id: "dup", seq: 1), replyEntry(id: "dup", seq: 2)],
                openRequests: []
            ),
            // Entry past declared latest.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 2,
                entries: [replyEntry(id: "e1", seq: 1), replyEntry(id: "e3", seq: 3)],
                openRequests: []
            ),
            // Count mismatch: two entries but latestSeq 3.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 3,
                entries: [replyEntry(id: "e1", seq: 1), replyEntry(id: "e2", seq: 2)],
                openRequests: []
            ),
            // Duplicate sequence in history with distinct IDs.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 2,
                entries: [replyEntry(id: "e1", seq: 1), replyEntry(id: "e2", seq: 1)],
                openRequests: []
            ),
            // Negative entry sequence.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [replyEntry(id: "e1", seq: -1)],
                openRequests: []
            ),
            // Duplicate snapshot RPC IDs.
            AuthoritativeRecovery(
                session: session,
                epoch: epoch,
                latestSeq: 1,
                entries: [],
                openRequests: [request("req-1"), request("req-1", title: "duplicate")]
            )
        ]

        for recovery in malformed {
            var replay = readyReplay()
            let cursorBefore = replay.cursor
            let result = replay.applyRecovery(recovery)
            switch result {
            case .recoveryRejected(.invalidEntries), .recoveryRejected(.invalidSnapshot):
                break
            default:
                Issue.record("Expected malformed recovery rejection, got \(result)")
            }
            #expect(replay.cursor == cursorBefore)
            #expect(replay.needsReconciliation)
            #expect(!replay.openRequestsActionable)
        }

        // Valid full history still applies normally.
        var valid = readyReplay()
        let validRecovery = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 2,
            entries: [replyEntry(id: "e1", seq: 1), replyEntry(id: "e2", seq: 2)],
            openRequests: []
        )
        guard case .applied(let applied) = valid.applyRecovery(validRecovery) else {
            Issue.record("Expected valid full history recovery to apply")
            return
        }
        #expect(applied.messages.map(\.id) == ["msg-1", "msg-2"])
        #expect(valid.cursor == StreamCursor(epoch: epoch, lastSeq: 2))
        #expect(!valid.needsReconciliation)
    }

    @Test func recoveryHistoryReopeningResolvedIDIsRejected() {
        var replay = makeReplay()
        _ = replay.applyGatewayReady(epoch: epoch)
        let recovery = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 3,
            entries: [
                requestEntry(id: "e1", seq: 1, requestID: "req-1"),
                eventEntry(id: "e2", seq: 2, event: .requestResolved(requestID: "req-1")),
                requestEntry(id: "e3", seq: 3, requestID: "req-1")
            ],
            openRequests: [request("req-1")]
        )
        let result = replay.applyRecovery(recovery)
        #expect(result == .recoveryRejected(.invalidEntries))
        #expect(replay.needsReconciliation)
    }

    @Test func sameEpochRecoveryPreservesResolvedIDsAndRejectsResolvedSnapshot() {
        var replay = makeReplay()
        _ = replay.applyGatewayReady(epoch: epoch)
        let seed = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 2,
            entries: [
                requestEntry(id: "e1", seq: 1, requestID: "req-1"),
                eventEntry(id: "e2", seq: 2, event: .requestResolved(requestID: "req-1"))
            ],
            openRequests: []
        )
        guard case .applied = replay.applyRecovery(seed) else {
            Issue.record("Expected seed recovery")
            return
        }

        // A same-epoch recovery without the resolved request applies and keeps
        // the resolution remembered.
        let clean = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 2,
            entries: [],
            openRequests: []
        )
        guard case .applied = replay.applyRecovery(clean) else {
            Issue.record("Expected clean same-epoch recovery")
            return
        }

        // Listing the resolved id in the snapshot is rejected instead of reopening it.
        let resurrect = AuthoritativeRecovery(
            session: session,
            epoch: epoch,
            latestSeq: 2,
            entries: [],
            openRequests: [request("req-1")]
        )
        let result = replay.applyRecovery(resurrect)
        #expect(result == .recoveryRejected(.invalidSnapshot))
        #expect(replay.needsReconciliation)
        #expect(replay.openRequests["req-1"] == nil)
        #expect(!replay.openRequestsActionable)
    }
}
