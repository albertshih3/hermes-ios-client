import Foundation
import Testing
@testable import Hermes

struct AuthorityConversationTests {
    private func scope(profile: String = "profile-a") -> AccountScope {
        AccountScope(
            accountID: "account-a",
            origin: "origin-a",
            profileID: profile,
            storedSessionID: "stored-a"
        )
    }

    private func session(profile: String = "profile-a") -> SessionKey {
        SessionKey(scope: scope(profile: profile), conversationID: "conv-1")
    }

    private func make(
        profile: String = "profile-a",
        sessionID: String = "sess-req"
    ) -> (AuthorityConversation, SocketID, RecordingGatewayTransport) {
        var conversation = AuthorityConversation(
            session: session(profile: profile),
            sessionID: sessionID
        )
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        return (conversation, socket, transport)
    }

    private func snapshot(
        id: Int,
        sessionID: String = "sess-live",
        epoch: String = "chat-a",
        lastSequence: Int = 0,
        prompts: String = "[]"
    ) -> String {
        "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"session_id\":\"\(sessionID)\",\"replay_epoch\":\"\(epoch)\",\"last_sequence\":\(lastSequence),\"prompts\":\(prompts),\"execution_generation\":9,\"running\":false}}"
    }

    private func snapshotResult(_ result: String, id: Int = 1) -> String {
        "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}"
    }

    private func event(
        _ type: String,
        sessionID: String = "sess-live",
        epoch: String? = "chat-a",
        seq: Int,
        payload: String
    ) -> String {
        let epochPart = epoch.map { ",\"replay_epoch\":\"\($0)\"" } ?? ""
        return "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"\(type)\",\"session_id\":\"\(sessionID)\"\(epochPart),\"seq\":\(seq),\"payload\":\(payload)}}"
    }

    private let readyTrue = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"gw-a","session_authority":true}}}"#
    private let approvalPrompt = #"{"kind":"approval","prompt_id":"p-1","execution_generation":7,"choices":["once","session","always","deny"],"command":"echo hi","description":"Run echo"}"#
    private let clarifyPrompt = #"{"kind":"clarify","prompt_id":"p-q","execution_generation":7,"choices":["Yes","No"],"question":"Continue?"}"#

    private func live(
        profile: String = "profile-a",
        requestedID: String = "sess-req",
        liveID: String = "sess-live",
        epoch: String = "chat-a",
        lastSequence: Int = 0,
        prompts: String = "[]"
    ) -> (AuthorityConversation, SocketID, RecordingGatewayTransport) {
        var (conversation, socket, transport) = make(profile: profile, sessionID: requestedID)
        _ = transport.deliver(readyTrue, to: &conversation, on: socket)
        _ = transport.deliver(
            snapshot(id: 1, sessionID: liveID, epoch: epoch, lastSequence: lastSequence, prompts: prompts),
            to: &conversation,
            on: socket
        )
        return (conversation, socket, transport)
    }

    // MARK: - Rule 1

    @Test func readyRequiresAuthorityTrueAndSendsExactResume() {
        var (conversation, socket, transport) = make()
        #expect(conversation.status == .awaitingReady)
        #expect(transport.recorded.isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.retry().isEmpty)

        let ignored = #"{"jsonrpc":"2.0","method":"event","params":{"type":"skin.changed"}}"#
        #expect(transport.deliver(ignored, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .awaitingReady)
        #expect(transport.recorded.isEmpty)

        let effects = transport.deliver(readyTrue, to: &conversation, on: socket)
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(transport.recorded == [
            #"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#
        ])
    }

    @Test func readyWithoutAuthorityIsWrongFormatAndSocketDropped() {
        for frame in [
            #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"gw-a"}}}"#,
            #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"gw-a","session_authority":false}}}"#,
            #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"gw-a","session_authority":null}}}"#
        ] {
            var (conversation, socket, transport) = make()
            #expect(transport.deliver(frame, to: &conversation, on: socket).isEmpty)
            #expect(conversation.status == .wrongFormat)
            #expect(conversation.presentedApprovals().isEmpty)
            #expect(transport.recorded.isEmpty)
            #expect(conversation.retry().isEmpty)
            #expect(conversation.receive(snapshot(id: 1), on: socket).isEmpty)
            #expect(conversation.status == .wrongFormat)

            let nextSocket = conversation.openSocket()
            #expect(nextSocket != socket)
            #expect(conversation.status == .awaitingReady)
            let effects = transport.deliver(readyTrue, to: &conversation, on: nextSocket)
            #expect(effects == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: nextSocket)])
            #expect(conversation.status == .recovering)
        }
    }

    @Test func nonIgnoredFirstFrameAndSecondReadyNeedNewSocket() {
        let firstFrames = [
            #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"sess-live","replay_epoch":"chat-a","seq":1,"payload":{}}}"#,
            #"{"jsonrpc":"2.0","id":"srv-1","method":"sudo","params":{}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"session_id":"sess-live"}}"#,
            "{broken"
        ]
        for frame in firstFrames {
            var (conversation, socket, transport) = make()
            #expect(transport.deliver(frame, to: &conversation, on: socket).isEmpty)
            #expect(conversation.status == .needsNewSocket)
            #expect(transport.recorded.isEmpty)
            #expect(conversation.receive(readyTrue, on: socket).isEmpty)
            let nextSocket = conversation.openSocket()
            #expect(conversation.receive(readyTrue, on: nextSocket).count == 1)
            #expect(conversation.status == .recovering)
        }

        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let readID = transport.recorded.count + 1
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsNewSocket)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.decide(token: token, choice: .allowOnce, now: 1).1.isEmpty)
        let nextSocket = conversation.openSocket()
        let ready2 = transport.deliver(readyTrue, to: &conversation, on: nextSocket)
        #expect(ready2 == [.send("{\"jsonrpc\":\"2.0\",\"id\":\(readID),\"method\":\"session.resume\",\"params\":{\"profile\":\"profile-a\",\"session_id\":\"sess-req\",\"omit_messages\":true}}", on: nextSocket)])
        #expect(conversation.status == .recovering)
    }

    // MARK: - Rule 2

    @Test func invalidSessionIDAndRefusedProfileStayIdleAndNeverSend() {
        let cases: [(String, String)] = [
            ("bad id", "profile-a"),
            ("caf\u{00E9}", "profile-a"),
            ("sess-req", ""),
            ("sess-req", " profile-a"),
            ("sess-req", "profile-a "),
            ("sess-req", "pro\nfile"),
            ("sess-req", "profile\u{7F}a")
        ]
        for (sessionID, profile) in cases {
            var (conversation, socket, transport) = make(profile: profile, sessionID: sessionID)
            #expect(conversation.status == .idle)
            #expect(transport.deliver(readyTrue, to: &conversation, on: socket).isEmpty)
            #expect(conversation.status == .idle)
            #expect(transport.recorded.isEmpty)
            #expect(conversation.receive(snapshot(id: 1), on: socket).isEmpty)
            #expect(conversation.retry().isEmpty)
            #expect(conversation.presentedApprovals().isEmpty)
            conversation.logOut()
            #expect(conversation.status == .idle)
            let again = conversation.openSocket()
            #expect(again.generation > socket.generation)
            #expect(conversation.status == .idle)
            #expect(transport.deliver(readyTrue, to: &conversation, on: again).isEmpty)
            #expect(transport.recorded.isEmpty)
        }
    }

    // MARK: - Rule 3

    @Test func readOutstandingSuspendsApprovalsHoldsEventsAndIgnoresServerRequests() {
        var (conversation, socket, transport) = live()
        // Gap starts a new read with id 2.
        let gap = event("status.update", seq: 5, payload: "{}")
        let readEffects = transport.deliver(gap, to: &conversation, on: socket)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)

        // Server request is ignored, not held, and never answered.
        let serverRequest = #"{"jsonrpc":"2.0","id":"srv-secret","method":"secret","params":{"env_var":"TOKEN","prompt":"Value"}}"#
        #expect(transport.deliver(serverRequest, to: &conversation, on: socket).isEmpty)
        // Session request is held while the read is outstanding.
        let heldRequest = event("approval.request", seq: 1, payload: approvalPrompt)
        #expect(transport.deliver(heldRequest, to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.recorded.count == 2)

        let reply = snapshot(id: 2, lastSequence: 0, prompts: "[]")
        #expect(transport.deliver(reply, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.id) == ["p-1"])
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }

        // A malformed frame starts a read that suspends and rejects the old token.
        let bad = transport.deliver("{malformed", to: &conversation, on: socket)
        #expect(bad == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        let (decision, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        #expect(decision == .rejected(.suspended))
        #expect(effects.isEmpty)
    }

    @Test func heldEventOverflowDropsThemAndTreatsReadAsFailed() {
        var (conversation, socket, transport) = make()
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket).count == 1)
        #expect(conversation.status == .recovering)
        for seq in 1...1024 {
            let payload = seq == 1 ? approvalPrompt : "{}"
            let type = seq == 1 ? "approval.request" : "status.update"
            #expect(transport.deliver(event(type, seq: seq, payload: payload), to: &conversation, on: socket).isEmpty)
        }
        #expect(conversation.status == .recovering)
        #expect(transport.recorded.count == 1)
        let overflow = transport.deliver(event("status.update", seq: 1025, payload: "{}"), to: &conversation, on: socket)
        #expect(overflow == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.deliver(snapshot(id: 2, lastSequence: 0, prompts: "[]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
    }

    // MARK: - Rule 4

    @Test func snapshotAdoptsReturnedSessionIDAndOffersPrompts() {
        var (conversation, socket, transport) = make()
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket).count == 1)
        let prompts = "[\(approvalPrompt),\(clarifyPrompt)]"
        #expect(transport.deliver(snapshot(id: 1, sessionID: "sess-returned", epoch: "chat-z", lastSequence: 4, prompts: prompts), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.id) == ["p-1"])
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "p-q", method: "clarify")])
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }

        // Events for the requested (pre-adoption) id are ignored.
        let originalIDEvent = event("status.update", sessionID: "sess-req", epoch: "chat-z", seq: 5, payload: "{}")
        #expect(transport.deliver(originalIDEvent, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().first?.token == token)

        // The adopted live id advances and closes the prompt.
        let adopted = event("approval.settled", sessionID: "sess-returned", epoch: "chat-z", seq: 5, payload: #"{"prompt_id":"p-1","execution_generation":7}"#)
        #expect(transport.deliver(adopted, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
    }

    @Test func snapshotValidationRequiresEveryFieldAndStartsNewRead() {
        let badResults = [
            #"[]"#,
            #"{"session_id":"bad id","replay_epoch":"chat-a","last_sequence":0,"prompts":[]}"#,
            #"{"session_id":"sess-live","replay_epoch":"bad epoch","last_sequence":0,"prompts":[]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":-1,"prompts":[]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":1.0,"prompts":[]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0,"prompts":{}}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0,"prompts":[{"prompt_id":"p-1","execution_generation":1,"choices":["once"]}]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0,"prompts":[{"kind":7,"prompt_id":"p-1","execution_generation":1,"choices":["once"]}]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0,"prompts":[{"kind":"approval","prompt_id":"bad id","execution_generation":1,"choices":["once"]}]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0,"prompts":[{"kind":"approval","prompt_id":"p-1","execution_generation":1},{"kind":"approval","prompt_id":"p-1","execution_generation":2}]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0,"prompts":[{"kind":"approval","prompt_id":"p-1","execution_generation":-1,"choices":["once"]}]}"#,
            #"{"session_id":"sess-live","replay_epoch":"chat-a","last_sequence":0,"prompts":[{"kind":"approval","prompt_id":"p-1","execution_generation":"1","choices":["once"]}]}"#
        ]
        for bad in badResults {
            var (conversation, socket, transport) = make()
            _ = transport.deliver(readyTrue, to: &conversation, on: socket)
            let effects = transport.deliver(snapshotResult(bad), to: &conversation, on: socket)
            #expect(effects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
            #expect(conversation.status == .recovering)
            #expect(conversation.presentedApprovals().isEmpty)
            #expect(conversation.desktopOnlyRequests.isEmpty)
        }
    }

    @Test func heldEventsApplyInOrderAfterSnapshotAndSkipCoveredSequences() {
        var (conversation, socket, transport) = make()
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket).count == 1)
        #expect(transport.deliver(event("approval.request", seq: 1, payload: approvalPrompt), to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver(event("status.update", seq: 2, payload: "{}"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.deliver(snapshot(id: 1, lastSequence: 0, prompts: "[]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.id) == ["p-1"])
        // Cursor is now 2: seq 3 settles, seq 2 is ignored.
        #expect(transport.deliver(event("approval.settled", seq: 2, payload: #"{"prompt_id":"other","execution_generation":1}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().count == 1)
        #expect(transport.deliver(event("approval.settled", seq: 3, payload: #"{"prompt_id":"p-1","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)

        // Held sequences already covered by last_sequence are skipped.
        var (covered, coveredSocket, coveredTransport) = make()
        _ = coveredTransport.deliver(readyTrue, to: &covered, on: coveredSocket)
        #expect(coveredTransport.deliver(event("approval.request", seq: 1, payload: approvalPrompt), to: &covered, on: coveredSocket).isEmpty)
        #expect(coveredTransport.deliver(snapshot(id: 1, lastSequence: 1, prompts: "[]"), to: &covered, on: coveredSocket).isEmpty)
        #expect(covered.status == .live)
        #expect(covered.presentedApprovals().isEmpty)
    }

    @Test func heldGapOrEpochMismatchStartsNewRead() {
        // Gap after snapshot.
        var (gapConversation, gapSocket, gapTransport) = make()
        _ = gapTransport.deliver(readyTrue, to: &gapConversation, on: gapSocket)
        #expect(gapTransport.deliver(event("status.update", seq: 2, payload: "{}"), to: &gapConversation, on: gapSocket).isEmpty)
        let gapEffects = gapTransport.deliver(snapshot(id: 1, lastSequence: 0, prompts: "[]"), to: &gapConversation, on: gapSocket)
        #expect(gapEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: gapSocket)])
        #expect(gapConversation.status == .recovering)

        // Held event with different epoch must be checked before seq <= cursor.
        var (epochConversation, epochSocket, epochTransport) = make()
        _ = epochTransport.deliver(readyTrue, to: &epochConversation, on: epochSocket)
        #expect(epochTransport.deliver(event("approval.request", epoch: "chat-b", seq: 1, payload: approvalPrompt), to: &epochConversation, on: epochSocket).isEmpty)
        let epochEffects = epochTransport.deliver(snapshot(id: 1, epoch: "chat-a", lastSequence: 5, prompts: "[]"), to: &epochConversation, on: epochSocket)
        #expect(epochEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: epochSocket)])
        #expect(epochConversation.status == .recovering)
        #expect(epochConversation.presentedApprovals().isEmpty)

        // Held event with missing epoch also needs a new read even at low seq.
        var (missingConversation, missingSocket, missingTransport) = make()
        _ = missingTransport.deliver(readyTrue, to: &missingConversation, on: missingSocket)
        #expect(missingTransport.deliver(event("approval.request", epoch: nil, seq: 1, payload: approvalPrompt), to: &missingConversation, on: missingSocket).isEmpty)
        let missingEffects = missingTransport.deliver(snapshot(id: 1, epoch: "chat-a", lastSequence: 5, prompts: "[]"), to: &missingConversation, on: missingSocket)
        #expect(missingEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: missingSocket)])
        #expect(missingConversation.status == .recovering)
    }

    @Test func newEpochLowSequenceIsNewReadLiveAndHeld() {
        // Live event: new epoch seq 1 even though cursor is 5.
        var (conversation, socket, transport) = live(lastSequence: 5)
        #expect(transport.deliver(event("approval.request", epoch: "chat-b", seq: 1, payload: approvalPrompt), to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)

        // Live event: missing epoch seq 1 even though cursor is 5.
        var (missing, missingSocket, missingTransport) = live(lastSequence: 5)
        #expect(missingTransport.deliver(event("approval.request", epoch: nil, seq: 1, payload: approvalPrompt), to: &missing, on: missingSocket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: missingSocket)])
        #expect(missing.status == .recovering)

        // Held event: snapshot says chat-a/5, held event says chat-b/1.
        var (held, heldSocket, heldTransport) = make()
        _ = heldTransport.deliver(readyTrue, to: &held, on: heldSocket)
        #expect(heldTransport.deliver(event("approval.request", epoch: "chat-b", seq: 1, payload: approvalPrompt), to: &held, on: heldSocket).isEmpty)
        #expect(heldTransport.deliver(snapshot(id: 1, epoch: "chat-a", lastSequence: 5, prompts: "[]"), to: &held, on: heldSocket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: heldSocket)])
        #expect(held.status == .recovering)
        #expect(held.presentedApprovals().isEmpty)
    }

    // MARK: - Rule 5

    @Test func liveEventsIgnoreOtherSessionAndCoveredSequences() {
        var (conversation, socket, transport) = live()
        #expect(transport.deliver(event("approval.request", sessionID: "other", seq: 1, payload: approvalPrompt), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)

        #expect(transport.deliver(event("approval.request", seq: 1, payload: approvalPrompt), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let changedCovered = event("approval.request", seq: 1, payload: #"{"kind":"approval","prompt_id":"p-1","execution_generation":7,"choices":["once"],"command":"echo changed"}"#)
        #expect(transport.deliver(changedCovered, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().first?.token == token)
        #expect(transport.recorded.count == 1)

        let gap = transport.deliver(event("status.update", seq: 3, payload: "{}"), to: &conversation, on: socket)
        #expect(gap == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
    }

    @Test func liveGapMissingEpochAndMalformedPayloadsTriggerOneReadPerFrame() {
        let badLiveEvents = [
            event("status.update", seq: 2, payload: "{}"),
            event("approval.request", epoch: nil, seq: 1, payload: approvalPrompt),
            event("approval.request", epoch: "chat-b", seq: 1, payload: approvalPrompt),
            event("approval.request", seq: 1, payload: #"{}"#),
            event("approval.request", seq: 1, payload: #"{"kind":7,"prompt_id":"p-1","execution_generation":1,"choices":["once"]}"#),
            event("clarify.request", seq: 1, payload: #"{"kind":"clarify","prompt_id":"bad id","execution_generation":1,"choices":[]}"#),
            event("approval.settled", seq: 1, payload: #"{"prompt_id":7,"execution_generation":1}"#)
        ]
        for bad in badLiveEvents {
            var (conversation, socket, transport) = live()
            let effects = transport.deliver(bad, to: &conversation, on: socket)
            #expect(effects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
            #expect(conversation.status == .recovering)
            #expect(conversation.presentedApprovals().isEmpty)
            #expect(conversation.desktopOnlyRequests.isEmpty)
        }

        var (conversation, socket, transport) = live()
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver("{broken", to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
    }

    @Test func snapshotRepliesWithoutProgressReachNeedsRetry() {
        var (conversation, socket, transport) = make()
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(snapshot(id: 1), to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(snapshot(id: 2), to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(snapshot(id: 3), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(transport.deliver("{broken", to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(transport.recorded.count == 3)
    }

    @Test func appliedEventResetsReadBudget() {
        var (conversation, socket, transport) = make()
        _ = transport.deliver(readyTrue, to: &conversation, on: socket)
        _ = transport.deliver(snapshot(id: 1), to: &conversation, on: socket)
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        _ = transport.deliver(snapshot(id: 2), to: &conversation, on: socket)
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        _ = transport.deliver(snapshot(id: 3), to: &conversation, on: socket)
        #expect(transport.deliver(event("status.update", seq: 1, payload: "{}"), to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
    }

    @Test func acceptedDecisionResetsReadBudget() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        _ = transport.deliver(snapshot(id: 2, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket)
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        _ = transport.deliver(snapshot(id: 3, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (decision, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        transport.record(effects)
        #expect(decision == .accepted(rpcRequestID: "p-1", choice: .allowOnce))
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
    }

    @Test func presentedApprovalsIsReadableWithoutMutation() {
        let (conversation, _, _) = live(prompts: "[\(approvalPrompt)]")
        let view = conversation
        #expect(view.presentedApprovals().map(\.offer.id) == ["p-1"])
    }

    // MARK: - Rule 6

    @Test func threeReadsWithoutLiveThenNeedsRetryAndRetryContinues() {
        var (conversation, socket, transport) = make()
        _ = transport.deliver(readyTrue, to: &conversation, on: socket)
        let bad1 = snapshotResult(#"{"session_id":"bad id","replay_epoch":"chat-a","last_sequence":0,"prompts":[]}"#, id: 1)
        #expect(transport.deliver(bad1, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        let bad2 = snapshotResult(#"{"session_id":"bad id","replay_epoch":"chat-a","last_sequence":0,"prompts":[]}"#, id: 2)
        #expect(transport.deliver(bad2, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        let bad3 = snapshotResult(#"{"session_id":"bad id","replay_epoch":"chat-a","last_sequence":0,"prompts":[]}"#, id: 3)
        #expect(transport.deliver(bad3, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.retry() == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)

        let good = snapshot(id: 4)
        #expect(transport.deliver(good, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.retry().isEmpty)
    }

    @Test func errorReplyToReadNeedsRetryAtOnceAndIgnoresEvents() {
        var (conversation, socket, transport) = make()
        _ = transport.deliver(readyTrue, to: &conversation, on: socket)
        let errorReply = #"{"jsonrpc":"2.0","id":1,"error":{"code":5001,"message":"synthetic"}}"#
        #expect(transport.deliver(errorReply, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.recorded.count == 1)
        #expect(transport.deliver(event("status.update", seq: 1, payload: "{}"), to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver("{broken", to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(transport.recorded.count == 1)
        let retryEffects = conversation.retry()
        transport.record(retryEffects)
        #expect(retryEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(transport.deliver(snapshot(id: 2), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
    }

    // MARK: - Rule 7

    @Test func promptClassificationSharedRulesAndDesktopOnlyUntilSettled() {
        let prompts = """
        [
          {"kind":"approval","prompt_id":"p-once","execution_generation":1,"choices":["once","session","always","deny"],"command":"echo hi","description":"desc"},
          {"kind":"approval","prompt_id":"p-desc","execution_generation":2,"choices":["deny"],"description":"Visible desc"},
          {"kind":"approval","prompt_id":"p-null","execution_generation":3,"choices":["once"],"command":null,"description":"Null command desc"},
          {"kind":"approval","prompt_id":"p-edit","execution_generation":4,"choices":["once","deny"],"command":"echo edit","edit":{"path":"synthetic"}},
          {"kind":"clarify","prompt_id":"p-clarify","execution_generation":5,"choices":["Yes","No"],"question":"Continue?"},
          {"kind":"other","prompt_id":"p-unknown","execution_generation":6,"choices":[],"question":"?"},
          {"kind":"approval","prompt_id":"p-blank","execution_generation":7,"choices":["once","deny"],"command":" \\n\\t","description":"\\u0007\\u202E\\u200B"},
          {"kind":"approval","prompt_id":"p-none","execution_generation":8,"choices":["session","always"],"command":"echo none"},
          {"kind":"approval","prompt_id":"p-empty-choices","execution_generation":9,"choices":[],"command":"echo empty"},
          {"kind":"approval","prompt_id":"p-hostile","execution_generation":10,"choices":["once","deny"],"command":"echo \\u0007\\u202Eabc\\u200B\\uDB40\\uDC41\\u3164\\uFE0F\\n\\tEND","description":"\\u202Ddesc\\u0000\\r"},
          {"kind":"approval","prompt_id":"p-badcmd","execution_generation":11,"choices":["once"],"command":7,"description":"visible"},
          {"kind":"approval","prompt_id":"p-editnull","execution_generation":12,"choices":["once"],"edit":null,"command":"echo ok"}
        ]
        """
        var (conversation, socket, transport) = live(prompts: prompts)
        #expect(conversation.status == .live)
        let offered = Dictionary(uniqueKeysWithValues: conversation.presentedApprovals().map { ($0.offer.id, $0.offer) })
        #expect(offered.keys.sorted() == ["p-desc", "p-editnull", "p-hostile", "p-null", "p-once"])
        #expect(offered["p-once"]?.choices == [.allowOnce, .deny])
        #expect(offered["p-once"]?.title == "echo hi")
        #expect(offered["p-once"]?.detail == "desc")
        #expect(offered["p-once"]?.hasCommand == true)
        #expect(offered["p-desc"]?.choices == [.deny])
        #expect(offered["p-desc"]?.hasCommand == false)
        #expect(offered["p-desc"]?.title == "Visible desc")
        #expect(offered["p-desc"]?.detail.isEmpty == true)
        #expect(offered["p-null"]?.hasCommand == false)
        #expect(offered["p-null"]?.title == "Null command desc")
        #expect(offered["p-editnull"]?.title == "echo ok")
        #expect(offered["p-hostile"]?.title == "echo \\u{0007}\\u{202E}abc\\u{200B}\\u{E0041}\\u{3164}\\u{FE0F}\n\tEND")
        #expect(offered["p-hostile"]?.detail == "\\u{202D}desc\\u{0000}\\u{000D}")

        let expectedDesktop = [
            DesktopOnlyRequest(id: "p-blank", method: "approval"),
            DesktopOnlyRequest(id: "p-badcmd", method: "approval"),
            DesktopOnlyRequest(id: "p-clarify", method: "clarify"),
            DesktopOnlyRequest(id: "p-edit", method: "approval"),
            DesktopOnlyRequest(id: "p-empty-choices", method: "approval"),
            DesktopOnlyRequest(id: "p-none", method: "approval"),
            DesktopOnlyRequest(id: "p-unknown", method: "other")
        ]
        #expect(conversation.desktopOnlyRequests.count == expectedDesktop.count)
        for request in expectedDesktop {
            #expect(conversation.desktopOnlyRequests.contains(request))
        }
        #expect(transport.recorded.allSatisfy { !$0.contains("session\"") && !$0.contains("always") })

        guard let onceToken = conversation.presentedApprovals().first(where: { $0.offer.id == "p-once" })?.token else {
            Issue.record("Expected once token")
            return
        }
        let (decision, effects) = conversation.decide(token: onceToken, choice: .allowOnce, now: 1)
        transport.record(effects)
        #expect(decision == .accepted(rpcRequestID: "p-once", choice: .allowOnce))
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"sess-live","execution_generation":1,"prompt_id":"p-once","choice":"once"}}"#, on: socket)])

        #expect(transport.deliver(event("approval.settled", seq: 1, payload: #"{"prompt_id":"p-edit","execution_generation":4}"#), to: &conversation, on: socket).isEmpty)
        #expect(!conversation.desktopOnlyRequests.contains(DesktopOnlyRequest(id: "p-edit", method: "approval")))
        #expect(transport.deliver(event("clarify.settled", seq: 2, payload: #"{"prompt_id":"p-clarify","execution_generation":5}"#), to: &conversation, on: socket).isEmpty)
        #expect(!conversation.desktopOnlyRequests.contains(DesktopOnlyRequest(id: "p-clarify", method: "clarify")))
        #expect(conversation.desktopOnlyRequests.count == expectedDesktop.count - 2)
    }

    @Test func latestPromptAllowlistRejectsUnknownApprovalKindsAndExcludedKeys() {
        let prompts = """
        [
          {"kind":"approval","prompt_id":"p-edit","execution_generation":1,"choices":["once","deny"],"command":"echo x","edit":{"path":"a"}},
          {"kind":"approval","prompt_id":"p-jobs","execution_generation":1,"choices":["once","deny"],"command":"echo x","jobs":[{"index":1,"name":"j","summary":"s"}]},
          {"kind":"approval","prompt_id":"p-filediff","execution_generation":1,"choices":["once","deny"],"command":"echo x","file_diff":{"path":"a"}},
          {"kind":"approval","prompt_id":"p-effect","execution_generation":1,"choices":["once","deny"],"command":"echo x","effect":{"summary":"e"}},
          {"kind":"approval","prompt_id":"p-access","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":"access"},
          {"kind":"approval","prompt_id":"p-network","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":"network"},
          {"kind":"approval","prompt_id":"p-schedule","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":"schedule"},
          {"kind":"approval","prompt_id":"p-scheduleedit","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":"schedule_edit"},
          {"kind":"approval","prompt_id":"p-kind-unknown","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":"weird"},
          {"kind":"approval","prompt_id":"p-kind-number","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":7},
          {"kind":"approval","prompt_id":"p-edit-null","execution_generation":1,"choices":["once","deny"],"command":"echo x","edit":null},
          {"kind":"approval","prompt_id":"p-jobs-null","execution_generation":1,"choices":["once","deny"],"command":"echo x","jobs":null},
          {"kind":"approval","prompt_id":"p-filediff-null","execution_generation":1,"choices":["once","deny"],"command":"echo x","file_diff":null},
          {"kind":"approval","prompt_id":"p-effect-null","execution_generation":1,"choices":["once","deny"],"command":"echo x","effect":null},
          {"kind":"approval","prompt_id":"p-kind-command","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":"command"},
          {"kind":"approval","prompt_id":"p-kind-null","execution_generation":1,"choices":["once","deny"],"command":"echo x","approval_kind":null}
        ]
        """
        let (conversation, _, _) = live(prompts: prompts)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.id).sorted() == ["p-edit-null", "p-effect-null", "p-filediff-null", "p-jobs-null", "p-kind-command", "p-kind-null"])
        let excluded = [
            "p-access", "p-effect", "p-edit", "p-filediff", "p-jobs",
            "p-kind-number", "p-kind-unknown", "p-network", "p-schedule", "p-scheduleedit"
        ]
        #expect(conversation.desktopOnlyRequests.count == excluded.count)
        for id in excluded {
            #expect(conversation.desktopOnlyRequests.contains(DesktopOnlyRequest(id: id, method: "approval")))
        }
    }

    @Test func runsOnIsEscapedAndVolatileSnapshotFieldsAreIgnored() {
        let prompts = """
        [
          {"kind":"approval","prompt_id":"p-runs","execution_generation":1,"choices":["once","deny"],"command":"echo hi","runs_on":"host\\u0007\\u202E\\n\\t"},
          {"kind":"approval","prompt_id":"p-runs-null","execution_generation":1,"choices":["once","deny"],"command":"echo hi","runs_on":null},
          {"kind":"approval","prompt_id":"p-runs-num","execution_generation":1,"choices":["once","deny"],"command":"echo hi","runs_on":7},
          {"kind":"approval","prompt_id":"p-runs-invisible","execution_generation":1,"choices":["once","deny"],"command":"echo hi","runs_on":"\\u200B"},
          {"kind":"approval","prompt_id":"p-runs-visible","execution_generation":1,"choices":["once","deny"],"command":"echo hi","runs_on":"build-box"}
        ]
        """
        let (conversation, _, _) = live(prompts: prompts)
        let offers = Dictionary(uniqueKeysWithValues: conversation.presentedApprovals().map { ($0.offer.id, $0.offer) })
        #expect(offers["p-runs"]?.runsOn == "host\\u{0007}\\u{202E}\n\t")
        #expect(offers["p-runs-null"]?.runsOn == nil)
        #expect(offers["p-runs-num"]?.runsOn == nil)
        #expect(offers["p-runs-invisible"]?.runsOn == nil)
        #expect(offers["p-runs-visible"]?.runsOn == "build-box")

        let firstPrompt = #"{"kind":"approval","prompt_id":"p-1","execution_generation":7,"choices":["once","deny"],"command":"echo hi","remaining_s":10.0,"created_at":1,"deadline_at":11}"#
        let secondPrompt = #"{"kind":"approval","prompt_id":"p-1","execution_generation":7,"choices":["once","deny"],"command":"echo hi","remaining_s":9.25,"created_at":1,"deadline_at":11}"#
        var (liveConversation, socket, transport) = live(prompts: "[\(firstPrompt)]")
        guard let token = liveConversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        // A live duplicate differing only in volatile fields is unchanged.
        #expect(transport.deliver(event("approval.request", seq: 1, payload: secondPrompt), to: &liveConversation, on: socket).isEmpty)
        #expect(liveConversation.status == .live)
        #expect(liveConversation.presentedApprovals().first?.token == token)

        // A snapshot differing only in remaining_s does not start another read.
        #expect(transport.deliver("{broken", to: &liveConversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        let before = transport.recorded.count
        #expect(transport.deliver(snapshot(id: 2, lastSequence: 1, prompts: "[\(secondPrompt)]"), to: &liveConversation, on: socket).isEmpty)
        #expect(liveConversation.status == .live)
        #expect(liveConversation.presentedApprovals().map(\.offer.id) == ["p-1"])
        #expect(transport.recorded.count == before)

        // Changing runs_on changes the offer content and forces a new read.
        let runsPrompt = #"{"kind":"approval","prompt_id":"p-runs","execution_generation":1,"choices":["once","deny"],"command":"echo hi","runs_on":"box-a"}"#
        var (runsConversation, runsSocket, runsTransport) = live(prompts: "[\(runsPrompt)]")
        guard let runsToken = runsConversation.presentedApprovals().first?.token else {
            Issue.record("Expected runs token")
            return
        }
        let changedRuns = #"{"kind":"approval","prompt_id":"p-runs","execution_generation":1,"choices":["once","deny"],"command":"echo hi","runs_on":"box-b"}"#
        #expect(runsTransport.deliver(event("approval.request", seq: 1, payload: changedRuns), to: &runsConversation, on: runsSocket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: runsSocket)])
        #expect(runsConversation.presentedApprovals().isEmpty)
        #expect(runsConversation.decide(token: runsToken, choice: .allowOnce, now: 1).1.isEmpty)
    }

    // MARK: - Rule 8

    @Test func settledClosesImmediatelyAndClosedSetIsPrunedBySnapshots() {
        let prompts = "[\(approvalPrompt),\(clarifyPrompt)]"
        var (conversation, socket, transport) = live(prompts: prompts)
        #expect(conversation.presentedApprovals().count == 1)
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "p-q", method: "clarify")])
        #expect(transport.deliver(event("approval.settled", seq: 1, payload: #"{"prompt_id":"p-1","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.answers.isEmpty)
        #expect(transport.deliver(event("clarify.settled", seq: 2, payload: #"{"prompt_id":"p-q","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.desktopOnlyRequests.isEmpty)

        // New socket same epoch: snapshot still lists both closed ids, so neither is presented.
        conversation.socketClosed(socket)
        let socket2 = conversation.openSocket()
        _ = transport.deliver(readyTrue, to: &conversation, on: socket2)
        #expect(transport.deliver(snapshot(id: 2, lastSequence: 0, prompts: prompts), to: &conversation, on: socket2).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.desktopOnlyRequests.isEmpty)

        // A snapshot without them prunes the closed set.
        conversation.socketClosed(socket2)
        let socket3 = conversation.openSocket()
        _ = transport.deliver(readyTrue, to: &conversation, on: socket3)
        #expect(transport.deliver(snapshot(id: 3, lastSequence: 0, prompts: "[]"), to: &conversation, on: socket3).isEmpty)

        // Same epoch prompt id can appear again only after it was dropped from the closed set.
        conversation.socketClosed(socket3)
        let socket4 = conversation.openSocket()
        _ = transport.deliver(readyTrue, to: &conversation, on: socket4)
        #expect(transport.deliver(snapshot(id: 4, lastSequence: 0, prompts: prompts), to: &conversation, on: socket4).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.id) == ["p-1"])
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "p-q", method: "clarify")])
    }

    // MARK: - Rule 9

    @Test func duplicateLiveApprovalRequestIdenticalNoChangeChangedNeedsRead() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let identical = event("approval.request", seq: 1, payload: approvalPrompt)
        #expect(transport.deliver(identical, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().first?.token == token)

        let changedPayload = #"{"kind":"approval","prompt_id":"p-1","execution_generation":7,"choices":["once","deny"],"command":"echo changed","description":"Run echo"}"#
        let changed = event("approval.request", seq: 2, payload: changedPayload)
        #expect(transport.deliver(changed, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.decide(token: token, choice: .allowOnce, now: 1).1.isEmpty)

        let authoritative = "[\(changedPayload)]"
        #expect(transport.deliver(snapshot(id: 2, lastSequence: 0, prompts: authoritative), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        guard let fresh = conversation.presentedApprovals().first else {
            Issue.record("Expected changed token")
            return
        }
        #expect(fresh.offer.title == "echo changed")
        #expect(fresh.token.presentationGeneration > token.presentationGeneration)
    }

    // MARK: - Rule 10

    @Test func decideStaleTokenLeavesPromptActionable() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let stale = ApprovalDecisionToken(
            session: token.session,
            epoch: token.epoch,
            rpcRequestID: token.rpcRequestID,
            presentationGeneration: token.presentationGeneration - 1,
            offer: token.offer
        )
        let (staleDecision, staleEffects) = conversation.decide(token: stale, choice: .deny, now: 1)
        #expect(staleDecision == .rejected(.staleDecisionToken))
        #expect(staleEffects.isEmpty)
        #expect(conversation.presentedApprovals().first?.token == token)
        #expect(conversation.answers.isEmpty)

        let (decision, effects) = conversation.decide(token: token, choice: .allowOnce, now: 2)
        transport.record(effects)
        #expect(decision == .accepted(rpcRequestID: "p-1", choice: .allowOnce))
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"sess-live","execution_generation":7,"prompt_id":"p-1","choice":"once"}}"#, on: socket)])
        #expect(conversation.presentedApprovals().isEmpty)
    }

    @Test func decideSendsExactApprovalRespondDoubleTapSendsOnceAndIDsNeverRepeat() {
        let denyPrompt = #"{"kind":"approval","prompt_id":"p-2","execution_generation":11,"choices":["deny"],"command":"echo deny"}"#
        var (conversation, socket, transport) = live(
            requestedID: "sess-req",
            liveID: "sess-returned",
            prompts: "[\(approvalPrompt),\(denyPrompt)]"
        )
        guard let onceToken = conversation.presentedApprovals().first(where: { $0.offer.id == "p-1" })?.token else {
            Issue.record("Expected once token")
            return
        }
        let (onceDecision, onceEffects) = conversation.decide(token: onceToken, choice: .allowOnce, now: 1)
        transport.record(onceEffects)
        #expect(onceDecision == .accepted(rpcRequestID: "p-1", choice: .allowOnce))
        #expect(onceEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"sess-returned","execution_generation":7,"prompt_id":"p-1","choice":"once"}}"#, on: socket)])
        #expect(conversation.answers.count == 1)
        #expect(conversation.answers[0].promptID == "p-1")
        #expect(conversation.answers[0].choice == .allowOnce)
        #expect(conversation.answers[0].outcome == .sending)
        #expect(conversation.answers[0].offer.title == "echo hi")
        #expect(conversation.presentedApprovals().map(\.offer.id) == ["p-2"])

        let (doubleDecision, doubleEffects) = conversation.decide(token: onceToken, choice: .deny, now: 2)
        #expect(doubleDecision == .rejected(.alreadyResolved))
        #expect(doubleEffects.isEmpty)
        #expect(transport.recorded.filter { $0.contains("approval.respond") }.count == 1)

        guard let denyToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected deny token")
            return
        }
        let (denyDecision, denyEffects) = conversation.decide(token: denyToken, choice: .deny, now: 3)
        transport.record(denyEffects)
        #expect(denyDecision == .accepted(rpcRequestID: "p-2", choice: .deny))
        #expect(denyEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"approval.respond","params":{"profile":"profile-a","session_id":"sess-returned","execution_generation":11,"prompt_id":"p-2","choice":"deny"}}"#, on: socket)])

        // Next read and next socket use fresh ids after the answers.
        let gap = event("status.update", sessionID: "sess-returned", seq: 5, payload: "{}")
        #expect(transport.deliver(gap, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        conversation.socketClosed(socket)
        let nextSocket = conversation.openSocket()
        #expect(transport.deliver(readyTrue, to: &conversation, on: nextSocket) == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: nextSocket)])
    }

    // MARK: - Rule 11

    @Test func answerRepliesConfirmNotAppliedErrorAndUnknown() {
        // Settled alone never confirms; resolved same prompt confirms.
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        transport.record(effects)
        #expect(transport.deliver(event("approval.settled", seq: 1, payload: #"{"prompt_id":"p-1","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.answers.first?.outcome == .sending)
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"status":"resolved","prompt_id":"p-1"}}"#, to: &conversation, on: socket).isEmpty)
        #expect(conversation.answers.first?.outcome == .confirmed)
        #expect(conversation.presentedApprovals().isEmpty)

        // Mismatched prompt_id in resolved reply is unreadable -> unknown and a new read.
        var (mismatch, mismatchSocket, mismatchTransport) = live(prompts: "[\(approvalPrompt)]")
        guard let mismatchToken = mismatch.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, mismatchEffects) = mismatch.decide(token: mismatchToken, choice: .allowOnce, now: 1)
        mismatchTransport.record(mismatchEffects)
        #expect(mismatchTransport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"status":"resolved","prompt_id":"p-other"}}"#, to: &mismatch, on: mismatchSocket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: mismatchSocket)])
        #expect(mismatch.answers.first?.outcome == .unknown)
        #expect(mismatch.status == .recovering)
        #expect(mismatchTransport.deliver(snapshot(id: 3, prompts: "[\(approvalPrompt)]"), to: &mismatch, on: mismatchSocket).isEmpty)
        #expect(mismatch.status == .live)
        #expect(mismatch.presentedApprovals().count == 1)
        #expect(mismatch.presentedApprovals().first?.token.presentationGeneration ?? 0 > mismatchToken.presentationGeneration)

        // already_resolved -> notApplied and closed.
        var (already, alreadySocket, alreadyTransport) = live(prompts: "[\(approvalPrompt)]")
        guard let alreadyToken = already.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, alreadyEffects) = already.decide(token: alreadyToken, choice: .deny, now: 1)
        alreadyTransport.record(alreadyEffects)
        #expect(alreadyTransport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"status":"already_resolved","prompt_id":"p-1"}}"#, to: &already, on: alreadySocket).isEmpty)
        #expect(already.answers.first?.outcome == .notApplied)
        let afterAlready = alreadyTransport.recorded.count
        #expect(alreadyTransport.deliver("{broken", to: &already, on: alreadySocket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: alreadySocket)])
        #expect(alreadyTransport.deliver(snapshot(id: 3, lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &already, on: alreadySocket).isEmpty)
        #expect(already.status == .live)
        #expect(already.presentedApprovals().isEmpty)
        #expect(alreadyTransport.recorded.count == afterAlready + 1)
    }

    @Test func answerErrorReopensPromptWithNewTokenAndLatestTapReplacesEntry() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let firstToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, firstEffects) = conversation.decide(token: firstToken, choice: .allowOnce, now: 1)
        transport.record(firstEffects)
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":2,"error":{"code":4001,"message":"synthetic"}}"#, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.answers.count == 1)
        #expect(conversation.answers[0].outcome == .notApplied)
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)

        #expect(transport.deliver(snapshot(id: 3, lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        guard let secondToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected reopened token")
            return
        }
        #expect(secondToken.presentationGeneration > firstToken.presentationGeneration)
        #expect(conversation.decide(token: firstToken, choice: .deny, now: 2).1.isEmpty)

        let (_, secondEffects) = conversation.decide(token: secondToken, choice: .deny, now: 3)
        transport.record(secondEffects)
        #expect(secondEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"approval.respond","params":{"profile":"profile-a","session_id":"sess-live","execution_generation":7,"prompt_id":"p-1","choice":"deny"}}"#, on: socket)])
        #expect(conversation.answers.count == 1)
        #expect(conversation.answers[0].choice == .deny)
        #expect(conversation.answers[0].outcome == .sending)

        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":4,"result":{"status":"weird","prompt_id":"p-1"}}"#, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.answers[0].outcome == .unknown)
        #expect(conversation.status == .recovering)
        #expect(transport.recorded.filter { $0.contains("approval.respond") }.count == 2)
        #expect(transport.deliver(snapshot(id: 5, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().count == 1)
        #expect(transport.recorded.filter { $0.contains("approval.respond") }.count == 2)
    }

    @Test func unreadableAnswerRepliesAreUnknownAndStartNewRead() {
        let replies = ["7", #"{"status":"resolved"}"#, #"{"status":"weird","prompt_id":"p-1"}"#]
        for reply in replies {
            var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
            guard let token = conversation.presentedApprovals().first?.token else {
                Issue.record("Expected token")
                return
            }
            let (_, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
            transport.record(effects)
            let unreadable = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\(reply)}"
            #expect(transport.deliver(unreadable, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
            #expect(conversation.answers.first?.outcome == .unknown)
            #expect(conversation.status == .recovering)
            #expect(transport.deliver(snapshot(id: 3, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
            #expect(conversation.presentedApprovals().count == 1)
            #expect(conversation.presentedApprovals().first?.token.presentationGeneration ?? 0 > token.presentationGeneration)
            #expect(transport.recorded.filter { $0.contains("approval.respond") }.count == 1)
        }
    }

    @Test func nonRefusalAnswerErrorCodesAreUnknownAndStartNewRead() {
        for code in [5001, -32603] {
            var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
            guard let token = conversation.presentedApprovals().first?.token else {
                Issue.record("Expected token")
                return
            }
            let (_, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
            transport.record(effects)
            let error = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":\(code),\"message\":\"synthetic\"}}"
            #expect(transport.deliver(error, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
            #expect(conversation.answers.first?.outcome == .unknown)
            #expect(conversation.status == .recovering)
            #expect(transport.deliver(snapshot(id: 3, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
            #expect(conversation.presentedApprovals().count == 1)
            #expect(transport.recorded.filter { $0.contains("approval.respond") }.count == 1)
        }
    }

    // MARK: - Rule 12

    @Test func snapshotListingOutstandingAnswerDoesNotPresentPromptAgain() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        transport.record(effects)

        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(snapshot(id: 3, lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.answers.first?.outcome == .sending)

        // Another read still does not present it while the answer is outstanding.
        #expect(transport.deliver("{broken", to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(snapshot(id: 4, lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)

        // Error reply clears pending and a fresh read re-presents it.
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":2,"error":{"code":4001,"message":"synthetic"}}"#, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(conversation.answers.first?.outcome == .notApplied)
        #expect(transport.deliver(snapshot(id: 5, lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().count == 1)
        #expect(conversation.presentedApprovals().first?.token.presentationGeneration ?? 0 > token.presentationGeneration)
    }

    // MARK: - Rule 13

    @Test func socketCloseDropsTokensAndNewSocketPresentsOpenPromptWithNewToken() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let firstToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let lateRead = snapshot(id: 1)
        conversation.socketClosed(socket)
        #expect(conversation.status == .closed)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.desktopOnlyRequests.isEmpty)
        #expect(conversation.receive(lateRead, on: socket).isEmpty)
        #expect(conversation.decide(token: firstToken, choice: .allowOnce, now: 1).1.isEmpty)
        let before = transport.recorded.count
        #expect(conversation.retry().isEmpty)
        #expect(transport.recorded.count == before)

        let secondSocket = conversation.openSocket()
        #expect(secondSocket != socket)
        #expect(conversation.status == .awaitingReady)
        let readyEffects = transport.deliver(readyTrue, to: &conversation, on: secondSocket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: secondSocket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.deliver(snapshot(id: 2, lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &conversation, on: secondSocket).isEmpty)
        #expect(conversation.status == .live)
        guard let secondToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected fresh token")
            return
        }
        #expect(secondToken.presentationGeneration > firstToken.presentationGeneration)
        #expect(conversation.decide(token: firstToken, choice: .allowOnce, now: 2).1.isEmpty)
    }

    @Test func changedEpochClearsOpenPromptsClosedIDsAndAnswers() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        transport.record(effects)
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"status":"resolved","prompt_id":"p-1"}}"#, to: &conversation, on: socket).isEmpty)
        #expect(conversation.answers.first?.outcome == .confirmed)
        #expect(conversation.presentedApprovals().isEmpty)

        conversation.socketClosed(socket)
        let secondSocket = conversation.openSocket()
        _ = transport.deliver(readyTrue, to: &conversation, on: secondSocket)
        #expect(transport.deliver(snapshot(id: 3, epoch: "chat-b", lastSequence: 0, prompts: "[\(approvalPrompt),\(clarifyPrompt)]"), to: &conversation, on: secondSocket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.answers.isEmpty)
        #expect(conversation.presentedApprovals().map(\.offer.id) == ["p-1"])
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "p-q", method: "clarify")])
    }

    @Test func logOutIsTerminalAndClearsEverything() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt),\(clarifyPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, effects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        transport.record(effects)
        let before = transport.recorded.count
        conversation.logOut()
        #expect(conversation.status == .closed)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.desktopOnlyRequests.isEmpty)
        #expect(conversation.answers.isEmpty)
        #expect(conversation.receive(snapshot(id: 1), on: socket).isEmpty)
        #expect(conversation.receive(#"{"jsonrpc":"2.0","id":2,"result":{"status":"resolved","prompt_id":"p-1"}}"#, on: socket).isEmpty)
        #expect(conversation.decide(token: token, choice: .deny, now: 2).1.isEmpty)
        #expect(conversation.retry().isEmpty)
        let nextSocket = conversation.openSocket()
        #expect(conversation.status == .closed)
        #expect(conversation.receive(readyTrue, on: nextSocket).isEmpty)
        #expect(conversation.receive(snapshot(id: 1), on: nextSocket).isEmpty)
        #expect(transport.recorded.count == before)
    }

    // MARK: - Rule 14

    @Test func serverRequestsAndUnknownReplyIDsAreIgnoredAndNeverAnswered() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        let before = transport.recorded.count
        let requests = [
            #"{"jsonrpc":"2.0","id":"srv-sudo","method":"sudo","params":{"session_id":"sess-live","command":"echo secret"}}"#,
            #"{"jsonrpc":"2.0","id":"srv-secret","method":"secret","params":{"session_id":"sess-live","env_var":"TOKEN","prompt":"Value"}}"#,
            #"{"jsonrpc":"2.0","id":"srv-clarify","method":"clarify","params":{"session_id":"sess-live","questions":[]}}"#
        ]
        for request in requests {
            #expect(transport.deliver(request, to: &conversation, on: socket).isEmpty)
        }
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":99,"result":{"ok":true}}"#, to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":88,"error":{"code":4001,"message":"synthetic"}}"#, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().count == 1)
        #expect(conversation.answers.isEmpty)
        #expect(transport.recorded.count == before)
    }

    // MARK: - End-to-end traces

    @Test func traceBotChatLookupThenAuthorityApprovalAllowOnceSettledResolved() {
        let bot = BotScope(origin: "Origin-A", profileID: "profile-a")
        var lookup = BotChatLookup(bot: bot)
        let lookupTransport = RecordingGatewayTransport()
        let lookupSocket = lookup.openSocket()
        _ = lookupTransport.deliver(readyTrue, to: &lookup, on: lookupSocket)
        let lookupEffects = lookup.open()
        lookupTransport.record(lookupEffects)
        #expect(lookupEffects == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#, on: lookupSocket)])
        let foundReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","resolved_id":"open-2","title":"Bot Chat #2","root_title":"Bot Chat"}]}}"#
        #expect(lookupTransport.deliver(foundReply, to: &lookup, on: lookupSocket).isEmpty)
        guard case .found(let chat) = lookup.status else {
            Issue.record("Expected BotChatLookup to find the chat")
            return
        }
        #expect(chat == BotChat(bot: bot, registryID: "registry-1", openID: "open-2"))

        let session = SessionKey(
            scope: bot.accountScope(storedSessionID: chat.registryID),
            conversationID: chat.openID
        )
        var conversation = AuthorityConversation(session: session, sessionID: chat.openID)
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"open-2","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(snapshot(id: 1, sessionID: "open-2", epoch: "chat-1", lastSequence: 0, prompts: "[]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)

        #expect(transport.deliver(event("approval.request", sessionID: "open-2", epoch: "chat-1", seq: 1, payload: approvalPrompt), to: &conversation, on: socket).isEmpty)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected live approval")
            return
        }
        #expect(token.offer.title == "echo hi")
        let (decision, answerEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        transport.record(answerEffects)
        #expect(decision == .accepted(rpcRequestID: "p-1", choice: .allowOnce))
        #expect(answerEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"open-2","execution_generation":7,"prompt_id":"p-1","choice":"once"}}"#, on: socket)])

        #expect(transport.deliver(event("approval.settled", sessionID: "open-2", epoch: "chat-1", seq: 2, payload: #"{"prompt_id":"p-1","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.answers.first?.outcome == .sending)
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"status":"resolved","prompt_id":"p-1"}}"#, to: &conversation, on: socket).isEmpty)
        #expect(conversation.answers.first?.outcome == .confirmed)
        #expect(transport.recorded == [
            #"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"open-2","omit_messages":true}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"open-2","execution_generation":7,"prompt_id":"p-1","choice":"once"}}"#
        ])
    }

    @Test func traceAnswerLostInDisconnectStillOpenAfterReconnectAnsweredAgain() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let firstToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let (_, firstEffects) = conversation.decide(token: firstToken, choice: .allowOnce, now: 1)
        transport.record(firstEffects)
        #expect(conversation.answers.first?.outcome == .sending)
        conversation.socketClosed(socket)
        #expect(conversation.status == .closed)
        #expect(conversation.answers.first?.outcome == .unknown)
        #expect(conversation.presentedApprovals().isEmpty)

        let secondSocket = conversation.openSocket()
        #expect(transport.deliver(readyTrue, to: &conversation, on: secondSocket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: secondSocket)])
        #expect(transport.deliver(snapshot(id: 3, lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &conversation, on: secondSocket).isEmpty)
        #expect(conversation.status == .live)
        guard let secondToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected presented after reconnect")
            return
        }
        #expect(secondToken.presentationGeneration > firstToken.presentationGeneration)
        let (_, secondEffects) = conversation.decide(token: secondToken, choice: .deny, now: 2)
        transport.record(secondEffects)
        #expect(secondEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"approval.respond","params":{"profile":"profile-a","session_id":"sess-live","execution_generation":7,"prompt_id":"p-1","choice":"deny"}}"#, on: secondSocket)])
        #expect(conversation.answers.count == 1)
        #expect(conversation.answers.first?.choice == .deny)
        #expect(conversation.answers.first?.outcome == .sending)
        #expect(transport.deliver(#"{"jsonrpc":"2.0","id":4,"result":{"status":"resolved","prompt_id":"p-1"}}"#, to: &conversation, on: secondSocket).isEmpty)
        #expect(conversation.answers.first?.outcome == .confirmed)
    }

    @Test func traceAnsweredOnAnotherDeviceWhileShownHere() {
        var (conversation, socket, transport) = live(prompts: "[\(approvalPrompt)]")
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let before = transport.recorded.count
        #expect(transport.deliver(event("approval.settled", seq: 1, payload: #"{"prompt_id":"p-1","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.answers.isEmpty)
        #expect(transport.recorded.count == before)
        #expect(conversation.decide(token: token, choice: .allowOnce, now: 1).1.isEmpty)
        #expect(conversation.answers.isEmpty)
    }

    @Test func traceApprovalRequestHeldDuringReadAndSettledBeforeReply() {
        var (conversation, socket, transport) = make()
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(event("approval.request", seq: 1, payload: approvalPrompt), to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver(event("approval.settled", seq: 2, payload: #"{"prompt_id":"p-1","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.deliver(snapshot(id: 1, lastSequence: 0, prompts: "[]"), to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.desktopOnlyRequests.isEmpty)
        #expect(conversation.answers.isEmpty)
        #expect(transport.recorded.count == 1)
    }

    @Test func traceResumeReturnsDifferentSessionID() {
        var (conversation, socket, transport) = make()
        #expect(transport.deliver(readyTrue, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
        #expect(transport.deliver(snapshot(id: 1, sessionID: "sess-returned", epoch: "chat-a", lastSequence: 0, prompts: "[\(approvalPrompt)]"), to: &conversation, on: socket).isEmpty)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        // Original id is not live any more.
        #expect(transport.deliver(event("approval.settled", sessionID: "sess-req", seq: 1, payload: #"{"prompt_id":"p-1","execution_generation":7}"#), to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().count == 1)
        let (_, answerEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        transport.record(answerEffects)
        #expect(answerEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"sess-returned","execution_generation":7,"prompt_id":"p-1","choice":"once"}}"#, on: socket)])
        // A follow-up read still sends the original requested session id.
        let gap = event("status.update", sessionID: "sess-returned", seq: 5, payload: "{}")
        #expect(transport.deliver(gap, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.resume","params":{"profile":"profile-a","session_id":"sess-req","omit_messages":true}}"#, on: socket)])
    }

    @Test func traceTwoProfilesWithIdenticalSessionAndPromptIDsSendDifferentProfiles() {
        let promptsA = "[\(approvalPrompt)]"
        var (conversationA, socketA, transportA) = live(profile: "profile-a", requestedID: "shared-id", liveID: "shared-live", prompts: promptsA)
        var (conversationB, socketB, transportB) = live(profile: "profile-b", requestedID: "shared-id", liveID: "shared-live", prompts: promptsA)
        guard let tokenA = conversationA.presentedApprovals().first?.token,
              let tokenB = conversationB.presentedApprovals().first?.token
        else {
            Issue.record("Expected tokens")
            return
        }
        let (_, effectsA) = conversationA.decide(token: tokenA, choice: .allowOnce, now: 1)
        let (_, effectsB) = conversationB.decide(token: tokenB, choice: .deny, now: 1)
        transportA.record(effectsA)
        transportB.record(effectsB)
        #expect(effectsA == [.send(#"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-a","session_id":"shared-live","execution_generation":7,"prompt_id":"p-1","choice":"once"}}"#, on: socketA)])
        #expect(effectsB == [.send(#"{"jsonrpc":"2.0","id":2,"method":"approval.respond","params":{"profile":"profile-b","session_id":"shared-live","execution_generation":7,"prompt_id":"p-1","choice":"deny"}}"#, on: socketB)])
    }
}
