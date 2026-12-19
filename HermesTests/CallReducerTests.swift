import Testing
@testable import Hermes

struct CallReducerTests {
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

    private func makeInvite(
        id: String = "invite-1",
        sequence: Int = 1,
        expiresAt: Int = 100,
        scope: AccountScope? = nil,
        conversationID: String = "conv-1"
    ) -> CallInvite {
        CallInvite(
            id: id,
            scope: scope ?? self.scope,
            conversationID: conversationID,
            callerLabel: "Fixture caller",
            sequence: sequence,
            expiresAt: expiresAt
        )
    }

    private func receive(
        _ state: inout CallState,
        _ invite: CallInvite,
        pushID: String? = nil,
        completionID: String? = nil,
        now: Int = 0
    ) -> [CallEffect] {
        state.reduce(
            .receivePush(
                pushID: pushID ?? "push-\(invite.id)",
                completionID: completionID ?? "comp-\(invite.id)",
                invite: invite
            ),
            now: now
        )
    }

    private func complete(_ pushID: String, _ completionID: String) -> CallEffect {
        .completePush(pushID: pushID, completionID: completionID)
    }

    private func report(_ identity: CallIdentity) -> CallEffect {
        .reportIncoming(identity: identity)
    }

    private func endReported(_ identity: CallIdentity) -> CallEffect {
        .endReportedCall(identity: identity)
    }

    private func endSystem(_ identity: CallIdentity) -> CallEffect {
        .endSystemCall(identity: identity)
    }

    private func activationID(
        in effects: [CallEffect],
        callID: String? = nil,
        identity: CallIdentity? = nil
    ) -> String? {
        for effect in effects {
            if case .activateAudio(let effectIdentity, let effectCallID, let id) = effect,
               (callID == nil || callID == effectCallID),
               (identity == nil || identity == effectIdentity) {
                return id
            }
        }
        return nil
    }

    private func activeState(
        inviteID: String = "invite-1",
        callID: String = "call-1",
        actionID: String = "action-1"
    ) -> (CallState, CallInvite, [CallEffect]) {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite(id: inviteID)
        let identity = invite.identity
        var effects = receive(&state, invite, now: 0)
        effects += state.reduce(.answer(identity: identity, actionID: actionID), now: 1)
        let accepted = state.reduce(
            .answerAccepted(identity: identity, callID: callID),
            now: 2
        )
        effects += accepted
        let id = activationID(in: accepted, callID: callID, identity: identity) ?? ""
        effects += state.reduce(
            .audioActivated(identity: identity, callID: callID, activationID: id),
            now: 3
        )
        return (state, invite, effects)
    }

    private func hasAudioEffect(_ effects: [CallEffect]) -> Bool {
        effects.contains { effect in
            switch effect {
            case .activateAudio, .deactivateAudio, .cancelOutstandingActivation:
                return true
            default:
                return false
            }
        }
    }

    @Test func incomingCallReportsThenCompletesBeforeAuthentication() {
        var state = CallState()
        var adapter = MockCallAdapter()
        let invite = makeInvite()
        let identity = invite.identity
        #expect(!state.isAuthenticated)

        let effects = receive(&state, invite, now: 0)
        #expect(effects == [
            report(identity),
            complete("push-invite-1", "comp-invite-1")
        ])
        #expect(state.phase == .ringing(identity))
        adapter.execute(effects)
        #expect(adapter.reportedIdentities == [identity])
        #expect(adapter.completedPushIDs == ["push-invite-1"])
        #expect(adapter.executedCompletionIDs == ["comp-invite-1"])
        #expect(adapter.systemCallIDs[identity] != nil)

        let rejected = state.reduce(
            .answer(identity: identity, actionID: "answer-a"),
            now: 10
        )
        #expect(rejected == [.failAnswer(identity: identity, actionID: "answer-a")])
        #expect(state.lastRejection == .notAuthenticated)
        #expect(state.phase == .ringing(identity))
        #expect(state.resolvedAnswerActionIDs.contains("answer-a"))
        #expect(!hasAudioEffect(rejected))
        adapter.execute(rejected)
        #expect(adapter.failedAnswerActionIDs == ["answer-a"])

        // Repeating the same resolved action emits nothing.
        let repeatedRejected = state.reduce(
            .answer(identity: identity, actionID: "answer-a"),
            now: 11
        )
        #expect(repeatedRejected.isEmpty)

        _ = state.reduce(.setAuthenticated(true), now: 12)
        let accepted = state.reduce(
            .answer(identity: identity, actionID: "answer-b"),
            now: 13
        )
        #expect(accepted == [.requestAnswer(identity: identity)])
        #expect(state.phase == .answering(identity))
        #expect(state.pendingAnswerActionID == "answer-b")
    }

    @Test func answerActionSuccessAndFailureEachResolveExactlyOnce() {
        var state = CallState()
        var adapter = MockCallAdapter()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&state, invite, now: 0)

        let firstAnswer = state.reduce(
            .answer(identity: identity, actionID: "a1"),
            now: 1
        )
        #expect(firstAnswer == [.requestAnswer(identity: identity)])

        // Same action delivered twice while in flight does not resolve twice.
        let duplicateInFlight = state.reduce(
            .answer(identity: identity, actionID: "a1"),
            now: 1
        )
        #expect(duplicateInFlight.isEmpty)
        #expect(state.pendingAnswerActionID == "a1")

        // A second action (double tap) fails once and leaves the first pending.
        let doubleTap = state.reduce(
            .answer(identity: identity, actionID: "a2"),
            now: 2
        )
        #expect(doubleTap == [.failAnswer(identity: identity, actionID: "a2")])
        #expect(state.resolvedAnswerActionIDs == ["a2"])
        #expect(state.pendingAnswerActionID == "a1")
        adapter.execute(doubleTap)
        #expect(adapter.failedAnswerActionIDs == ["a2"])

        // Remote accepts: first action resolves successfully exactly once.
        let accepted = state.reduce(
            .answerAccepted(identity: identity, callID: "call-1"),
            now: 3
        )
        #expect(accepted == [
            .answerSucceeded(identity: identity, actionID: "a1"),
            .activateAudio(
                identity: identity,
                callID: "call-1",
                activationID: "activation-invite-1-1"
            )
        ])
        #expect(state.resolvedAnswerActionIDs == ["a1", "a2"])
        #expect(state.pendingAnswerActionID == nil)
        #expect(state.phase == .connecting(identity, callID: "call-1"))
        adapter.execute(accepted)
        #expect(adapter.succeededAnswerActionIDs == ["a1"])
        #expect(adapter.answerResolutionByActionID == ["a1": true, "a2": false])

        // Repeating resolved actions or duplicate callbacks emits nothing.
        #expect(state.reduce(.answer(identity: identity, actionID: "a1"), now: 4).isEmpty)
        #expect(state.reduce(.answer(identity: identity, actionID: "a2"), now: 4).isEmpty)
        let duplicateAccepted = state.reduce(
            .answerAccepted(identity: identity, callID: "call-1"),
            now: 4
        )
        #expect(duplicateAccepted.isEmpty)
        #expect(state.lastRejection == .staleEvent)

        // Adapter also refuses to resolve the same action ID twice.
        adapter.execute(.answerSucceeded(identity: identity, actionID: "a1"))
        adapter.execute(.failAnswer(identity: identity, actionID: "a1"))
        #expect(adapter.succeededAnswerActionIDs == ["a1"])
        #expect(adapter.failedAnswerActionIDs == ["a2"])
    }

    @Test func answerRejectedResolvesPendingActionAsFailure() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&state, invite, now: 0)
        _ = state.reduce(.answer(identity: identity, actionID: "a1"), now: 1)

        let rejected = state.reduce(.answerRejected(identity: identity), now: 2)
        #expect(rejected == [
            endSystem(identity),
            .failAnswer(identity: identity, actionID: "a1")
        ])
        #expect(state.phase == .ended(identity, callID: "unanswered-invite-1", reason: .failed))
        #expect(state.pendingAnswerActionID == nil)
        #expect(state.resolvedAnswerActionIDs.contains("a1"))
        #expect(!state.audioActive)
        #expect(state.reduce(.answerRejected(identity: identity), now: 3).isEmpty)
    }

    @Test func cancelAndTeardownAndResetWhileAnsweringResolveActionFailure() {
        // Cancel while answering.
        var cancelState = CallState()
        _ = cancelState.reduce(.setAuthenticated(true), now: 0)
        let cancelInvite = makeInvite(id: "invite-cancel")
        let cancelIdentity = cancelInvite.identity
        _ = receive(&cancelState, cancelInvite, now: 0)
        _ = cancelState.reduce(.answer(identity: cancelIdentity, actionID: "c1"), now: 1)
        let cancelEffects = cancelState.reduce(.cancel(identity: cancelIdentity), now: 2)
        #expect(cancelEffects == [
            .hangupPending(identity: cancelIdentity),
            endSystem(cancelIdentity),
            .failAnswer(identity: cancelIdentity, actionID: "c1")
        ])
        #expect(cancelState.phase == .canceled(cancelIdentity))
        #expect(cancelState.abandonedIdentities.contains(cancelIdentity))
        #expect(cancelState.pendingAnswerActionID == nil)
        #expect(cancelState.resolvedAnswerActionIDs.contains("c1"))
        let late = cancelState.reduce(
            .answerAccepted(identity: cancelIdentity, callID: "late-call"),
            now: 3
        )
        #expect(late == [.hangupRemote(identity: cancelIdentity, callID: "late-call")])
        let repeatedLate = cancelState.reduce(
            .answerAccepted(identity: cancelIdentity, callID: "late-call"),
            now: 4
        )
        #expect(repeatedLate.isEmpty)

        // Teardown while answering keeps abandoned identity for late hangup.
        var teardownState = CallState()
        _ = teardownState.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&teardownState, invite, now: 0)
        _ = teardownState.reduce(.answer(identity: identity, actionID: "t1"), now: 1)
        let teardown = teardownState.reduce(.teardown, now: 2)
        #expect(teardown == [
            .hangupPending(identity: identity),
            endSystem(identity),
            .failAnswer(identity: identity, actionID: "t1")
        ])
        #expect(teardownState.phase == .idle)
        #expect(teardownState.abandonedIdentities.contains(identity))
        #expect(teardownState.resolvedAnswerActionIDs.contains("t1"))
        let lateAfterTeardown = teardownState.reduce(
            .answerAccepted(identity: identity, callID: "late-call"),
            now: 3
        )
        #expect(lateAfterTeardown == [.hangupRemote(identity: identity, callID: "late-call")])
        let repeatedAfterTeardown = teardownState.reduce(
            .answerAccepted(identity: identity, callID: "late-call"),
            now: 4
        )
        #expect(repeatedAfterTeardown.isEmpty)

        // Reset while answering also preserves the abandoned identity until settled.
        var resetState = CallState()
        _ = resetState.reduce(.setAuthenticated(true), now: 0)
        let resetInvite = makeInvite(id: "invite-reset")
        let resetIdentity = resetInvite.identity
        _ = receive(&resetState, resetInvite, now: 0)
        _ = resetState.reduce(.answer(identity: resetIdentity, actionID: "r1"), now: 1)
        let resetEffects = resetState.reduce(.reset, now: 2)
        #expect(resetEffects == [
            .hangupPending(identity: resetIdentity),
            endSystem(resetIdentity),
            .failAnswer(identity: resetIdentity, actionID: "r1")
        ])
        #expect(resetState.phase == .idle)
        #expect(!resetState.isAuthenticated)
        #expect(resetState.completedCompletionIDs.isEmpty)
        #expect(resetState.seenInviteIdentities.isEmpty)
        #expect(resetState.resolvedAnswerActionIDs.isEmpty)
        #expect(resetState.abandonedIdentities.contains(resetIdentity))
        let lateAfterReset = resetState.reduce(
            .answerAccepted(identity: resetIdentity, callID: "late-call"),
            now: 3
        )
        #expect(lateAfterReset == [.hangupRemote(identity: resetIdentity, callID: "late-call")])
        let repeatedAfterReset = resetState.reduce(
            .answerAccepted(identity: resetIdentity, callID: "late-call"),
            now: 4
        )
        #expect(repeatedAfterReset.isEmpty)
    }

    @Test func answeringTimeoutResolvesPendingActionFailureAndLateAcceptanceHangup() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite(expiresAt: 100)
        let identity = invite.identity
        _ = receive(&state, invite, now: 0)
        _ = state.reduce(.answer(identity: identity, actionID: "timeout-a"), now: 10)
        #expect(state.phase == .answering(identity))
        let early = state.reduce(.tick(now: 39), now: 39)
        #expect(early.isEmpty)
        let deadlineEffects = state.reduce(.tick(now: 40), now: 40)
        #expect(deadlineEffects == [
            .hangupPending(identity: identity),
            endSystem(identity),
            .failAnswer(identity: identity, actionID: "timeout-a")
        ])
        #expect(state.phase == .ended(identity, callID: "unanswered-invite-1", reason: .failed))
        #expect(state.pendingAnswerActionID == nil)
        #expect(state.abandonedIdentities.contains(identity))
        let late = state.reduce(
            .answerAccepted(identity: identity, callID: "late-call"),
            now: 41
        )
        #expect(late == [.hangupRemote(identity: identity, callID: "late-call")])
    }

    @Test func connectingTimeoutCancelsActivationHangsUpAndLateActivationDeactivatesOnce() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite(id: "invite-2", expiresAt: 200)
        let identity = invite.identity
        _ = receive(&state, invite, now: 10)
        _ = state.reduce(.answer(identity: identity, actionID: "conn-a"), now: 20)
        let accepted = state.reduce(
            .answerAccepted(identity: identity, callID: "call-2"),
            now: 21
        )
        let pendingID = activationID(in: accepted, callID: "call-2", identity: identity) ?? ""
        #expect(state.phase == .connecting(identity, callID: "call-2"))
        #expect(state.reduce(.tick(now: 50), now: 50).isEmpty)
        let deadlineEffects = state.reduce(.tick(now: 51), now: 51)
        #expect(deadlineEffects == [
            .cancelOutstandingActivation(identity: identity, callID: "call-2", activationID: pendingID),
            .deactivateAudio(identity: identity, callID: "call-2"),
            .hangupRemote(identity: identity, callID: "call-2"),
            endSystem(identity)
        ])
        #expect(state.phase == .ended(identity, callID: "call-2", reason: .failed))
        #expect(state.pendingActivationID == nil)
        #expect(state.activeCallID == nil)
        let lateActivation = state.reduce(
            .audioActivated(identity: identity, callID: "call-2", activationID: pendingID),
            now: 52
        )
        #expect(lateActivation == [.deactivateAudio(identity: identity, callID: "call-2")])
        let repeatedLate = state.reduce(
            .audioActivated(identity: identity, callID: "call-2", activationID: pendingID),
            now: 53
        )
        #expect(repeatedLate.isEmpty)
    }

    @Test func duplicatePushWithNewCompletionIDReportsAgainAndCompletesEachCallbackOnce() {
        var state = CallState()
        var adapter = MockCallAdapter()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity

        let first = receive(&state, invite, pushID: "push-1", completionID: "c1", now: 0)
        #expect(first == [report(identity), complete("push-1", "c1")])
        let second = receive(&state, invite, pushID: "push-1", completionID: "c2", now: 1)
        #expect(second == [report(identity), complete("push-1", "c2")])
        let duplicateCallback = receive(&state, invite, pushID: "push-1", completionID: "c2", now: 2)
        #expect(duplicateCallback.isEmpty)

        #expect(state.phase == .ringing(identity))
        #expect(state.lastRejection == .duplicateInvite)
        adapter.execute(first)
        adapter.execute(second)
        adapter.execute(duplicateCallback)
        #expect(adapter.reportedIdentities == [identity, identity])
        #expect(adapter.completedPushIDs == ["push-1", "push-1"])
        #expect(adapter.executedCompletionIDs == ["c1", "c2"])
        #expect(adapter.endedReportedIdentities.isEmpty)
        #expect(adapter.endedSystemCallIdentities.isEmpty)
        #expect(adapter.systemCallIDs[identity] != nil)

        adapter.execute(complete("push-1", "c2"))
        #expect(adapter.completedPushIDs == ["push-1", "push-1"])
    }

    @Test func duplicateAndBusyAndStaleInvitesReportThenEndOnlyTheirScopedIdentity() {
        var state = CallState()
        var adapter = MockCallAdapter()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite(sequence: 5)
        let identity = invite.identity
        adapter.execute(receive(&state, invite, now: 0))

        // Duplicate invite after decline: report + immediate end + complete last.
        let decline = state.reduce(.decline(identity: identity), now: 1)
        #expect(decline == [.declineRemote(identity: identity), endSystem(identity)])
        adapter.execute(decline)
        #expect(state.phase == .declined(identity))

        let duplicate = receive(&state, invite, pushID: "push-2", completionID: "c2", now: 2)
        #expect(duplicate == [
            report(identity),
            endReported(identity),
            complete("push-2", "c2")
        ])
        #expect(state.phase == .declined(identity))
        #expect(state.lastRejection == .duplicateInvite)
        adapter.execute(duplicate)
        #expect(adapter.reportedIdentities == [identity, identity])
        #expect(adapter.endedReportedIdentities == [identity])
        #expect(adapter.endedSystemCallIdentities == [identity])
        #expect(adapter.completedPushIDs == ["push-invite-1", "push-2"])

        // Stale sequence for the same conversation reports and ends immediately.
        let staleInvite = makeInvite(id: "invite-stale", sequence: 4)
        let staleIdentity = staleInvite.identity
        let staleEffects = receive(
            &state,
            staleInvite,
            pushID: "push-stale",
            completionID: "comp-stale",
            now: 3
        )
        #expect(staleEffects == [
            report(staleIdentity),
            endReported(staleIdentity),
            complete("push-stale", "comp-stale")
        ])
        #expect(state.lastRejection == .staleInvite)
        #expect(state.phase == .declined(identity))

        // Newer sequence rings again.
        let newer = makeInvite(id: "invite-2", sequence: 6)
        let newerEffects = receive(&state, newer, now: 4)
        #expect(newerEffects == [
            report(newer.identity),
            complete("push-invite-2", "comp-invite-2")
        ])
        #expect(state.phase == .ringing(newer.identity))
    }

    @Test func busyDistinctInviteReportsEndsAndIsRemembered() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let activeInvite = makeInvite(id: "invite-1", sequence: 1)
        let activeIdentity = activeInvite.identity
        _ = receive(&state, activeInvite, now: 0)

        let busyInvite = makeInvite(id: "invite-busy", sequence: 9)
        let busyIdentity = busyInvite.identity
        let busyEffects = receive(
            &state,
            busyInvite,
            pushID: "push-busy",
            completionID: "comp-busy",
            now: 1
        )
        #expect(busyEffects == [
            report(busyIdentity),
            endReported(busyIdentity),
            complete("push-busy", "comp-busy")
        ])
        #expect(state.lastRejection == .alreadyActive)
        #expect(state.phase == .ringing(activeIdentity))
        #expect(state.seenInviteIdentities.contains(busyIdentity))

        // Ending A must not let remembered busy invite ring later.
        _ = state.reduce(.decline(identity: activeIdentity), now: 2)
        #expect(state.phase == .declined(activeIdentity))
        let redelivery = receive(
            &state,
            busyInvite,
            pushID: "push-busy",
            completionID: "comp-busy-2",
            now: 3
        )
        #expect(redelivery == [
            report(busyIdentity),
            endReported(busyIdentity),
            complete("push-busy", "comp-busy-2")
        ])
        #expect(state.phase == .declined(activeIdentity))
        #expect(state.lastRejection == .duplicateInvite)
    }

    @Test func expiredInviteDeliveryReportsEndsMarksMissedThenCompletesLast() {
        var state = CallState()
        var adapter = MockCallAdapter()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let expiredInvite = makeInvite(id: "invite-expired", expiresAt: 50)
        let identity = expiredInvite.identity
        let effects = receive(&state, expiredInvite, now: 60)
        #expect(effects == [
            report(identity),
            endReported(identity),
            .markMissed(identity: identity),
            complete("push-invite-expired", "comp-invite-expired")
        ])
        #expect(effects.last == complete("push-invite-expired", "comp-invite-expired"))
        #expect(state.phase == .missed(identity))
        #expect(!state.audioActive)
        adapter.execute(effects)
        #expect(adapter.reportedIdentities == [identity])
        #expect(adapter.endedReportedIdentities == [identity])
        #expect(adapter.completedPushIDs == ["push-invite-expired"])
    }

    @Test func r3SameInviteIDInAnotherScopeReportsAndEndsOnlyThatScope() {
        var state = CallState()
        var adapter = MockCallAdapter()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let inviteA = makeInvite(id: "invite-x", scope: scope)
        let identityA = inviteA.identity
        let inviteB = makeInvite(id: "invite-x", scope: otherScope)
        let identityB = inviteB.identity
        #expect(identityA != identityB)

        adapter.execute(receive(&state, inviteA, pushID: "push-A", completionID: "comp-A", now: 0))
        let pushB = receive(&state, inviteB, pushID: "push-B", completionID: "comp-B", now: 1)
        #expect(pushB == [
            report(identityB),
            endReported(identityB),
            complete("push-B", "comp-B")
        ])
        #expect(state.lastRejection == .alreadyActive)
        #expect(state.phase == .ringing(identityA))
        #expect(state.currentInvite?.identity == identityA)
        adapter.execute(pushB)
        #expect(adapter.reportedIdentities == [identityA, identityB])
        #expect(adapter.endedReportedIdentities == [identityB])
        // Adapter mapped each scoped identity to its own system UUID and ended only B.
        #expect(adapter.systemCallIDs[identityA] != nil)
        #expect(adapter.systemCallIDs[identityB] == nil)

        // Scope A's live call is still answerable.
        let answerA = state.reduce(.answer(identity: identityA, actionID: "a-A"), now: 2)
        #expect(answerA == [.requestAnswer(identity: identityA)])
        #expect(state.phase == .answering(identityA))

        // X declined in A still rings in B.
        var declinedA = CallState()
        _ = declinedA.reduce(.setAuthenticated(true), now: 0)
        _ = receive(&declinedA, inviteA, now: 0)
        _ = declinedA.reduce(.decline(identity: identityA), now: 1)
        let ringB = receive(&declinedA, inviteB, pushID: "push-B2", completionID: "comp-B2", now: 2)
        #expect(ringB == [report(identityB), complete("push-B2", "comp-B2")])
        #expect(declinedA.phase == .ringing(identityB))
    }

    @Test func r3SameInviteIDInAnotherConversationOfSameScopeIsIsolated() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let inviteA = makeInvite(id: "invite-x", conversationID: "conv-1")
        let inviteB = makeInvite(id: "invite-x", conversationID: "conv-2")
        let identityA = inviteA.identity
        let identityB = inviteB.identity
        #expect(identityA != identityB)

        _ = receive(&state, inviteA, now: 0)
        let pushB = receive(&state, inviteB, pushID: "push-B", completionID: "comp-B", now: 1)
        #expect(pushB == [
            report(identityB),
            endReported(identityB),
            complete("push-B", "comp-B")
        ])
        #expect(state.phase == .ringing(identityA))

        var declinedA = CallState()
        _ = declinedA.reduce(.setAuthenticated(true), now: 0)
        _ = receive(&declinedA, inviteA, now: 0)
        _ = declinedA.reduce(.decline(identity: identityA), now: 1)
        let ringB = receive(&declinedA, inviteB, pushID: "push-B2", completionID: "comp-B2", now: 2)
        #expect(ringB == [report(identityB), complete("push-B2", "comp-B2")])
        #expect(declinedA.phase == .ringing(identityB))
    }

    @Test func r3LateAnswerAcceptedForADoesNotAffectActiveB() {
        var state = CallState()
        var adapter = MockCallAdapter()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let inviteA = makeInvite(id: "invite-x", conversationID: "conv-1")
        let identityA = inviteA.identity
        _ = receive(&state, inviteA, now: 0)
        _ = state.reduce(.answer(identity: identityA, actionID: "aA"), now: 1)
        let teardownA = state.reduce(.teardown, now: 2)
        #expect(teardownA == [
            .hangupPending(identity: identityA),
            endSystem(identityA),
            .failAnswer(identity: identityA, actionID: "aA")
        ])

        // Start and activate a different call B.
        let inviteB = makeInvite(id: "invite-B", conversationID: "conv-2")
        let identityB = inviteB.identity
        _ = receive(&state, inviteB, now: 3)
        _ = state.reduce(.answer(identity: identityB, actionID: "aB"), now: 4)
        let acceptedB = state.reduce(.answerAccepted(identity: identityB, callID: "call-B"), now: 5)
        let activationB = activationID(in: acceptedB, callID: "call-B", identity: identityB) ?? ""
        _ = state.reduce(
            .audioActivated(identity: identityB, callID: "call-B", activationID: activationB),
            now: 6
        )
        #expect(state.phase == .active(identityB, callID: "call-B"))
        #expect(state.audioActive)

        let lateA = state.reduce(
            .answerAccepted(identity: identityA, callID: "late-A"),
            now: 7
        )
        #expect(lateA == [.hangupRemote(identity: identityA, callID: "late-A")])
        #expect(state.phase == .active(identityB, callID: "call-B"))
        #expect(state.audioActive)
        adapter.execute(lateA)
        #expect(adapter.remoteHangupCalls == [
            MockCallReference(identity: identityA, callID: "late-A")
        ])
        let repeatedLateA = state.reduce(
            .answerAccepted(identity: identityA, callID: "late-A"),
            now: 8
        )
        #expect(repeatedLateA.isEmpty)

        // Late rejection from A does not touch B either.
        let lateRejectA = state.reduce(.answerRejected(identity: identityA), now: 9)
        #expect(lateRejectA.isEmpty)
        #expect(state.phase == .active(identityB, callID: "call-B"))
    }

    @Test func hBLateActivationFromAWhileBActiveNeverDeactivatesB() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)

        // Call A runs and ends.
        let inviteA = makeInvite(id: "invite-A")
        let identityA = inviteA.identity
        _ = receive(&state, inviteA, now: 0)
        _ = state.reduce(.answer(identity: identityA, actionID: "aA"), now: 1)
        let acceptedA = state.reduce(.answerAccepted(identity: identityA, callID: "call-A"), now: 2)
        let activationA = activationID(in: acceptedA, callID: "call-A", identity: identityA) ?? ""
        _ = state.reduce(
            .audioActivated(identity: identityA, callID: "call-A", activationID: activationA),
            now: 3
        )
        _ = state.reduce(.remoteEnded(identity: identityA, callID: "call-A"), now: 4)
        #expect(state.phase == .ended(identityA, callID: "call-A", reason: .remoteHangup))

        // Call B becomes active and owns audio.
        let inviteB = makeInvite(id: "invite-B", sequence: 2)
        let identityB = inviteB.identity
        _ = receive(&state, inviteB, now: 5)
        _ = state.reduce(.answer(identity: identityB, actionID: "aB"), now: 6)
        let acceptedB = state.reduce(.answerAccepted(identity: identityB, callID: "call-B"), now: 7)
        let activationB = activationID(in: acceptedB, callID: "call-B", identity: identityB) ?? ""
        _ = state.reduce(
            .audioActivated(identity: identityB, callID: "call-B", activationID: activationB),
            now: 8
        )
        #expect(state.phase == .active(identityB, callID: "call-B"))
        #expect(state.audioActive)

        // Late activation from A must not deactivate B's audio.
        let lateA = state.reduce(
            .audioActivated(identity: identityA, callID: "call-A", activationID: activationA),
            now: 9
        )
        #expect(lateA.isEmpty)
        #expect(state.audioActive)
        #expect(state.phase == .active(identityB, callID: "call-B"))
        #expect(state.lastRejection == .staleEvent)

        // Once no call owns audio, a late activation from A deactivates once.
        _ = state.reduce(.remoteEnded(identity: identityB, callID: "call-B"), now: 10)
        let lateAfterB = state.reduce(
            .audioActivated(identity: identityA, callID: "call-A", activationID: activationA),
            now: 11
        )
        #expect(lateAfterB == [.deactivateAudio(identity: identityA, callID: "call-A")])
        let repeatedLate = state.reduce(
            .audioActivated(identity: identityA, callID: "call-A", activationID: activationA),
            now: 12
        )
        #expect(repeatedLate.isEmpty)
    }

    @Test func interruptionCancelsOutstandingActivationAndOldIDCannotSatisfyNewRequest() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&state, invite, now: 0)
        _ = state.reduce(.answer(identity: identity, actionID: "a1"), now: 1)
        let accepted = state.reduce(.answerAccepted(identity: identity, callID: "call-1"), now: 2)
        let firstActivationID = activationID(in: accepted, callID: "call-1", identity: identity) ?? ""
        #expect(firstActivationID == "activation-invite-1-1")
        _ = state.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: firstActivationID),
            now: 3
        )
        _ = state.reduce(
            .setSpeaking(identity: identity, callID: "call-1", speaking: true),
            now: 4
        )

        let began = state.reduce(
            .audioInterruptionBegan(identity: identity, callID: "call-1"),
            now: 5
        )
        #expect(began == [.cancelLocalSpeech(identity: identity, callID: "call-1")])
        #expect(state.phase == .active(identity, callID: "call-1"))
        #expect(!state.audioActive)
        #expect(state.audioInterrupted)
        #expect(!state.isSpeaking)

        let ended = state.reduce(
            .audioInterruptionEnded(identity: identity, callID: "call-1"),
            now: 6
        )
        #expect(ended == [
            .activateAudio(
                identity: identity,
                callID: "call-1",
                activationID: "activation-invite-1-2"
            )
        ])
        #expect(!state.audioActive)

        // An old activation ID cannot satisfy the newer request.
        let oldActivation = state.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: firstActivationID),
            now: 7
        )
        #expect(oldActivation.isEmpty)
        #expect(state.lastRejection == .staleEvent)
        #expect(!state.audioActive)

        // Another interruption while resume activation is pending cancels it.
        let secondInterruption = state.reduce(
            .audioInterruptionBegan(identity: identity, callID: "call-1"),
            now: 8
        )
        #expect(secondInterruption == [
            .cancelOutstandingActivation(
                identity: identity,
                callID: "call-1",
                activationID: "activation-invite-1-2"
            )
        ])
        #expect(state.pendingActivationID == nil)
        #expect(state.audioInterrupted)

        let resumed = state.reduce(
            .audioInterruptionEnded(identity: identity, callID: "call-1"),
            now: 9
        )
        #expect(resumed == [
            .activateAudio(
                identity: identity,
                callID: "call-1",
                activationID: "activation-invite-1-3"
            )
        ])
        _ = state.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: "activation-invite-1-3"),
            now: 10
        )
        #expect(state.audioActive)
        #expect(!state.audioInterrupted)
        #expect(state.phase == .active(identity, callID: "call-1"))

        _ = state.reduce(.remoteEnded(identity: identity, callID: "call-1"), now: 11)
        let lateActivation = state.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: "activation-invite-1-3"),
            now: 12
        )
        #expect(lateActivation == [.deactivateAudio(identity: identity, callID: "call-1")])
        let repeatedLate = state.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: "activation-invite-1-3"),
            now: 13
        )
        #expect(repeatedLate.isEmpty)
    }

    @Test func interruptedThenRemoteEndedDeactivatesAudioOnce() {
        var (state, invite, effects) = activeState()
        let identity = invite.identity
        var adapter = MockCallAdapter()
        adapter.execute(effects)
        _ = state.reduce(.setSpeaking(identity: identity, callID: "call-1", speaking: true), now: 4)
        let interruption = state.reduce(
            .audioInterruptionBegan(identity: identity, callID: "call-1"),
            now: 5
        )
        #expect(interruption == [.cancelLocalSpeech(identity: identity, callID: "call-1")])
        adapter.execute(interruption)
        #expect(state.audioInterrupted)
        #expect(!state.audioActive)

        let remoteEnd = state.reduce(.remoteEnded(identity: identity, callID: "call-1"), now: 6)
        #expect(remoteEnd == [
            .deactivateAudio(identity: identity, callID: "call-1"),
            endSystem(identity)
        ])
        adapter.execute(remoteEnd)
        #expect(state.phase == .ended(identity, callID: "call-1", reason: .remoteHangup))
        #expect(!state.audioActive)
        #expect(!state.audioInterrupted)
        #expect(!state.isSpeaking)
        #expect(state.reduce(.remoteEnded(identity: identity, callID: "call-1"), now: 7).isEmpty)

        let deactivateCount = adapter.executedEffects.filter { effect in
            if case .deactivateAudio = effect { return true }
            return false
        }.count
        #expect(deactivateCount == 1)
        #expect(adapter.endedSystemCallIdentities == [identity])
        #expect(!adapter.remoteWorkContinues)
    }

    @Test func remoteEndedWhileActivationPendingCancelsAndDeactivates() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&state, invite, now: 0)
        _ = state.reduce(.answer(identity: identity, actionID: "a1"), now: 1)
        let accepted = state.reduce(.answerAccepted(identity: identity, callID: "call-1"), now: 2)
        let pendingID = activationID(in: accepted, callID: "call-1", identity: identity) ?? ""

        let remoteEnd = state.reduce(.remoteEnded(identity: identity, callID: "call-1"), now: 3)
        #expect(remoteEnd == [
            .cancelOutstandingActivation(identity: identity, callID: "call-1", activationID: pendingID),
            .deactivateAudio(identity: identity, callID: "call-1"),
            endSystem(identity)
        ])
        #expect(state.pendingActivationID == nil)
        #expect(state.phase == .ended(identity, callID: "call-1", reason: .remoteHangup))
    }

    @Test func remoteCanceledEndsSystemCallWithoutDecline() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&state, invite, now: 0)

        let effects = state.reduce(.remoteCanceled(identity: identity), now: 1)
        #expect(effects == [endSystem(identity)])
        #expect(state.phase == .canceled(identity))
        #expect(state.abandonedIdentities.contains(identity))

        let lateAccepted = state.reduce(
            .answerAccepted(identity: identity, callID: "late-call"),
            now: 2
        )
        #expect(lateAccepted == [.hangupRemote(identity: identity, callID: "late-call")])
        let repeated = state.reduce(
            .answerAccepted(identity: identity, callID: "late-call"),
            now: 3
        )
        #expect(repeated.isEmpty)

        let staleCancel = state.reduce(.remoteCanceled(identity: identity), now: 4)
        #expect(staleCancel.isEmpty)
        #expect(state.lastRejection == .staleEvent)
    }

    @Test func declineCancelAndExpiryEmitEndSystemCallAndResolveAnswerFailures() {
        // Decline while ringing.
        var declineState = CallState()
        _ = declineState.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&declineState, invite, now: 0)
        let decline = declineState.reduce(.decline(identity: identity), now: 1)
        #expect(decline == [.declineRemote(identity: identity), endSystem(identity)])
        #expect(declineState.phase == .declined(identity))

        // Cancel while ringing.
        var cancelRing = CallState()
        _ = cancelRing.reduce(.setAuthenticated(true), now: 0)
        _ = receive(&cancelRing, invite, now: 0)
        let cancelRingEffects = cancelRing.reduce(.cancel(identity: identity), now: 1)
        #expect(cancelRingEffects == [.declineRemote(identity: identity), endSystem(identity)])
        #expect(cancelRing.phase == .canceled(identity))

        // Ringing expiry tick.
        var tickState = CallState()
        _ = tickState.reduce(.setAuthenticated(true), now: 0)
        let expiring = makeInvite(id: "invite-exp", expiresAt: 50)
        let expiringIdentity = expiring.identity
        _ = receive(&tickState, expiring, now: 0)
        #expect(tickState.reduce(.tick(now: 49), now: 49).isEmpty)
        let missed = tickState.reduce(.tick(now: 50), now: 50)
        #expect(missed == [
            .markMissed(identity: expiringIdentity),
            endSystem(expiringIdentity)
        ])
        #expect(tickState.phase == .missed(expiringIdentity))
        let lateAnswer = tickState.reduce(
            .answer(identity: expiringIdentity, actionID: "late-a"),
            now: 51
        )
        #expect(lateAnswer == [.failAnswer(identity: expiringIdentity, actionID: "late-a")])
        #expect(tickState.lastRejection == .notRinging)
        #expect(tickState.resolvedAnswerActionIDs.contains("late-a"))

        // Answer exactly at deadline misses and resolves the action as failure.
        var boundaryState = CallState()
        _ = boundaryState.reduce(.setAuthenticated(true), now: 0)
        let boundaryInvite = makeInvite(id: "invite-2", expiresAt: 50)
        let boundaryIdentity = boundaryInvite.identity
        _ = receive(&boundaryState, boundaryInvite, now: 0)
        let boundary = boundaryState.reduce(
            .answer(identity: boundaryIdentity, actionID: "boundary-a"),
            now: 50
        )
        #expect(boundary == [
            .markMissed(identity: boundaryIdentity),
            endSystem(boundaryIdentity),
            .failAnswer(identity: boundaryIdentity, actionID: "boundary-a")
        ])
        #expect(boundaryState.lastRejection == .expired)
        #expect(boundaryState.phase == .missed(boundaryIdentity))
        #expect(!boundaryState.audioActive)

        // Remote answer rejection ends system call and fails the pending action.
        var answering = CallState()
        _ = answering.reduce(.setAuthenticated(true), now: 0)
        _ = receive(&answering, invite, now: 0)
        _ = answering.reduce(.answer(identity: identity, actionID: "reject-a"), now: 1)
        let rejected = answering.reduce(.answerRejected(identity: identity), now: 2)
        #expect(rejected == [
            endSystem(identity),
            .failAnswer(identity: identity, actionID: "reject-a")
        ])
        #expect(answering.phase == .ended(identity, callID: "unanswered-invite-1", reason: .failed))
        #expect(!answering.audioActive)
        let lateActivation = answering.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: "activation-invite-1-1"),
            now: 3
        )
        #expect(lateActivation == [.deactivateAudio(identity: identity, callID: "call-1")])
        #expect(!answering.audioActive)
    }

    @Test func teardownFromActiveReleasesOnceAndIgnoresLateEventsUntilReset() {
        var (state, invite, effects) = activeState()
        let identity = invite.identity
        var adapter = MockCallAdapter()
        adapter.execute(effects)
        _ = state.reduce(.setSpeaking(identity: identity, callID: "call-1", speaking: true), now: 4)

        let teardown = state.reduce(.teardown, now: 5)
        #expect(teardown == [
            .deactivateAudio(identity: identity, callID: "call-1"),
            .hangupRemote(identity: identity, callID: "call-1"),
            endSystem(identity)
        ])
        #expect(state.phase == .idle)
        #expect(state.activeCallID == nil)
        #expect(!state.audioActive)
        #expect(!state.isSpeaking)
        #expect(!state.muted)
        adapter.execute(teardown)
        #expect(adapter.remoteHangupCalls == [
            MockCallReference(identity: identity, callID: "call-1")
        ])
        #expect(adapter.endedSystemCallIdentities == [identity])
        #expect(!adapter.remoteWorkContinues)
        #expect(state.reduce(.teardown, now: 6).isEmpty)

        let lateAccept = state.reduce(
            .answerAccepted(identity: identity, callID: "call-1"),
            now: 7
        )
        #expect(lateAccept.isEmpty)
        #expect(state.reduce(.remoteEnded(identity: identity, callID: "call-1"), now: 8).isEmpty)
        let lateAudio = state.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: "activation-invite-1-1"),
            now: 9
        )
        #expect(lateAudio == [.deactivateAudio(identity: identity, callID: "call-1")])
        let repeatedLateAudio = state.reduce(
            .audioActivated(identity: identity, callID: "call-1", activationID: "activation-invite-1-1"),
            now: 10
        )
        #expect(repeatedLateAudio.isEmpty)
        let lateInterruption = state.reduce(
            .audioInterruptionBegan(identity: identity, callID: "call-1"),
            now: 11
        )
        #expect(lateInterruption.isEmpty)
        #expect(state.lastRejection == .staleEvent)

        _ = state.reduce(.reset, now: 12)
        #expect(!state.isAuthenticated)
        #expect(state.completedCompletionIDs.isEmpty)
        #expect(state.seenInviteIdentities.isEmpty)
        #expect(state.resolvedAnswerActionIDs.isEmpty)
        _ = state.reduce(.setAuthenticated(true), now: 13)
        let freshInvite = makeInvite(id: "invite-1", sequence: 1)
        let fresh = receive(&state, freshInvite, now: 14)
        #expect(fresh == [
            report(freshInvite.identity),
            complete("push-invite-1", "comp-invite-1")
        ])
        #expect(state.phase == .ringing(freshInvite.identity))
    }

    @Test func teardownWhileActivationPendingCancelsOutstandingActivation() {
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        let invite = makeInvite()
        let identity = invite.identity
        _ = receive(&state, invite, now: 0)
        _ = state.reduce(.answer(identity: identity, actionID: "a1"), now: 1)
        let accepted = state.reduce(.answerAccepted(identity: identity, callID: "call-1"), now: 2)
        let pendingID = activationID(in: accepted, callID: "call-1", identity: identity) ?? ""

        let teardown = state.reduce(.teardown, now: 3)
        #expect(teardown == [
            .cancelOutstandingActivation(identity: identity, callID: "call-1", activationID: pendingID),
            .deactivateAudio(identity: identity, callID: "call-1"),
            .hangupRemote(identity: identity, callID: "call-1"),
            endSystem(identity)
        ])
        #expect(state.phase == .idle)
        #expect(state.pendingActivationID == nil)
    }

    @Test func muteOnlyAppliesToActiveCallAndIsIdempotent() {
        var (state, invite, _) = activeState()
        let identity = invite.identity
        let mute = state.reduce(.setMuted(identity: identity, callID: "call-1", muted: true), now: 10)
        #expect(mute == [.setMuted(identity: identity, callID: "call-1", muted: true)])
        #expect(state.muted)
        #expect(
            state.reduce(.setMuted(identity: identity, callID: "call-1", muted: true), now: 11).isEmpty
        )
        let unmute = state.reduce(.setMuted(identity: identity, callID: "call-1", muted: false), now: 12)
        #expect(unmute == [.setMuted(identity: identity, callID: "call-1", muted: false)])
        #expect(!state.muted)
        let wrongCall = state.reduce(.setMuted(identity: identity, callID: "other-call", muted: true), now: 13)
        #expect(wrongCall.isEmpty)
        #expect(state.lastRejection == .notActive)
    }

    @Test func stoppingSpeechNeverInterruptsRemoteWork() {
        var (state, invite, effects) = activeState()
        let identity = invite.identity
        var adapter = MockCallAdapter()
        adapter.execute(effects)
        #expect(adapter.remoteWorkContinues)
        _ = state.reduce(.setSpeaking(identity: identity, callID: "call-1", speaking: true), now: 4)
        let stopEffects = state.reduce(.stopSpeaking(identity: identity, callID: "call-1"), now: 5)
        #expect(stopEffects == [.cancelLocalSpeech(identity: identity, callID: "call-1")])
        adapter.execute(stopEffects)

        #expect(!state.isSpeaking)
        #expect(state.audioActive)
        #expect(state.phase == .active(identity, callID: "call-1"))
        #expect(state.reduce(.stopSpeaking(identity: identity, callID: "call-1"), now: 6).isEmpty)
        #expect(adapter.remoteHangupCalls.isEmpty)
        #expect(adapter.remoteWorkContinues)
        #expect(!adapter.executedEffects.contains { effect in
            switch effect {
            case .deactivateAudio, .hangupRemote, .endSystemCall:
                return true
            default:
                return false
            }
        })
    }

    @Test func mockAdapterMapsScopedIdentitiesAndTiesRemoteWorkToAnswerNotAudio() {
        let identityA = makeInvite(id: "invite-x", scope: scope).identity
        let identityB = makeInvite(id: "invite-x", scope: otherScope).identity
        var adapter = MockCallAdapter()
        adapter.execute(.reportIncoming(identity: identityA))
        adapter.execute(.reportIncoming(identity: identityB))
        let uuidA = adapter.systemCallIDs[identityA]
        let uuidB = adapter.systemCallIDs[identityB]
        #expect(uuidA != nil)
        #expect(uuidB != nil)
        #expect(uuidA != uuidB)

        adapter.execute(.endReportedCall(identity: identityB))
        #expect(adapter.systemCallIDs[identityA] != nil)
        #expect(adapter.systemCallIDs[identityB] == nil)

        adapter.execute(.requestAnswer(identity: identityA))
        #expect(adapter.remoteWorkContinues)
        adapter.execute(.deactivateAudio(identity: identityA, callID: "call-a"))
        adapter.execute(.cancelLocalSpeech(identity: identityA, callID: "call-a"))
        adapter.execute(
            .cancelOutstandingActivation(identity: identityA, callID: "call-a", activationID: "a1")
        )
        #expect(adapter.remoteWorkContinues)
        adapter.execute(.hangupRemote(identity: identityA, callID: "call-a"))
        #expect(!adapter.remoteWorkContinues)
    }

    @Test func mockAdapterSecondAnswerTapFailureDoesNotDropRemoteWork() {
        let invite = makeInvite()
        let identity = invite.identity
        var state = CallState()
        _ = state.reduce(.setAuthenticated(true), now: 0)
        _ = receive(&state, invite, now: 0)
        _ = state.reduce(.answer(identity: identity, actionID: "first"), now: 1)
        let doubleTap = state.reduce(.answer(identity: identity, actionID: "second"), now: 2)
        #expect(doubleTap == [.failAnswer(identity: identity, actionID: "second")])

        var adapter = MockCallAdapter()
        adapter.execute(.requestAnswer(identity: identity))
        adapter.execute(doubleTap)
        #expect(adapter.remoteWorkContinues)
        #expect(adapter.failedAnswerActionIDs == ["second"])

        let accepted = state.reduce(.answerAccepted(identity: identity, callID: "call-1"), now: 3)
        adapter.execute(accepted)
        #expect(adapter.remoteWorkContinues)
        #expect(adapter.succeededAnswerActionIDs == ["first"])

        adapter.execute(.endSystemCall(identity: identity))
        #expect(!adapter.remoteWorkContinues)
    }

    @Test func liveCallsAreNeverAvailable() {
        #expect(CallAvailability.liveCallsAvailable == false)
        #expect(!CallAvailability.unavailableExplanation.isEmpty)
        #expect(UnavailableCopy.liveCalls == CallAvailability.unavailableExplanation)
    }
}
