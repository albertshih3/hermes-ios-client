import Foundation
import Testing
@testable import Hermes

struct GatewayConversationTests {
    private let scope = AccountScope(
        accountID: "account-a",
        origin: "origin-a",
        profileID: "profile-a",
        storedSessionID: "stored-a"
    )
    private var session: SessionKey {
        SessionKey(scope: scope, conversationID: "conv-1")
    }

    private func liveConversation(
        openRequests: String,
        latestSeq: Int = 1,
        epoch: String = "epoch-a",
        maximumOpenRequests: Int = 1024,
        maximumResolvedRequests: Int = 65_536,
        sessionAuthority: String? = nil
    ) -> (GatewayConversation, SocketID, RecordingGatewayTransport) {
        var conversation = GatewayConversation(
            session: session,
            sessionID: "live-1",
            maximumOpenRequests: maximumOpenRequests,
            maximumResolvedRequests: maximumResolvedRequests
        )
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let authority = sessionAuthority.map { ",\"session_authority\":\($0)" } ?? ""
        let ready = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"gateway.ready\",\"payload\":{\"replay_epoch\":\"\(epoch)\"\(authority)}}}"
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let baseline = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"events\":[],\"latest_seq\":\(latestSeq),\"truncated\":false,\"count\":0,\"epoch\":\"\(epoch)\",\"open_requests\":[]}}"
        let baselineEffects = transport.deliver(baseline, to: &conversation, on: socket)
        guard case .fetchTranscript(let transcriptRequest) = baselineEffects.first else {
            Issue.record("Expected transcript request")
            return (conversation, socket, transport)
        }
        let readEffects = conversation.receiveTranscript([], for: transcriptRequest)
        transport.record(readEffects)
        let covering = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"events\":[],\"latest_seq\":\(latestSeq),\"truncated\":false,\"count\":0,\"epoch\":\"\(epoch)\",\"open_requests\":\(openRequests)}}"
        _ = transport.deliver(covering, to: &conversation, on: socket)
        return (conversation, socket, transport)
    }

    @Test func readyLegacySessionAuthorityDoesNotChangeConversationFlow() {
        let expected = [
            #"{"jsonrpc":"2.0","id":1,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#
        ]
        for authority in [nil, "null", "false"] {
            let (conversation, _, transport) = liveConversation(openRequests: "[]", sessionAuthority: authority)
            #expect(conversation.status == .live)
            #expect(transport.recorded == expected)
        }
    }

    @Test func readyWithSessionAuthorityTrueIsWrongFormatAndOpenSocketWorksAgain() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let authoritative = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a","session_authority":true}}}"#
        #expect(transport.deliver(authoritative, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .wrongFormat)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.recorded.isEmpty)
        #expect(conversation.retry().isEmpty)
        #expect(conversation.decide(
            token: ApprovalDecisionToken(
                session: session,
                epoch: "epoch-a",
                rpcRequestID: "srq-1",
                presentationGeneration: 0,
                offer: ApprovalOffer(
                    id: "r1",
                    rpcRequestID: "srq-1",
                    scope: scope,
                    conversationID: "conv-1",
                    title: "echo",
                    detail: "",
                    choices: [.allowOnce]
                )
            ),
            choice: .allowOnce,
            now: 1
        ).1.isEmpty)
        #expect(conversation.receive(#"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1}}"#, on: socket).isEmpty)
        #expect(conversation.status == .wrongFormat)

        let nextSocket = conversation.openSocket()
        #expect(nextSocket != socket)
        #expect(conversation.status == .awaitingReady)
        let legacy = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let effects = transport.deliver(legacy, to: &conversation, on: nextSocket)
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: nextSocket)])
        #expect(conversation.status == .recovering)
    }

    @Test func approvalChoicesAreExactIntersectionWithOnceAndDenyOnly() {
        let requests = #"""
        [
          {"id":"srq-once","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo once","choices":["once","session","always"]}},
          {"id":"srq-deny","method":"approval","params":{"session_id":"live-1","request_id":"r2","description":"Deny only","choices":["deny","session"],"kind":"command"}},
          {"id":"srq-both","method":"approval","params":{"session_id":"live-1","request_id":"r3","command":"echo both","choices":["once","session","always","deny","all"]}},
          {"id":"srq-unsupported","method":"approval","params":{"session_id":"live-1","request_id":"r4","command":"echo none","choices":["session","always"]}}
        ]
        """#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        #expect(conversation.status == .live)
        let presented = conversation.presentedApprovals()
        #expect(presented.map(\.offer.rpcRequestID) == ["srq-both", "srq-deny", "srq-once"])
        let choicesByID = Dictionary(uniqueKeysWithValues: presented.map { ($0.offer.rpcRequestID, $0.offer.choices) })
        #expect(choicesByID["srq-once"] == [.allowOnce])
        #expect(choicesByID["srq-deny"] == [.deny])
        #expect(choicesByID["srq-both"] == [.allowOnce, .deny])
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-unsupported", method: "approval")])
        #expect(transport.recorded.count == 2)

        guard let onceToken = presented.first(where: { $0.offer.rpcRequestID == "srq-once" })?.token else {
            Issue.record("Expected once token")
            return
        }
        let (onceDecision, onceEffects) = conversation.decide(token: onceToken, choice: .allowOnce, now: 1)
        transport.record(onceEffects)
        #expect(onceDecision == .accepted(rpcRequestID: "srq-once", choice: .allowOnce))
        #expect(onceEffects == [.send(#"{"jsonrpc":"2.0","id":"srq-once","result":{"choice":"once"}}"#, on: socket)])

        guard let denyToken = presented.first(where: { $0.offer.rpcRequestID == "srq-deny" })?.token else {
            Issue.record("Expected deny token")
            return
        }
        let (denyDecision, denyEffects) = conversation.decide(token: denyToken, choice: .deny, now: 2)
        transport.record(denyEffects)
        #expect(denyDecision == .accepted(rpcRequestID: "srq-deny", choice: .deny))
        #expect(denyEffects == [.send(#"{"jsonrpc":"2.0","id":"srq-deny","result":{"choice":"deny"}}"#, on: socket)])
        for frame in transport.recorded where !frame.contains("session.events.since") {
            #expect(!frame.contains("session"))
            #expect(!frame.contains("always"))
            #expect(!frame.contains("\"all\""))
            #expect(!frame.contains("error"))
        }
        #expect(conversation.desktopOnlyRequests.count == 1)
    }

    @Test func desktopOnlyRequestsDropPayloadAndNeverAnswer() {
        let secret = "SYNTHETIC-DESKTOP-PAYLOAD-7c91"
        let requests = #"""
        [
          {"id":"srq-access","method":"approval","params":{"session_id":"live-1","request_id":"r-access","kind":"access","path":"/synthetic","choices":["once","deny"]}},
          {"id":"srq-network","method":"approval","params":{"session_id":"live-1","request_id":"r-network","kind":"network","host":"example.invalid","choices":["once","deny"]}},
          {"id":"srq-unknown-kind","method":"approval","params":{"session_id":"live-1","request_id":"r-unknown","kind":"other","command":"echo","choices":["once","deny"]}},
          {"id":"srq-clarify","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"Continue? SYNTHETIC-DESKTOP-PAYLOAD-7c91"}]}},
          {"id":"srq-sudo","method":"sudo","params":{"session_id":"live-1","command":"echo secret"}},
          {"id":"srq-secret","method":"secret","params":{"session_id":"live-1","env_var":"TOKEN","prompt":"Value"}},
          {"id":"srq-vault","method":"vault.code","params":{"session_id":"live-1","site":"example.invalid"}},
          {"id":"srq-bad-kind","method":"approval","params":{"session_id":"live-1","request_id":"r-bad-kind","kind":7,"command":"echo","choices":["once"]}},
          {"id":"srq-bad-reqid","method":"approval","params":{"session_id":"live-1","request_id":"","command":"echo","choices":["once"]}},
          {"id":"srq-bad-command","method":"approval","params":{"session_id":"live-1","request_id":"r-bad-command","command":7,"description":"visible","choices":["once"]}},
          {"id":"srq-blank","method":"approval","params":{"session_id":"live-1","request_id":"r-blank","command":" \n\t","description":"\u0007\u202E\u200B","choices":["once"]}},
          {"id":"srq-bad-choices","method":"approval","params":{"session_id":"live-1","request_id":"r-bad-choices","command":"echo","choices":"once"}},
          {"id":"srq-bad-choice-type","method":"approval","params":{"session_id":"live-1","request_id":"r-bad-choice-type","command":"echo","choices":["once",7]}}
        ]
        """#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.recorded.count == 2)
        #expect(!String(reflecting: conversation).contains(secret))
        let expectedIDs = [
            ("srq-access", "approval"),
            ("srq-bad-choice-type", "approval"),
            ("srq-bad-choices", "approval"),
            ("srq-bad-command", "approval"),
            ("srq-bad-kind", "approval"),
            ("srq-bad-reqid", "approval"),
            ("srq-blank", "approval"),
            ("srq-clarify", "clarify"),
            ("srq-network", "approval"),
            ("srq-secret", "secret"),
            ("srq-sudo", "sudo"),
            ("srq-unknown-kind", "approval"),
            ("srq-vault", "vault.code")
        ]
        #expect(conversation.desktopOnlyRequests.count == expectedIDs.count)
        for (id, method) in expectedIDs {
            #expect(conversation.desktopOnlyRequests.contains(DesktopOnlyRequest(id: id, method: method)))
        }
        #expect(transport.recorded.allSatisfy { !$0.contains("srq-access") && !$0.contains("synthetic") && !$0.contains(secret) })

        // Held desktop-only payload is converted on arrival and never reflected.
        var held = GatewayConversation(session: session, sessionID: "live-1")
        let heldTransport = RecordingGatewayTransport()
        let heldSocket = held.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = heldTransport.deliver(ready, to: &held, on: heldSocket)
        let heldRequest = "{\"jsonrpc\":\"2.0\",\"id\":\"srq-held-secret\",\"method\":\"clarify\",\"params\":{\"session_id\":\"live-1\",\"questions\":[{\"qid\":\"q1\",\"question\":\"\(secret)\"}]}}"
        #expect(heldTransport.deliver(heldRequest, to: &held, on: heldSocket).isEmpty)
        #expect(!String(reflecting: held).contains(secret))

        // Closed conversation retains no desktop-only payload.
        conversation.socketClosed(socket)
        #expect(!String(reflecting: conversation).contains(secret))
    }

    @Test func approvalTextEscapesHostileScalarsWithoutTruncation() {
        let longTail = String(repeating: "x", count: 5000) + "END"
        let requests = """
        [
          {"id":"srq-hostile","method":"approval","params":{"session_id":"live-1","request_id":"r-hostile","command":"echo \\u0007\\u202Eabc\\u200B\\uDB40\\uDC41\\u3164\\uFE0F\\n\\t\(longTail)","description":"\\u202Ddesc\\u0000\\r","choices":["once","deny"]}},
          {"id":"srq-invisible","method":"approval","params":{"session_id":"live-1","request_id":"r-invisible","command":" \\u3164\\uFE0F\\n","description":"\\uDB40\\uDC41","choices":["once"]}}
        ]
        """
        let (conversation, _, _) = liveConversation(openRequests: requests)
        #expect(conversation.status == .live)
        #expect(conversation.desktopOnlyRequests.isEmpty)
        let presented = conversation.presentedApprovals()
        #expect(presented.count == 2)
        guard let offer = presented.first(where: { $0.offer.rpcRequestID == "srq-hostile" })?.offer,
              let invisibleOffer = presented.first(where: { $0.offer.rpcRequestID == "srq-invisible" })?.offer
        else {
            Issue.record("Expected sanitized approval offers")
            return
        }
        #expect(invisibleOffer.hasCommand)
        #expect(invisibleOffer.title == " \\u{3164}\\u{FE0F}\n")
        #expect(invisibleOffer.detail == "\\u{E0041}")
        #expect(offer.title == "echo \\u{0007}\\u{202E}abc\\u{200B}\\u{E0041}\\u{3164}\\u{FE0F}\n\t\(longTail)")
        #expect(offer.detail == "\\u{202D}desc\\u{0000}\\u{000D}")
    }

    @Test func approvalEscapesBackslashAndBrailleBlankExactly() {
        let requests = """
        [
          {"id":"srq-literal","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo \\\\u{202E}","choices":["once","deny"]}},
          {"id":"srq-actual","method":"approval","params":{"session_id":"live-1","request_id":"r2","command":"echo \\u202E","choices":["once","deny"]}},
          {"id":"srq-braille","method":"approval","params":{"session_id":"live-1","request_id":"r3","command":"\\u2800","choices":["once","deny"]}},
          {"id":"srq-braille-description","method":"approval","params":{"session_id":"live-1","request_id":"r4","description":"\\u2800","choices":["once","deny"]}}
        ]
        """
        let (conversation, _, _) = liveConversation(openRequests: requests)
        #expect(conversation.status == .live)
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-braille-description", method: "approval")])
        let offers = Dictionary(uniqueKeysWithValues: conversation.presentedApprovals().map { ($0.offer.rpcRequestID, $0.offer) })
        #expect(offers["srq-literal"]?.title == "echo \\\\u{202E}")
        #expect(offers["srq-actual"]?.title == "echo \\u{202E}")
        #expect(offers["srq-literal"]?.title != offers["srq-actual"]?.title)
        #expect(offers["srq-braille"]?.hasCommand == true)
        #expect(offers["srq-braille"]?.title == "\\u{2800}")
    }

    @Test func secondReadyOrTrafficBeforeReadyNeedsNewSocket() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected initial token")
            return
        }
        let alreadyRecorded = transport.recorded.count

        let secondReady = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let badEffects = transport.deliver(secondReady, to: &conversation, on: socket)
        #expect(badEffects.isEmpty)
        #expect(conversation.status == .needsNewSocket)
        #expect(conversation.presentedApprovals().isEmpty)
        let (blockedDecision, blockedEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        #expect(blockedDecision == .rejected(.suspended))
        #expect(blockedEffects.isEmpty)
        #expect(conversation.retry().isEmpty)

        let coveringOnDeadSocket = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(conversation.receive(coveringOnDeadSocket, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(transport.recorded.count == alreadyRecorded)

        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readyEffects = transport.deliver(ready, to: &conversation, on: newSocket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: newSocket)])
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: newSocket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().count == 1)

        // Session traffic before ready also burns the socket.
        var fresh = GatewayConversation(session: session, sessionID: "live-1")
        let freshSocket = fresh.openSocket()
        let earlyTraffic = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1}}"#
        #expect(fresh.receive(earlyTraffic, on: freshSocket).isEmpty)
        #expect(fresh.status == .needsNewSocket)
        #expect(fresh.receive(ready, on: freshSocket).isEmpty)
        #expect(fresh.status == .needsNewSocket)
        let retrySocket = fresh.openSocket()
        #expect(fresh.receive(ready, on: retrySocket).count == 1)
    }

    private func awaitingCoveringRead(latestSeq: Int = 1) -> (GatewayConversation, SocketID, RecordingGatewayTransport) {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let baseline = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"events\":[],\"latest_seq\":\(latestSeq),\"truncated\":false,\"count\":0,\"epoch\":\"epoch-a\",\"open_requests\":[]}}"
        let effects = transport.deliver(baseline, to: &conversation, on: socket)
        guard case .fetchTranscript(let request) = effects.first else {
            Issue.record("Expected baseline transcript request")
            return (conversation, socket, transport)
        }
        transport.record(conversation.receiveTranscript([], for: request))
        return (conversation, socket, transport)
    }

    @Test func readStructuralContradictionsRejectWholeReadThenFreshRead() {
        let badResults = [
            #"{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-b","open_requests":[]}"#,
            #"{"events":[],"latest_seq":1,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[{"type":"status.update","session_id":"live-1","seq":2},{"type":"status.update","session_id":"live-1","seq":2}],"latest_seq":2,"truncated":false,"count":2,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[{"type":"status.update","session_id":"live-1","seq":2},{"type":"status.update","session_id":"live-1","seq":4}],"latest_seq":4,"truncated":false,"count":2,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[{"type":"status.update","session_id":"live-1","seq":1}],"latest_seq":1,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[{"type":"status.update","session_id":"live-1","seq":3}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[{"type":"status.update","session_id":"live-2","seq":2}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[],"latest_seq":-1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[],"latest_seq":1,"truncated":false,"count":-1,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[{"id":"srq-1","method":"clarify","params":{"session_id":"live-1"}},{"id":"srq-1","method":"clarify","params":{"session_id":"live-1"}}]}"#,
            #"{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[{"id":"srq-1","method":"approval","params":{"session_id":"live-2","request_id":"r1","command":"echo","choices":["once"]}}]}"#
        ]
        for (index, result) in badResults.enumerated() {
            var (conversation, socket, transport) = awaitingCoveringRead()
            let bad = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\(result)}"
            let effects = transport.deliver(bad, to: &conversation, on: socket)
            #expect(effects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)], "case \(index)")
            #expect(conversation.status == .recovering, "case \(index)")
            #expect(conversation.presentedApprovals().isEmpty, "case \(index)")
            let good = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
            #expect(transport.deliver(good, to: &conversation, on: socket).isEmpty, "case \(index)")
            #expect(conversation.status == .live, "case \(index)")
        }
    }

    @Test func latestSeqAheadAcceptsPrefixKeepsSuspendedAndReadsAgain() {
        var (conversation, socket, transport) = awaitingCoveringRead(latestSeq: 1)
        let openRequest = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        let ahead = #"{"jsonrpc":"2.0","id":2,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":2,"payload":{"kind":"status","text":"working"}}],"latest_seq":3,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":"# + openRequest + #"}}"#
        let effects = transport.deliver(ahead, to: &conversation, on: socket)
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":2}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)

        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":3,"payload":{"kind":"status","text":"done"}}],"latest_seq":3,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":"# + openRequest + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().count == 1)
    }

    private func reconnectSameEpoch(latestSeq: Int = 1) -> (GatewayConversation, SocketID, RecordingGatewayTransport) {
        var (conversation, socket, transport) = awaitingCoveringRead(latestSeq: latestSeq)
        let cover = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"events\":[],\"latest_seq\":\(latestSeq),\"truncated\":false,\"count\":0,\"epoch\":\"epoch-a\",\"open_requests\":[]}}"
        _ = transport.deliver(cover, to: &conversation, on: socket)
        conversation.socketClosed(socket)
        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: newSocket)
        return (conversation, newSocket, transport)
    }

    @Test func truncatedOrMissingRangeGoesToBaselineWithoutRequiringSeqOne() {
        // Truncated on a held cursor read starts baseline instead of a same-cursor read.
        var (conversation, socket, transport) = reconnectSameEpoch()
        #expect(transport.recorded.last == #"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#)
        let truncated = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":10,"truncated":true,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        let truncatedEffects = transport.deliver(truncated, to: &conversation, on: socket)
        #expect(truncatedEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)])

        // Baseline response may itself be truncated / start past seq 1; only latest_seq matters.
        let baseline = #"{"jsonrpc":"2.0","id":4,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":10}],"latest_seq":10,"truncated":true,"count":1,"epoch":"epoch-a","open_requests":[{"id":"srq-old","method":"clarify","params":{"session_id":"live-1"}}]}}"#
        let baselineEffects = transport.deliver(baseline, to: &conversation, on: socket)
        guard case .fetchTranscript(let transcriptRequest) = baselineEffects.first else {
            Issue.record("Expected baseline transcript fetch")
            return
        }
        #expect(transcriptRequest.baselineSeq == 10)
        let replacement = [ChatMessage(id: "new-1", role: .assistant, text: "replacement", timestamp: Date(timeIntervalSince1970: 2))]
        let afterTranscript = conversation.receiveTranscript(replacement, for: transcriptRequest)
        transport.record(afterTranscript)
        #expect(afterTranscript == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.events.since","params":{"session_id":"live-1","last_seen":10}}"#, on: socket)])
        #expect(conversation.messages == replacement)
        let cover = #"{"jsonrpc":"2.0","id":5,"result":{"events":[],"latest_seq":10,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)

        // A leading missing range on a held-cursor read also goes to baseline.
        var (second, secondSocket, secondTransport) = reconnectSameEpoch()
        let missing = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":3}],"latest_seq":3,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        let missingEffects = secondTransport.deliver(missing, to: &second, on: secondSocket)
        #expect(missingEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: secondSocket)])
    }

    @Test func readErrorAndThreeReadLimitRequireRetry() {
        var (conversation, socket, transport) = awaitingCoveringRead(latestSeq: 1)
        let errorResponse = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"synthetic failure"}}"#
        #expect(transport.deliver(errorResponse, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(conversation.presentedApprovals().isEmpty)

        let retryEffects = conversation.retry()
        transport.record(retryEffects)
        #expect(retryEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        let recovered = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(recovered, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)

        // Three automatic reads without reaching live stops at needsRetry.
        var (limited, limitedSocket, limitedTransport) = awaitingCoveringRead(latestSeq: 1)
        let prefix2 = #"{"jsonrpc":"2.0","id":2,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":2}],"latest_seq":3,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        let read3 = limitedTransport.deliver(prefix2, to: &limited, on: limitedSocket)
        #expect(read3 == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":2}}"#, on: limitedSocket)])
        let prefix3 = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":3}],"latest_seq":4,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(limitedTransport.deliver(prefix3, to: &limited, on: limitedSocket).isEmpty)
        #expect(limited.status == .needsRetry)
        let limitedRetry = limited.retry()
        limitedTransport.record(limitedRetry)
        #expect(limitedRetry == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":3}}"#, on: limitedSocket)])
        let cover4 = #"{"jsonrpc":"2.0","id":4,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":4}],"latest_seq":4,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(limitedTransport.deliver(cover4, to: &limited, on: limitedSocket).isEmpty)
        #expect(limited.status == .live)
    }

    @Test func cancelWithGapWithdrawsImmediatelyAndHeldEventMergesAfterRead() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let cancel = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":3,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}}"#
        let effects = transport.deliver(cancel, to: &conversation, on: socket)
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.status == .recovering)
        let (decision, decideEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        if case .accepted = decision {
            Issue.record("Cancelled offer must not accept")
        }
        #expect(decideEffects.isEmpty)
        #expect(!transport.recorded.contains { $0.contains("srq-1") && $0.contains("result") })

        // The read sent after the cancel covers seq 2 and the cancel at seq 3.
        let read = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":2},{"type":"request.cancel","session_id":"live-1","seq":3,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}],"latest_seq":3,"truncated":false,"count":2,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(read, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)

        // A later snapshot naming the cancelled id is a contradiction in this epoch.
        conversation.socketClosed(socket)
        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readyEffects = transport.deliver(ready, to: &conversation, on: newSocket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":3}}"#, on: newSocket)])
        let resurrect = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":3,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        let rejectEffects = transport.deliver(resurrect, to: &conversation, on: newSocket)
        #expect(rejectEffects == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.events.since","params":{"session_id":"live-1","last_seen":3}}"#, on: newSocket)])
        #expect(conversation.presentedApprovals().isEmpty)
    }

    @Test func requestArrivingMidReadIsHeldAndAbsenceTriggersAnotherRead() {
        let first = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: first)
        #expect(conversation.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-1"])
        conversation.socketClosed(socket)
        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readyEffects = transport.deliver(ready, to: &conversation, on: newSocket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: newSocket)])
        #expect(conversation.presentedApprovals().isEmpty)

        let midReadRequest = #"{"jsonrpc":"2.0","id":"srq-2","method":"approval","params":{"session_id":"live-1","request_id":"r2","command":"echo two","choices":["once","deny"]}}"#
        #expect(transport.deliver(midReadRequest, to: &conversation, on: newSocket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)

        let missingSecond = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + first + #"}}"#
        let again = transport.deliver(missingSecond, to: &conversation, on: newSocket)
        #expect(again == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: newSocket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)

        let both = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}},{"id":"srq-2","method":"approval","params":{"session_id":"live-1","request_id":"r2","command":"echo two","choices":["once","deny"]}}]"#
        let cover = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + both + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: newSocket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-1", "srq-2"])
    }

    @Test func answeredByUsIsSeparateFromResolvedAndCanReappearOnNewSocket() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let firstToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected first token")
            return
        }
        let (firstDecision, firstEffects) = conversation.decide(token: firstToken, choice: .allowOnce, now: 5)
        transport.record(firstEffects)
        #expect(firstDecision == .accepted(rpcRequestID: "srq-1", choice: .allowOnce))
        #expect(firstEffects == [.send(#"{"jsonrpc":"2.0","id":"srq-1","result":{"choice":"once"}}"#, on: socket)])
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.answeredApprovals.map(\.rpcRequestID).sorted() == ["srq-1"])
        #expect(conversation.answeredApprovals.first?.choice == .allowOnce)

        // Double tap never sends twice.
        let (secondDecision, secondEffects) = conversation.decide(token: firstToken, choice: .allowOnce, now: 6)
        if case .accepted = secondDecision {
            Issue.record("Double tap must not accept")
        }
        #expect(secondEffects.isEmpty)
        let answerCount = transport.recorded.filter { $0.contains("\"result\":{\"choice\"") }.count
        #expect(answerCount == 1)

        // Same socket read still listing the answered request keeps it non-actionable.
        let gap = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":3}}"#
        let readEffects = transport.deliver(gap, to: &conversation, on: socket)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        let sameSocketRead = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":2},{"type":"status.update","session_id":"live-1","seq":3}],"latest_seq":3,"truncated":false,"count":2,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(sameSocketRead, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.answeredApprovals.map(\.rpcRequestID).sorted() == ["srq-1"])
        #expect(transport.recorded.filter { $0.contains("\"result\":{\"choice\"") }.count == 1)

        // A new socket with a covering read that still lists it presents it again.
        conversation.socketClosed(socket)
        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readyEffects = transport.deliver(ready, to: &conversation, on: newSocket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":3}}"#, on: newSocket)])
        #expect(conversation.answeredApprovals.isEmpty)
        let cover = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":3,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: newSocket).isEmpty)
        guard let secondToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected fresh token after reconnect")
            return
        }
        #expect(secondToken.presentationGeneration > firstToken.presentationGeneration)
        #expect(secondToken.rpcRequestID == "srq-1")
        let staleOld = conversation.decide(token: firstToken, choice: .deny, now: 7)
        #expect(staleOld.0 == .rejected(.staleDecisionToken))
        #expect(staleOld.1.isEmpty)
        let (freshDecision, freshEffects) = conversation.decide(token: secondToken, choice: .deny, now: 8)
        transport.record(freshEffects)
        #expect(freshDecision == .accepted(rpcRequestID: "srq-1", choice: .deny))
        #expect(freshEffects == [.send(#"{"jsonrpc":"2.0","id":"srq-1","result":{"choice":"deny"}}"#, on: newSocket)])
        #expect(transport.recorded.filter { $0.contains("\"result\":{\"choice\"") }.count == 2)
    }

    @Test func coveringReadAbsenceResolvesRequestTerminallyUntilNewEpoch() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        #expect(conversation.presentedApprovals().count == 1)
        conversation.socketClosed(socket)
        let socket2 = conversation.openSocket()
        let readyA = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(readyA, to: &conversation, on: socket2)
        // Absence from the covering snapshot closes the pre-read request terminally.
        let absent = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(absent, to: &conversation, on: socket2).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)

        conversation.socketClosed(socket2)
        let socket3 = conversation.openSocket()
        _ = transport.deliver(readyA, to: &conversation, on: socket3)
        let resurrect = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        let rejectEffects = transport.deliver(resurrect, to: &conversation, on: socket3)
        #expect(rejectEffects == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket3)])
        #expect(conversation.presentedApprovals().isEmpty)

        // A new epoch starts clean and may reuse the RPC id.
        conversation.socketClosed(socket3)
        let socket4 = conversation.openSocket()
        let readyB = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-b"}}}"#
        let baseEffects = transport.deliver(readyB, to: &conversation, on: socket4)
        #expect(baseEffects == [.send(#"{"jsonrpc":"2.0","id":6,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket4)])
        let baseline = #"{"jsonrpc":"2.0","id":6,"result":{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-b","open_requests":[]}}"#
        guard case .fetchTranscript(let transcriptRequest) = transport.deliver(baseline, to: &conversation, on: socket4).first else {
            Issue.record("Expected transcript request for new epoch")
            return
        }
        let readEffects = conversation.receiveTranscript([], for: transcriptRequest)
        transport.record(readEffects)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":7,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket4)])
        let reused = #"{"jsonrpc":"2.0","id":7,"result":{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-b","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(reused, to: &conversation, on: socket4).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-1"])
    }

    @Test func sameRequestIDDuplicateIsHarmlessAndChangedContentSuspendsThenReads() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected initial token")
            return
        }
        let duplicate = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}"#
        #expect(transport.deliver(duplicate, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().first?.token == token)

        let changed = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo CHANGED","choices":["once","deny"]}}"#
        let conflictEffects = transport.deliver(changed, to: &conversation, on: socket)
        #expect(conflictEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        let (blocked, blockedEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        if case .accepted = blocked {
            Issue.record("Conflicting content must suspend the old offer")
        }
        #expect(blockedEffects.isEmpty)

        // A covering read with the original content recovers with a fresh token.
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        guard let freshToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected fresh token")
            return
        }
        #expect(freshToken.presentationGeneration > token.presentationGeneration)
        #expect(conversation.presentedApprovals().first?.offer.title == "echo one")
    }

    @Test func heldLiveBufferOverflowFallsBackToBaseline() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        var lastEffects: [GatewayEffect] = []
        for offset in 0..<1025 {
            let seq = offset + 2
            let event = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"status.update\",\"session_id\":\"live-1\",\"seq\":\(seq)}}"
            lastEffects = transport.deliver(event, to: &conversation, on: socket)
        }
        #expect(lastEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        let baseline = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":2,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let request) = transport.deliver(baseline, to: &conversation, on: socket).first else {
            Issue.record("Expected baseline transcript after overflow")
            return
        }
        let readEffects = conversation.receiveTranscript([], for: request)
        transport.record(readEffects)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":2}}"#, on: socket)])
        #expect(conversation.status == .recovering)
    }

    @Test func liveEventSameSeqIdenticalDuplicateAndChangedContentContradiction() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let eventA = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":2,"payload":{"kind":"status","text":"A"}}}"#
        #expect(transport.deliver(eventA, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(transport.deliver(eventA, to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().first?.token == token)

        let eventB = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":2,"payload":{"kind":"status","text":"B"}}}"#
        let effects = transport.deliver(eventB, to: &conversation, on: socket)
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":2}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        let (blocked, blockedEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        if case .accepted = blocked {
            Issue.record("Contradiction must suspend")
        }
        #expect(blockedEffects.isEmpty)

        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":2,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().count == 1)
    }

    @Test func baselineReadResponseStructuralContradictionsRejectAndRetryBaseline() {
        let badResults = [
            #"{"events":[],"latest_seq":-1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-b","open_requests":[]}"#,
            #"{"events":{},"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":{}}"#,
            #"{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-a"}"#
        ]
        for (index, result) in badResults.enumerated() {
            var conversation = GatewayConversation(session: session, sessionID: "live-1")
            let transport = RecordingGatewayTransport()
            let socket = conversation.openSocket()
            let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
            _ = transport.deliver(ready, to: &conversation, on: socket)
            let bad = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\(result)}"
            let effects = transport.deliver(bad, to: &conversation, on: socket)
            #expect(effects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)], "baseline case \(index)")
        }
    }

    @Test func baselineValidatesOnlyUsedStructureNotEventOrOpenRequestContents() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let baseline = #"{"jsonrpc":"2.0","id":1,"result":{"events":[{"type":"status.update","session_id":"live-2","seq":0},7],"latest_seq":5,"truncated":"not-used","count":99,"epoch":"epoch-a","open_requests":[{"id":"bad","method":"clarify","params":{"session_id":"live-2","broken":true}},{"id":"bad","method":"clarify","params":{"session_id":"live-2"}},null]}}"#
        let effects = transport.deliver(baseline, to: &conversation, on: socket)
        guard case .fetchTranscript(let transcriptRequest) = effects.first else {
            Issue.record("Expected baseline to accept unused list contents")
            return
        }
        #expect(transcriptRequest.baselineSeq == 5)
        #expect(conversation.status == .recovering)
    }

    @Test func twoConversationsWithSameRPCIDAndLateOldSocketDataAreIsolated() {
        let reqA = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo A","choices":["once","deny"]}}]"#
        var (conversationA, socketA, transportA) = liveConversation(openRequests: reqA)
        var conversationB = GatewayConversation(
            session: SessionKey(scope: scope, conversationID: "conv-2"),
            sessionID: "live-2"
        )
        let transportB = RecordingGatewayTransport()
        let socketB = conversationB.openSocket()
        let readyB = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transportB.deliver(readyB, to: &conversationB, on: socketB)
        let baseB = #"{"jsonrpc":"2.0","id":1,"result":{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let transcriptB) = transportB.deliver(baseB, to: &conversationB, on: socketB).first else {
            Issue.record("Expected transcript B")
            return
        }
        transportB.record(conversationB.receiveTranscript([], for: transcriptB))
        let reqB = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-2","request_id":"r-other","command":"echo B","choices":["once","deny"]}}]"#
        let coverB = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + reqB + #"}}"#
        _ = transportB.deliver(coverB, to: &conversationB, on: socketB)
        #expect(conversationA.presentedApprovals().first?.offer.id == "r1")
        #expect(conversationB.presentedApprovals().first?.offer.id == "r-other")
        guard let tokenA = conversationA.presentedApprovals().first?.token,
              let tokenB = conversationB.presentedApprovals().first?.token
        else {
            Issue.record("Expected both tokens")
            return
        }
        let (decisionA, effectsA) = conversationA.decide(token: tokenA, choice: .allowOnce, now: 1)
        let (decisionB, effectsB) = conversationB.decide(token: tokenB, choice: .deny, now: 2)
        #expect(decisionA == .accepted(rpcRequestID: "srq-1", choice: .allowOnce))
        #expect(decisionB == .accepted(rpcRequestID: "srq-1", choice: .deny))
        #expect(effectsA == [.send(#"{"jsonrpc":"2.0","id":"srq-1","result":{"choice":"once"}}"#, on: socketA)])
        #expect(effectsB == [.send(#"{"jsonrpc":"2.0","id":"srq-1","result":{"choice":"deny"}}"#, on: socketB)])

        // Late frames from an old socket are ignored and change nothing.
        let socketA2 = conversationA.openSocket()
        let before = conversationA
        let lateEvent = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":2}}"#
        let lateRead = #"{"jsonrpc":"2.0","id":9,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(conversationA.receive(lateEvent, on: socketA).isEmpty)
        #expect(conversationA.receive(lateRead, on: socketA).isEmpty)
        #expect(conversationA == before)
        #expect(socketA2 != socketA)
        _ = transportA
    }

    @Test func cancelDuringRecoveryWithdrawsImmediatelyAndSnapshotIsContradiction() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        conversation.socketClosed(socket)
        let socket2 = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readEffects = transport.deliver(ready, to: &conversation, on: socket2)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket2)])
        let cancel = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}}"#
        #expect(transport.deliver(cancel, to: &conversation, on: socket2).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)

        let resurrect = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        let rejectEffects = transport.deliver(resurrect, to: &conversation, on: socket2)
        #expect(rejectEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket2)])

        let full = #"{"jsonrpc":"2.0","id":4,"result":{"events":[{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(full, to: &conversation, on: socket2).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
        let (decision, decideEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        if case .accepted = decision {
            Issue.record("Cancelled request must remain non-actionable")
        }
        #expect(decideEffects.isEmpty)
    }

    @Test func logoutAndClosedSocketIgnoreLateReadAndTranscript() {
        var (conversation, socket, _) = awaitingCoveringRead(latestSeq: 1)
        conversation.logOut()
        #expect(conversation.status == .closed)
        let lateRead = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(conversation.receive(lateRead, on: socket).isEmpty)
        #expect(conversation.messages.isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.retry().isEmpty)
        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(conversation.receive(ready, on: newSocket).isEmpty)
        #expect(conversation.status == .closed)

        var second = GatewayConversation(session: session, sessionID: "live-1")
        let secondTransport = RecordingGatewayTransport()
        let secondSocket = second.openSocket()
        _ = secondTransport.deliver(ready, to: &second, on: secondSocket)
        let baseline = #"{"jsonrpc":"2.0","id":1,"result":{"events":[],"latest_seq":4,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let request) = secondTransport.deliver(baseline, to: &second, on: secondSocket).first else {
            Issue.record("Expected transcript request")
            return
        }
        let stale = TranscriptRequest(
            id: request.id + 99,
            session: session,
            sessionID: "live-1",
            epoch: "epoch-a",
            baselineSeq: 4
        )
        let staleMessage = ChatMessage(id: "stale", role: .assistant, text: "stale", timestamp: Date(timeIntervalSince1970: 1))
        #expect(second.receiveTranscript([staleMessage], for: stale).isEmpty)
        #expect(second.messages.isEmpty)
        let freshMessage = ChatMessage(id: "fresh", role: .assistant, text: "fresh", timestamp: Date(timeIntervalSince1970: 2))
        let freshEffects = second.receiveTranscript([freshMessage], for: request)
        secondTransport.record(freshEffects)
        #expect(freshEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":4}}"#, on: secondSocket)])
        #expect(second.messages == [freshMessage])
        second.socketClosed(secondSocket)
        #expect(second.receiveTranscript([staleMessage], for: request).isEmpty)
        #expect(second.messages == [freshMessage])
    }

    @Test func transcriptFailureNeedsRetryAndEventsNeverBecomeMessages() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let baseline = #"{"jsonrpc":"2.0","id":1,"result":{"events":[{"type":"message.delta","session_id":"live-1","seq":1,"payload":{"text":"event text"}}],"latest_seq":3,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let firstTranscript) = transport.deliver(baseline, to: &conversation, on: socket).first else {
            Issue.record("Expected first transcript")
            return
        }
        let stale = TranscriptRequest(
            id: firstTranscript.id + 50,
            session: session,
            sessionID: "live-1",
            epoch: "epoch-a",
            baselineSeq: 3
        )
        conversation.transcriptFailed(stale)
        #expect(conversation.status == .recovering)
        conversation.transcriptFailed(firstTranscript)
        #expect(conversation.status == .needsRetry)
        #expect(conversation.messages.isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)

        let retryEffects = conversation.retry()
        transport.record(retryEffects)
        #expect(retryEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)])
        let secondBaseline = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":3,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let secondTranscript) = transport.deliver(secondBaseline, to: &conversation, on: socket).first else {
            Issue.record("Expected second transcript")
            return
        }
        let message = ChatMessage(id: "m1", role: .assistant, text: "from transcript", timestamp: Date(timeIntervalSince1970: 1))
        let readEffects = conversation.receiveTranscript([message], for: secondTranscript)
        transport.record(readEffects)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":3}}"#, on: socket)])
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":3,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.messages == [message])
        let liveEvent = #"{"jsonrpc":"2.0","method":"event","params":{"type":"message.delta","session_id":"live-1","seq":4,"payload":{"text":"NOT A MESSAGE"}}}"#
        #expect(transport.deliver(liveEvent, to: &conversation, on: socket).isEmpty)
        let approvalLikeEvent = #"{"jsonrpc":"2.0","method":"event","params":{"type":"approval","session_id":"live-1","seq":5,"payload":{"request_id":"r-event","command":"echo event","choices":["once","deny"]}}}"#
        #expect(transport.deliver(approvalLikeEvent, to: &conversation, on: socket).isEmpty)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.messages == [message])
    }

    @Test func cancelInsideReadEventsWithdrawsAndConflictsWithSnapshotListingID() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        conversation.socketClosed(socket)
        let socket2 = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket2)
        let contradictory = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        let effects = transport.deliver(contradictory, to: &conversation, on: socket2)
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket2)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)

        // The cancellation is terminal and the next read without the id recovers.
        let clean = #"{"jsonrpc":"2.0","id":4,"result":{"events":[{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(clean, to: &conversation, on: socket2).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)
    }

    @Test func heldRequestAbsentFromSubsequentReadIsClosedNotLooping() {
        // Arrived while transcript was pending: the next read was sent after it.
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let baseline = #"{"jsonrpc":"2.0","id":1,"result":{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let transcriptRequest) = transport.deliver(baseline, to: &conversation, on: socket).first else {
            Issue.record("Expected transcript request")
            return
        }
        let late = #"{"jsonrpc":"2.0","id":"srq-late","method":"approval","params":{"session_id":"live-1","request_id":"r-late","command":"echo late","choices":["once","deny"]}}"#
        #expect(transport.deliver(late, to: &conversation, on: socket).isEmpty)
        let readEffects = conversation.receiveTranscript([], for: transcriptRequest)
        transport.record(readEffects)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)])
        let absent = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":0,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(absent, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)

        // Arrived during read A, absent from read A and read B: read B was sent
        // after it arrived, so absence closes it instead of looping.
        let requests = #"[]"#
        var (second, secondOldSocket, secondTransport) = liveConversation(openRequests: requests)
        second.socketClosed(secondOldSocket)
        let secondSocket = second.openSocket()
        let readyA = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readAEffects = secondTransport.deliver(readyA, to: &second, on: secondSocket)
        #expect(readAEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: secondSocket)])
        #expect(secondTransport.deliver(late, to: &second, on: secondSocket).isEmpty)
        let missInA = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        let readBEffects = secondTransport.deliver(missInA, to: &second, on: secondSocket)
        #expect(readBEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: secondSocket)])
        #expect(second.presentedApprovals().isEmpty)
        let missInB = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(secondTransport.deliver(missInB, to: &second, on: secondSocket).isEmpty)
        #expect(second.status == .live)
        #expect(second.presentedApprovals().isEmpty)
    }

    @Test func openSocketAndBurnedSocketDropHeldOldSocketData() {
        let oldRequest = #"{"jsonrpc":"2.0","id":"srq-old","method":"approval","params":{"session_id":"live-1","request_id":"r-old","command":"echo old","choices":["once","deny"]}}"#
        let oldRequestJSON = #"[{"id":"srq-old","method":"approval","params":{"session_id":"live-1","request_id":"r-old","command":"echo old","choices":["once","deny"]}}]"#
        let oldEvent = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":5}}"#
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#

        var (conversation, socket, transport) = awaitingCoveringRead(latestSeq: 1)
        #expect(transport.deliver(oldRequest, to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver(oldEvent, to: &conversation, on: socket).isEmpty)
        let socket2 = conversation.openSocket()
        #expect(transport.deliver(ready, to: &conversation, on: socket2) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket2)])
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket2).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().isEmpty)

        conversation.socketClosed(socket2)
        let socket3 = conversation.openSocket()
        #expect(transport.deliver(ready, to: &conversation, on: socket3) == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket3)])
        let listed = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + oldRequestJSON + #"}}"#
        #expect(transport.deliver(listed, to: &conversation, on: socket3).isEmpty)
        #expect(conversation.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-old"])

        // Going to needsNewSocket also drops held data from that socket.
        var (second, secondSocket, secondTransport) = awaitingCoveringRead(latestSeq: 1)
        #expect(secondTransport.deliver(oldRequest, to: &second, on: secondSocket).isEmpty)
        #expect(secondTransport.deliver(oldEvent, to: &second, on: secondSocket).isEmpty)
        let secondReady = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(secondTransport.deliver(secondReady, to: &second, on: secondSocket).isEmpty)
        #expect(second.status == .needsNewSocket)
        let cleanSocket = second.openSocket()
        #expect(secondTransport.deliver(ready, to: &second, on: cleanSocket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: cleanSocket)])
        let cleanCover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(secondTransport.deliver(cleanCover, to: &second, on: cleanSocket).isEmpty)
        #expect(second.status == .live)
        second.socketClosed(cleanSocket)
        let lastSocket = second.openSocket()
        #expect(secondTransport.deliver(ready, to: &second, on: lastSocket) == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: lastSocket)])
        let secondListed = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + oldRequestJSON + #"}}"#
        #expect(secondTransport.deliver(secondListed, to: &second, on: lastSocket).isEmpty)
        #expect(second.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-old"])
    }

    @Test func malformedFrameSuspendsAndStartsOneFreshReadPerFrameWithinLimit() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let token = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected token")
            return
        }
        let malformedEffects = transport.deliver("not json", to: &conversation, on: socket)
        #expect(malformedEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        let (blocked, blockedEffects) = conversation.decide(token: token, choice: .allowOnce, now: 1)
        if case .accepted = blocked {
            Issue.record("Malformed frame must suspend approvals")
        }
        #expect(blockedEffects.isEmpty)
        let recover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(recover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)

        // One follow-up read per malformed frame, capped at three automatic reads.
        for expectedID in 4...6 {
            let effects = transport.deliver("{malformed", to: &conversation, on: socket)
            #expect(effects == [.send("{\"jsonrpc\":\"2.0\",\"id\":\(expectedID),\"method\":\"session.events.since\",\"params\":{\"session_id\":\"live-1\",\"last_seen\":1}}", on: socket)])
            #expect(conversation.status == .recovering)
        }
        #expect(transport.deliver("{malformed", to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
    }

    @Test func changedLiveDuplicateCoveringReadReplacesAndDesktopComparesMethodOnly() {
        let initial = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: initial)
        guard let oldToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected initial token")
            return
        }
        let changed = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo two","choices":["once","deny"]}}"#
        #expect(transport.deliver(changed, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.presentedApprovals().isEmpty)
        let authoritative = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo two","choices":["once","deny"]}}]"#
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + authoritative + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        guard let freshToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected fresh token with authoritative content")
            return
        }
        #expect(freshToken.rpcRequestID == "srq-1")
        #expect(conversation.presentedApprovals().first?.offer.title == "echo two")
        #expect(freshToken.presentationGeneration > oldToken.presentationGeneration)

        // Desktop-only requests compare only their method across snapshots/live duplicates.
        let mixed = #"[{"id":"srq-app","method":"approval","params":{"session_id":"live-1","request_id":"r-app","command":"echo app","choices":["once","deny"]}},{"id":"srq-clarify","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"One?"}]}}]"#
        var (second, secondSocket, secondTransport) = liveConversation(openRequests: mixed)
        guard let approvalToken = second.presentedApprovals().first?.token else {
            Issue.record("Expected approval token beside desktop-only request")
            return
        }
        #expect(second.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-clarify", method: "clarify")])
        let clarifyChanged = #"{"jsonrpc":"2.0","id":"srq-clarify","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"One?"}],"answers":{"q1":"yes"}}}"#
        #expect(secondTransport.deliver(clarifyChanged, to: &second, on: secondSocket).isEmpty)
        #expect(second.status == .live)
        #expect(second.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-app"])
        #expect(second.presentedApprovals().first?.token == approvalToken)
    }

    @Test func desktopOnlyRequestsAreRebuiltByCoveringReadAndRemovedOnCancel() {
        let mixed = #"[{"id":"srq-app","method":"approval","params":{"session_id":"live-1","request_id":"r-app","command":"echo app","choices":["once","deny"]}},{"id":"srq-c","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"One?"}]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: mixed)
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-c", method: "clarify")])
        conversation.socketClosed(socket)
        let socket2 = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket2)
        let rebuilt = #"[{"id":"srq-app","method":"approval","params":{"session_id":"live-1","request_id":"r-app","command":"echo app","choices":["once","deny"]}},{"id":"srq-d","method":"secret","params":{"session_id":"live-1","env_var":"TOKEN","prompt":"Value"}}]"#
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + rebuilt + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket2).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-d", method: "secret")])

        var (second, secondSocket, secondTransport) = liveConversation(openRequests: mixed)
        #expect(second.desktopOnlyRequests.count == 1)
        let cancel = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-c","method":"clarify","reason":"interrupted"}}}"#
        #expect(secondTransport.deliver(cancel, to: &second, on: secondSocket).isEmpty)
        #expect(second.desktopOnlyRequests.isEmpty)
        #expect(second.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-app"])
    }

    @Test func eventContentWindowKeepsOnlyRecent512Events() {
        var (conversation, socket, transport) = liveConversation(openRequests: #"[]"#)
        for seq in 2...514 {
            let event = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"status.update\",\"session_id\":\"live-1\",\"seq\":\(seq),\"payload\":{\"text\":\"e\(seq)\"}}}"
            #expect(transport.deliver(event, to: &conversation, on: socket).isEmpty)
        }
        #expect(conversation.status == .live)
        let oldChanged = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":2,"payload":{"text":"CHANGED"}}}"#
        #expect(transport.deliver(oldChanged, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        let recentChanged = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":514,"payload":{"text":"CHANGED"}}}"#
        #expect(transport.deliver(recentChanged, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":514}}"#, on: socket)])
        #expect(conversation.status == .recovering)
    }

    @Test func conflictDuringTranscriptRestartsBaselineWithoutSkippingIt() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        let cancel = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}}"#
        #expect(transport.deliver(cancel, to: &conversation, on: socket).isEmpty)
        conversation.socketClosed(socket)
        let socket2 = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let read3 = transport.deliver(ready, to: &conversation, on: socket2)
        #expect(read3 == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":2}}"#, on: socket2)])
        let truncated = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":5,"truncated":true,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        let baseline = transport.deliver(truncated, to: &conversation, on: socket2)
        #expect(baseline == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket2)])
        let baselineResponse = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":5,"truncated":true,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let transcriptRequest) = transport.deliver(baselineResponse, to: &conversation, on: socket2).first else {
            Issue.record("Expected baseline transcript request")
            return
        }
        #expect(transcriptRequest.baselineSeq == 5)

        // A reused cancelled id during the transcript fetch must restart the
        // baseline, not skip it with a covering read from the old cursor.
        let reused = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo changed","choices":["once","deny"]}}"#
        let effects = transport.deliver(reused, to: &conversation, on: socket2)
        #expect(effects == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket2)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
    }

    @Test func intMaxLatestSeqBaselineAndLiveEventDoNotOverflow() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(transport.deliver(ready, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)])
        let baseline = #"{"jsonrpc":"2.0","id":1,"result":{"events":[],"latest_seq":9223372036854775807,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let transcriptRequest) = transport.deliver(baseline, to: &conversation, on: socket).first else {
            Issue.record("Expected transcript request at Int.max baseline")
            return
        }
        #expect(transcriptRequest.baselineSeq == Int.max)
        let readEffects = conversation.receiveTranscript([], for: transcriptRequest)
        transport.record(readEffects)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":9223372036854775807}}"#, on: socket)])
        let cover = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":9223372036854775807,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        let liveEvent = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":9223372036854775807,"payload":{"kind":"status","text":"synthetic"}}}"#
        #expect(transport.deliver(liveEvent, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
    }

    @Test func baselineAtIntMaxMinusOneWithTwoEventsAtIntMaxRejectsWithoutOverflow() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let baseline = #"{"jsonrpc":"2.0","id":1,"result":{"events":[],"latest_seq":9223372036854775806,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let transcriptRequest) = transport.deliver(baseline, to: &conversation, on: socket).first else {
            Issue.record("Expected transcript request at Int.max-1 baseline")
            return
        }
        let readEffects = conversation.receiveTranscript([], for: transcriptRequest)
        transport.record(readEffects)
        #expect(readEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":9223372036854775806}}"#, on: socket)])
        let twoMaxEvents = #"{"jsonrpc":"2.0","id":2,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":9223372036854775807},{"type":"status.update","session_id":"live-1","seq":9223372036854775807}],"latest_seq":9223372036854775807,"truncated":false,"count":2,"epoch":"epoch-a","open_requests":[]}}"#
        let rejectEffects = transport.deliver(twoMaxEvents, to: &conversation, on: socket)
        #expect(rejectEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":9223372036854775806}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        let oneMaxEvent = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":9223372036854775807,"payload":{"text":"A"}}],"latest_seq":9223372036854775807,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(oneMaxEvent, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        let duplicate = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":9223372036854775807,"payload":{"text":"A"}}}"#
        #expect(transport.deliver(duplicate, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        let changed = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":9223372036854775807,"payload":{"text":"B"}}}"#
        #expect(transport.deliver(changed, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":9223372036854775807}}"#, on: socket)])
        #expect(conversation.status == .recovering)
    }

    @Test func reusedKnownIDWithMalformedEnvelopeHitsConflictAndResolvedChecks() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        guard let firstToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected initial token")
            return
        }
        let badParams = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":7}"#
        let conflictEffects = transport.deliver(badParams, to: &conversation, on: socket)
        #expect(conflictEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.desktopOnlyRequests.isEmpty)
        let (blocked, blockedEffects) = conversation.decide(token: firstToken, choice: .allowOnce, now: 1)
        if case .accepted = blocked {
            Issue.record("Malformed reuse must suspend the old token")
        }
        #expect(blockedEffects.isEmpty)
        let recover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(recover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)

        let wrongSessionType = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":7,"request_id":"r1","command":"echo changed","choices":["once"]}}"#
        let wrongTypeEffects = transport.deliver(wrongSessionType, to: &conversation, on: socket)
        #expect(wrongTypeEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.desktopOnlyRequests.isEmpty)
        let recover2 = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(recover2, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        guard let recoveredToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected fresh token")
            return
        }
        let otherSession = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"live-2","request_id":"r1","command":"echo other","choices":["once"]}}"#
        #expect(transport.deliver(otherSession, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().first?.token == recoveredToken)

        // A cancelled id reused with malformed params is still terminal-conflict,
        // not a desktop-only listing.
        var (cancelled, cancelSocket, cancelTransport) = liveConversation(openRequests: requests)
        let cancel = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-1","method":"approval","reason":"interrupted"}}}"#
        #expect(cancelTransport.deliver(cancel, to: &cancelled, on: cancelSocket).isEmpty)
        let resolvedReuse = cancelTransport.deliver(badParams, to: &cancelled, on: cancelSocket)
        #expect(resolvedReuse == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":2}}"#, on: cancelSocket)])
        #expect(cancelled.desktopOnlyRequests.isEmpty)
        #expect(cancelled.presentedApprovals().isEmpty)

        // A known desktop-only id with a malformed reuse is still a conflict,
        // and the id is not listed twice.
        let mixed = #"[{"id":"srq-c","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"One?"}]}}]"#
        var (desktop, desktopSocket, desktopTransport) = liveConversation(openRequests: mixed)
        let desktopBad = #"{"jsonrpc":"2.0","id":"srq-c","method":"clarify","params":7}"#
        let desktopEffects = desktopTransport.deliver(desktopBad, to: &desktop, on: desktopSocket)
        #expect(desktopEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: desktopSocket)])
        #expect(desktop.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-c", method: "clarify")])
        #expect(desktop.status == .recovering)
    }

    @Test func heldEventConflictingWithReadIsDroppedAndOneFollowUpReadRecovers() {
        var (conversation, oldSocket, transport) = liveConversation(openRequests: #"[]"#)
        conversation.socketClosed(oldSocket)
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(transport.deliver(ready, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        let held = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":2,"payload":{"text":"HELD"}}}"#
        #expect(transport.deliver(held, to: &conversation, on: socket).isEmpty)
        let readResponse = #"{"jsonrpc":"2.0","id":3,"result":{"events":[{"type":"status.update","session_id":"live-1","seq":2,"payload":{"text":"READ"}}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}}"#
        let followUp = transport.deliver(readResponse, to: &conversation, on: socket)
        #expect(followUp == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":2}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        let nextRead = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":2,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(nextRead, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
    }

    @Test func desktopOnlyPayloadsAreNeverRetainedInConversationState() {
        let secret = "SYNTHETIC-DESKTOP-SECRET-91f2"
        let requests = """
        [
          {"id":"srq-secret","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"\(secret)"}]}}
        ]
        """
        let (live, _, _) = liveConversation(openRequests: requests)
        #expect(live.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-secret", method: "clarify")])
        #expect(!String(reflecting: live).contains(secret))

        // Held desktop-only request while a read is pending.
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let held = "{\"jsonrpc\":\"2.0\",\"id\":\"srq-held-secret\",\"method\":\"secret\",\"params\":{\"session_id\":\"live-1\",\"prompt\":\"\(secret)\"}}"
        #expect(transport.deliver(held, to: &conversation, on: socket).isEmpty)
        #expect(!String(reflecting: conversation).contains(secret))

        // request.cancel reason is not retained after applying the event.
        let (cancelling, cancelSocket, cancelTransport) = liveConversation(openRequests: #"[]"#)
        var cancelConversation = cancelling
        let cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"request.cancel\",\"session_id\":\"live-1\",\"seq\":2,\"payload\":{\"id\":\"srq-cancel-secret\",\"method\":\"approval\",\"reason\":\"\(secret)\"}}}"
        #expect(cancelTransport.deliver(cancel, to: &cancelConversation, on: cancelSocket).isEmpty)
        #expect(!String(reflecting: cancelConversation).contains(secret))
    }

    @Test func invisibleCommandIsShownAndDescriptionOnlyMarksNoCommand() {
        let requests = """
        [
          {"id":"srq-invisible-command","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"\\u200B","description":"visible description","choices":["once","deny"]}},
          {"id":"srq-description-only","method":"approval","params":{"session_id":"live-1","request_id":"r2","description":"Description only","choices":["once","deny"]}},
          {"id":"srq-whitespace-command","method":"approval","params":{"session_id":"live-1","request_id":"r3","command":" \\n\\t","description":"Whitespace command","choices":["once","deny"]}},
          {"id":"srq-private-command","method":"approval","params":{"session_id":"live-1","request_id":"r4","command":"\\uDB40\\uDC41","choices":["once","deny"]}}
        ]
        """
        let (conversation, _, _) = liveConversation(openRequests: requests)
        #expect(conversation.status == .live)
        let offers = Dictionary(uniqueKeysWithValues: conversation.presentedApprovals().map { ($0.offer.rpcRequestID, $0.offer) })
        #expect(offers.count == 4)
        guard let invisible = offers["srq-invisible-command"],
              let descriptionOnly = offers["srq-description-only"],
              let whitespace = offers["srq-whitespace-command"],
              let privateCommand = offers["srq-private-command"]
        else {
            Issue.record("Expected all four approvals to be actionable")
            return
        }
        #expect(invisible.hasCommand)
        #expect(invisible.title == "\\u{200B}")
        #expect(invisible.detail == "visible description")
        #expect(!descriptionOnly.hasCommand)
        #expect(descriptionOnly.title == "Description only")
        #expect(descriptionOnly.detail.isEmpty)
        #expect(!whitespace.hasCommand)
        #expect(whitespace.title == "Whitespace command")
        #expect(privateCommand.hasCommand)
        #expect(privateCommand.title == "\\u{E0041}")
    }

    @Test func needsRetrySendsNothingAutomaticallyBeforeManualRetry() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        let malformedEffects = transport.deliver("not json", to: &conversation, on: socket)
        #expect(malformedEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        let errorResponse = #"{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"synthetic"}}"#
        #expect(transport.deliver(errorResponse, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(conversation.presentedApprovals().isEmpty)

        let gap = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":5}}"#
        #expect(transport.deliver(gap, to: &conversation, on: socket).isEmpty)
        #expect(transport.deliver("not json", to: &conversation, on: socket).isEmpty)
        let conflict = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo changed","choices":["once"]}}"#
        #expect(transport.deliver(conflict, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(conversation.presentedApprovals().isEmpty)

        let retryEffects = conversation.retry()
        transport.record(retryEffects)
        #expect(retryEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
    }

    @Test func sameEpochReconnectBeforeFirstBaselineKeepsResolvedIDs() {
        let requestJSON = #"[{"id":"srq-res","method":"approval","params":{"session_id":"live-1","request_id":"r-res","command":"echo resolved","choices":["once","deny"]}}]"#
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let cancel = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":1,"payload":{"id":"srq-res","method":"approval","reason":"interrupted"}}}"#
        #expect(transport.deliver(cancel, to: &conversation, on: socket).isEmpty)

        conversation.socketClosed(socket)
        let socket2 = conversation.openSocket()
        let ready2 = transport.deliver(ready, to: &conversation, on: socket2)
        #expect(ready2 == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket2)])
        let baseline = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        guard case .fetchTranscript(let transcriptRequest) = transport.deliver(baseline, to: &conversation, on: socket2).first else {
            Issue.record("Expected transcript request")
            return
        }
        let transcription = conversation.receiveTranscript([], for: transcriptRequest)
        transport.record(transcription)
        #expect(transcription == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket2)])
        let resurrect = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requestJSON + #"}}"#
        let reject = transport.deliver(resurrect, to: &conversation, on: socket2)
        #expect(reject == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket2)])
        #expect(conversation.presentedApprovals().isEmpty)
    }

    @Test func commandComposedAndDecomposedBytesAreDistinct() {
        let composedRequest = #"[{"id":"srq-cmd","method":"approval","params":{"session_id":"live-1","request_id":"r-cmd","command":"echo caf\u00e9","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: composedRequest)
        guard let composedToken = conversation.presentedApprovals().first?.token else {
            Issue.record("Expected composed command offer")
            return
        }
        let decomposedLive = #"{"jsonrpc":"2.0","id":"srq-cmd","method":"approval","params":{"session_id":"live-1","request_id":"r-cmd","command":"echo cafe\u0301","choices":["once","deny"]}}"#
        let conflict = transport.deliver(decomposedLive, to: &conversation, on: socket)
        #expect(conflict == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.presentedApprovals().isEmpty)
        let authoritative = #"[{"id":"srq-cmd","method":"approval","params":{"session_id":"live-1","request_id":"r-cmd","command":"echo cafe\u0301","choices":["once","deny"]}}]"#
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + authoritative + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        guard let fresh = conversation.presentedApprovals().first else {
            Issue.record("Expected fresh token after decomposed authoritative read")
            return
        }
        #expect(Array(fresh.offer.title.utf8) == Array("echo cafe\u{0301}".utf8))
        #expect(Array(fresh.offer.title.utf8) != Array("echo caf\u{00E9}".utf8))
        #expect(fresh.token.presentationGeneration > composedToken.presentationGeneration)
    }

    @Test func invalidSessionIDNeverLeavesIdle() {
        var conversation = GatewayConversation(session: session, sessionID: "bad id")
        #expect(conversation.status == .idle)
        let socket = conversation.openSocket()
        #expect(conversation.status == .idle)
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(conversation.receive(ready, on: socket).isEmpty)
        #expect(conversation.status == .idle)
        #expect(conversation.retry().isEmpty)
        #expect(conversation.status == .idle)
        #expect(conversation.receive("not json", on: socket).isEmpty)
        #expect(conversation.status == .idle)
    }

    @Test func businessRequestIDMustBePrintableASCIIOrRequestIsDesktopOnly() {
        let maxID = String(repeating: "r", count: 256)
        let tooLongID = String(repeating: "r", count: 257)
        let requests = """
        [
          {"id":"srq-space","method":"approval","params":{"session_id":"live-1","request_id":"bad id","command":"echo one","choices":["once","deny"]}},
          {"id":"srq-unicode","method":"approval","params":{"session_id":"live-1","request_id":"caf\\u00e9","command":"echo two","choices":["once","deny"]}},
          {"id":"srq-long","method":"approval","params":{"session_id":"live-1","request_id":"\(tooLongID)","command":"echo three","choices":["once","deny"]}},
          {"id":"srq-valid","method":"approval","params":{"session_id":"live-1","request_id":"\(maxID)","command":"echo valid","choices":["once","deny"]}}
        ]
        """
        let (conversation, _, _) = liveConversation(openRequests: requests)
        #expect(conversation.status == .live)
        #expect(conversation.desktopOnlyRequests.map(\.id).sorted() == ["srq-long", "srq-space", "srq-unicode"])
        #expect(conversation.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-valid"])
    }

    @Test func readRejectsInvalidIdentifiersInEpochEventsAndOpenRequests() {
        let badResults = [
            #"{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"bad epoch","open_requests":[]}"#,
            #"{"events":[{"type":"status.update","session_id":"bad id","seq":2}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"bad id"}}],"latest_seq":2,"truncated":false,"count":1,"epoch":"epoch-a","open_requests":[]}"#,
            #"{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[{"id":"bad id","method":"clarify","params":{"session_id":"live-1"}}]}"#,
            #"{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[{"id":"srq-1","method":"clarify","params":{"session_id":"bad id"}}]}"#
        ]
        for (index, result) in badResults.enumerated() {
            var (conversation, socket, transport) = awaitingCoveringRead(latestSeq: 1)
            let response = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\(result)}"
            let effects = transport.deliver(response, to: &conversation, on: socket)
            #expect(effects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)], "case \(index)")
            #expect(conversation.status == .recovering, "case \(index)")
            #expect(conversation.presentedApprovals().isEmpty, "case \(index)")
        }
    }

    @Test func needsRetryRecordsNoObservationsForUniqueRequests() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let errorResponse = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"synthetic"}}"#
        #expect(transport.deliver(errorResponse, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        let before = String(reflecting: conversation)
        for index in 1...200 {
            let request = "{\"jsonrpc\":\"2.0\",\"id\":\"srq-retry-\(index)\",\"method\":\"clarify\",\"params\":{\"session_id\":\"live-1\",\"questions\":[]}}"
            #expect(transport.deliver(request, to: &conversation, on: socket).isEmpty)
        }
        #expect(conversation.status == .needsRetry)
        #expect(String(reflecting: conversation) == before)
        #expect(!String(reflecting: conversation).contains("srq-retry-1"))
    }

    @Test func overflowSocketChangeAndBurnDropHoldObservations() {
        var (conversation, socket, transport) = awaitingCoveringRead(latestSeq: 1)
        var lastEffects: [GatewayEffect] = []
        for index in 1...1025 {
            let request = "{\"jsonrpc\":\"2.0\",\"id\":\"srq-overflow-\(index)\",\"method\":\"clarify\",\"params\":{\"session_id\":\"live-1\",\"questions\":[]}}"
            lastEffects = transport.deliver(request, to: &conversation, on: socket)
        }
        #expect(lastEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(!String(reflecting: conversation).contains("srq-overflow-1"))

        var (changed, changedSocket, changedTransport) = awaitingCoveringRead(latestSeq: 1)
        let held = #"{"jsonrpc":"2.0","id":"srq-held-socket","method":"clarify","params":{"session_id":"live-1","questions":[]}}"#
        #expect(changedTransport.deliver(held, to: &changed, on: changedSocket).isEmpty)
        _ = changed.openSocket()
        #expect(!String(reflecting: changed).contains("srq-held-socket"))

        var (burned, burnedSocket, burnedTransport) = awaitingCoveringRead(latestSeq: 1)
        #expect(burnedTransport.deliver(held, to: &burned, on: burnedSocket).isEmpty)
        let secondReady = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(burnedTransport.deliver(secondReady, to: &burned, on: burnedSocket).isEmpty)
        #expect(burned.status == .needsNewSocket)
        #expect(!String(reflecting: burned).contains("srq-held-socket"))
    }

    @Test func farAheadHeldEventIsCoveredByNextReadWithoutLooping() {
        var (conversation, socket, transport) = liveConversation(openRequests: #"[]"#)
        let farAhead = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1000}}"#
        let firstRead = transport.deliver(farAhead, to: &conversation, on: socket)
        #expect(firstRead == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        let response = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(response, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
    }

    @Test func malformedFirstFrameGoesToNeedsNewSocket() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let socket = conversation.openSocket()
        #expect(conversation.receive("not json", on: socket).isEmpty)
        #expect(conversation.status == .needsNewSocket)

        var missingEpoch = GatewayConversation(session: session, sessionID: "live-1")
        let secondSocket = missingEpoch.openSocket()
        let readyWithoutEpoch = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{}}}"#
        #expect(missingEpoch.receive(readyWithoutEpoch, on: secondSocket).isEmpty)
        #expect(missingEpoch.status == .needsNewSocket)
    }

    @Test func resolvedBoundAllowsElevenHundredResolvedIDsAndSameEpochReconnect() {
        var (conversation, socket, transport) = liveConversation(openRequests: #"[]"#)
        for index in 1...1_100 {
            let cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"request.cancel\",\"session_id\":\"live-1\",\"seq\":\(index + 1),\"payload\":{\"id\":\"srq-resolved-\(index)\"}}}"
            #expect(transport.deliver(cancel, to: &conversation, on: socket).isEmpty)
        }
        #expect(conversation.status == .live)
        conversation.socketClosed(socket)
        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readyEffects = transport.deliver(ready, to: &conversation, on: newSocket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1101}}"#, on: newSocket)])
        let openNew = #"[{"id":"srq-new","method":"approval","params":{"session_id":"live-1","request_id":"r-new","command":"echo new","choices":["once","deny"]}}]"#
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1101,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + openNew + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: newSocket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-new"])
    }

    @Test func resolvedBoundTerminalNeedsNewConversationAndIgnoresNewSocketOrRetry() {
        var (conversation, socket, transport) = liveConversation(
            openRequests: #"[]"#,
            maximumResolvedRequests: 2
        )
        for index in 1...2 {
            let cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"request.cancel\",\"session_id\":\"live-1\",\"seq\":\(index + 1),\"payload\":{\"id\":\"srq-r-\(index)\"}}}"
            #expect(transport.deliver(cancel, to: &conversation, on: socket).isEmpty)
        }
        #expect(conversation.status == .live)
        let third = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":4,"payload":{"id":"srq-r-3"}}}"#
        #expect(transport.deliver(third, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsNewConversation)
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.retry().isEmpty)
        #expect(conversation.status == .needsNewConversation)
        let newSocket = conversation.openSocket()
        #expect(conversation.status == .needsNewConversation)
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(conversation.receive(ready, on: newSocket).isEmpty)
        #expect(conversation.status == .needsNewConversation)
    }

    @Test func openBoundExceededLeavesStateThatRecoversOnReconnect() {
        let two = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}},{"id":"srq-2","method":"approval","params":{"session_id":"live-1","request_id":"r2","command":"echo two","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(
            openRequests: two,
            maximumOpenRequests: 2
        )
        #expect(conversation.presentedApprovals().count == 2)
        let third = #"{"jsonrpc":"2.0","id":"srq-3","method":"approval","params":{"session_id":"live-1","request_id":"r3","command":"echo three","choices":["once","deny"]}}"#
        #expect(transport.deliver(third, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsNewSocket)
        let newSocket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        let readyEffects = transport.deliver(ready, to: &conversation, on: newSocket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: newSocket)])
        let one = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        let cover = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + one + #"}}"#
        #expect(transport.deliver(cover, to: &conversation, on: newSocket).isEmpty)
        #expect(conversation.status == .live)
        #expect(conversation.presentedApprovals().map(\.offer.rpcRequestID) == ["srq-1"])
    }

    @Test func gapHeldEventAfterReadDoesNotReturnAndOneFollowUpReachesLive() {
        var (conversation, oldSocket, transport) = liveConversation(openRequests: #"[]"#)
        conversation.socketClosed(oldSocket)
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(transport.deliver(ready, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        let farEvent = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":1000}}"#
        #expect(transport.deliver(farEvent, to: &conversation, on: socket).isEmpty)
        let readA = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        let followUp = transport.deliver(readA, to: &conversation, on: socket)
        #expect(followUp == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        let readB = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        #expect(transport.deliver(readB, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
    }

    @Test func heldRequestContentConflictWithReadForcesOneMoreReadAndSnapshotWins() {
        var (conversation, oldSocket, transport) = liveConversation(openRequests: #"[]"#)
        conversation.socketClosed(oldSocket)
        let socket = conversation.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        _ = transport.deliver(ready, to: &conversation, on: socket)
        let held = #"{"jsonrpc":"2.0","id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}"#
        #expect(transport.deliver(held, to: &conversation, on: socket).isEmpty)
        let snapshot = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo two","choices":["once","deny"]}}]"#
        let readA = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + snapshot + #"}}"#
        let followUp = transport.deliver(readA, to: &conversation, on: socket)
        #expect(followUp == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
        let readB = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + snapshot + #"}}"#
        #expect(transport.deliver(readB, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .live)
        let offered = conversation.presentedApprovals()
        #expect(offered.map(\.offer.rpcRequestID) == ["srq-1"])
        #expect(offered.first?.offer.title == "echo two")

        // Desktop-only entries compare by method only, not by changed payload.
        var (desktop, oldDesktopSocket, desktopTransport) = liveConversation(openRequests: #"[]"#)
        desktop.socketClosed(oldDesktopSocket)
        let desktopSocket = desktop.openSocket()
        _ = desktopTransport.deliver(ready, to: &desktop, on: desktopSocket)
        let heldClarify = #"{"jsonrpc":"2.0","id":"srq-c","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"One?"}]}}"#
        #expect(desktopTransport.deliver(heldClarify, to: &desktop, on: desktopSocket).isEmpty)
        let clarifySnapshot = #"[{"id":"srq-c","method":"clarify","params":{"session_id":"live-1","questions":[{"qid":"q1","question":"One?"}],"answers":{"q1":"yes"}}}]"#
        let desktopRead = #"{"jsonrpc":"2.0","id":3,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + clarifySnapshot + #"}}"#
        #expect(desktopTransport.deliver(desktopRead, to: &desktop, on: desktopSocket).isEmpty)
        #expect(desktop.status == .live)
        #expect(desktop.desktopOnlyRequests == [DesktopOnlyRequest(id: "srq-c", method: "clarify")])
    }

    @Test func needsRetryDiscardsEventsButCancelStillWithdrawsAndResolves() {
        let requests = #"[{"id":"srq-1","method":"approval","params":{"session_id":"live-1","request_id":"r1","command":"echo one","choices":["once","deny"]}}]"#
        var (conversation, socket, transport) = liveConversation(openRequests: requests)
        let malformedEffects = transport.deliver("not json", to: &conversation, on: socket)
        #expect(malformedEffects == [.send(#"{"jsonrpc":"2.0","id":3,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        let errorResponse = #"{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"synthetic"}}"#
        #expect(transport.deliver(errorResponse, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        let before = conversation
        let event = #"{"jsonrpc":"2.0","method":"event","params":{"type":"status.update","session_id":"live-1","seq":2}}"#
        #expect(transport.deliver(event, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        #expect(conversation == before)

        let cancel = #"{"jsonrpc":"2.0","method":"event","params":{"type":"request.cancel","session_id":"live-1","seq":2,"payload":{"id":"srq-1"}}}"#
        #expect(transport.deliver(cancel, to: &conversation, on: socket).isEmpty)
        #expect(conversation.status == .needsRetry)
        let retryEffects = conversation.retry()
        transport.record(retryEffects)
        #expect(retryEffects == [.send(#"{"jsonrpc":"2.0","id":4,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        let resurrect = #"{"jsonrpc":"2.0","id":4,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":"# + requests + #"}}"#
        #expect(transport.deliver(resurrect, to: &conversation, on: socket) == [.send(#"{"jsonrpc":"2.0","id":5,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.status == .recovering)
        #expect(conversation.presentedApprovals().isEmpty)
    }

    @Test func tracerReadyBaselineApprovalAllowOnceRecordsExactJSON() {
        var conversation = GatewayConversation(session: session, sessionID: "live-1")
        let transport = RecordingGatewayTransport()
        let socket = conversation.openSocket()

        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a","skin":{"id":"synthetic"}}}}"#
        let readyEffects = transport.deliver(ready, to: &conversation, on: socket)
        #expect(readyEffects == [.send(#"{"jsonrpc":"2.0","id":1,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#, on: socket)])

        let baseline = #"{"jsonrpc":"2.0","id":1,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[]}}"#
        let baselineEffects = transport.deliver(baseline, to: &conversation, on: socket)
        #expect(baselineEffects.count == 1)
        guard case .fetchTranscript(let transcriptRequest) = baselineEffects.first else {
            Issue.record("Expected transcript fetch after baseline response")
            return
        }

        let transcript = [
            ChatMessage(
                id: "m1",
                role: .assistant,
                text: "synthetic transcript",
                timestamp: Date(timeIntervalSince1970: 1)
            )
        ]
        let transcriptEffects = conversation.receiveTranscript(transcript, for: transcriptRequest)
        transport.record(transcriptEffects)
        #expect(transcriptEffects == [.send(#"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#, on: socket)])
        #expect(conversation.messages == transcript)

        let coveringRead = #"{"jsonrpc":"2.0","id":2,"result":{"events":[],"latest_seq":1,"truncated":false,"count":0,"epoch":"epoch-a","open_requests":[{"id":"srq-0123456789ab","method":"approval","params":{"session_id":"live-1","request_id":"req-1","command":"ls -la","description":"List files","choices":["once","session","always","deny"],"kind":"command"}}]}}"#
        let approvalEffects = transport.deliver(coveringRead, to: &conversation, on: socket)
        #expect(approvalEffects.isEmpty)
        #expect(conversation.status == .live)

        let presented = conversation.presentedApprovals()
        #expect(presented.count == 1)
        guard let token = presented.first?.token else {
            Issue.record("Expected presented approval token")
            return
        }
        #expect(presented.first?.offer.choices == [.allowOnce, .deny])
        #expect(presented.first?.offer.expiresAt == nil)

        let (decision, answerEffects) = conversation.decide(token: token, choice: .allowOnce, now: 10)
        transport.record(answerEffects)
        #expect(decision == .accepted(rpcRequestID: "srq-0123456789ab", choice: .allowOnce))
        #expect(answerEffects == [.send(#"{"jsonrpc":"2.0","id":"srq-0123456789ab","result":{"choice":"once"}}"#, on: socket)])
        #expect(transport.recorded == [
            #"{"jsonrpc":"2.0","id":1,"method":"session.events.since","params":{"session_id":"live-1","last_seen":0}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"session.events.since","params":{"session_id":"live-1","last_seen":1}}"#,
            #"{"jsonrpc":"2.0","id":"srq-0123456789ab","result":{"choice":"once"}}"#
        ])
        #expect(conversation.presentedApprovals().isEmpty)
        #expect(conversation.answeredApprovals.map(\.rpcRequestID).sorted() == ["srq-0123456789ab"])
    }
}
