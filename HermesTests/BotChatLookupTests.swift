import Foundation
import Testing
@testable import Hermes

struct BotChatLookupTests {
    private let bot = BotScope(origin: "Origin-A", profileID: "profile-a")

    private func ready(
        _ lookup: inout BotChatLookup,
        on socket: SocketID,
        transport: RecordingGatewayTransport,
        sessionAuthority: String? = nil
    ) {
        let authority = sessionAuthority.map { ",\"session_authority\":\($0)" } ?? ""
        let frame = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"gateway.ready\",\"payload\":{\"replay_epoch\":\"epoch-a\"\(authority)}}}"
        #expect(transport.deliver(frame, to: &lookup, on: socket).isEmpty)
    }

    private func lookingUp(
        profile: String = "profile-a"
    ) -> (BotChatLookup, SocketID, RecordingGatewayTransport) {
        var lookup = BotChatLookup(bot: BotScope(origin: "Origin-A", profileID: profile))
        let transport = RecordingGatewayTransport()
        let socket = lookup.openSocket()
        ready(&lookup, on: socket, transport: transport)
        let effects = lookup.open()
        transport.record(effects)
        return (lookup, socket, transport)
    }

    @Test func lookupReplyClassifiesExactTitleRows() {
        var (foundResolved, socket, transport) = lookingUp()
        let resolvedReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","resolved_id":"open-2","title":"Bot Chat","extra":true}]}}"#
        #expect(transport.deliver(resolvedReply, to: &foundResolved, on: socket).isEmpty)
        #expect(foundResolved.status == .found(BotChat(bot: bot, registryID: "registry-1", openID: "open-2")))

        var (foundBare, bareSocket, bareTransport) = lookingUp()
        let bareReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#
        #expect(bareTransport.deliver(bareReply, to: &foundBare, on: bareSocket).isEmpty)
        #expect(foundBare.status == .found(BotChat(bot: bot, registryID: "registry-1", openID: "registry-1")))

        var (empty, emptySocket, emptyTransport) = lookingUp()
        let emptyReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#
        #expect(emptyTransport.deliver(emptyReply, to: &empty, on: emptySocket).isEmpty)
        #expect(empty.status == .missing)

        var (noMatch, noMatchSocket, noMatchTransport) = lookingUp()
        let noMatchReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"s-1","title":"Bot Chat "},{"id":"s-2","title":"bot chat"}]}}"#
        #expect(noMatchTransport.deliver(noMatchReply, to: &noMatch, on: noMatchSocket).isEmpty)
        #expect(noMatch.status == .failed(.unsupportedServer))

        var (ambiguous, ambiguousSocket, ambiguousTransport) = lookingUp()
        let ambiguousReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"s-1","title":"Bot Chat"},{"id":"s-2","resolved_id":"s-2-open","title":"Bot Chat"}]}}"#
        #expect(ambiguousTransport.deliver(ambiguousReply, to: &ambiguous, on: ambiguousSocket).isEmpty)
        #expect(ambiguous.status == .failed(.ambiguous))
    }

    @Test func lookupMatchesRootTitleAndAcceptsNullableRowFields() {
        var (rootWins, rootSocket, rootTransport) = lookingUp()
        let rootReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","resolved_id":"open-2","title":"Bot Chat #2","root_title":"Bot Chat"}]}}"#
        #expect(rootTransport.deliver(rootReply, to: &rootWins, on: rootSocket).isEmpty)
        #expect(rootWins.status == .found(BotChat(bot: bot, registryID: "registry-1", openID: "open-2")))

        var (rootRejects, rejectSocket, rejectTransport) = lookingUp()
        let rejectReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"s-1","title":"Bot Chat","root_title":"Other"}]}}"#
        #expect(rejectTransport.deliver(rejectReply, to: &rootRejects, on: rejectSocket).isEmpty)
        #expect(rootRejects.status == .failed(.unsupportedServer))

        for (row, expectedID) in [
            (#"{"id":"registry-3","resolved_id":null,"title":"Bot Chat"}"#, "registry-3"),
            (#"{"id":"registry-4","title":null,"root_title":"Bot Chat"}"#, "registry-4"),
            (#"{"id":"registry-5","root_title":"Bot Chat"}"#, "registry-5"),
            (#"{"id":"registry-6","title":"Bot Chat","root_title":""}"#, "registry-6")
        ] {
            var (lookup, socket, transport) = lookingUp()
            let reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"sessions\":[\(row)]}}"
            #expect(transport.deliver(reply, to: &lookup, on: socket).isEmpty)
            #expect(lookup.status == .found(BotChat(bot: bot, registryID: expectedID, openID: expectedID)))
        }

        for row in [
            #"{"id":"s-1","title":7}"#,
            #"{"id":"s-1","title":"Bot Chat","root_title":7}"#,
            #"{"id":"s-1","title":"Other","root_title":[]}"#,
            #"{"id":"s-1","title":"Bot Chat","resolved_id":7}"#
        ] {
            var (lookup, socket, transport) = lookingUp()
            let reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"sessions\":[\(row)]}}"
            #expect(transport.deliver(reply, to: &lookup, on: socket).isEmpty)
            #expect(lookup.status == .failed(.unreadableReply))
        }
    }

    @Test func invalidProfilesFailWithoutSending() {
        for profile in ["", " profile-a", "profile-a ", "pro\nfile", "profile\u{7F}a"] {
            var (lookup, socket, transport) = lookingUp(profile: profile)
            _ = socket
            #expect(transport.recorded.isEmpty)
            #expect(lookup.status == .failed(.invalidBot))
            let tap = lookup.open()
            transport.record(tap)
            #expect(tap.isEmpty)
            #expect(transport.recorded.isEmpty)
        }
    }

    @Test func lookupRejectsMalformedRepliesAndIgnoresNoise() {
        var (errorLookup, errorSocket, errorTransport) = lookingUp()
        let errorReply = #"{"jsonrpc":"2.0","id":1,"error":{"code":5006,"message":"synthetic failure"}}"#
        #expect(errorTransport.deliver(errorReply, to: &errorLookup, on: errorSocket).isEmpty)
        #expect(errorLookup.status == .failed(.serverError))

        for reply in [
            #"{"jsonrpc":"2.0","id":1,"result":{"sessions":"nope"}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[7]}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"bad id","title":"Bot Chat"}]}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"s-1","resolved_id":"","title":"Bot Chat"}]}}"#
        ] {
            var (lookup, socket, transport) = lookingUp()
            #expect(transport.deliver(reply, to: &lookup, on: socket).isEmpty)
            #expect(lookup.status == .failed(.unreadableReply))
        }

        var (malformed, malformedSocket, malformedTransport) = lookingUp()
        #expect(malformedTransport.deliver("{broken", to: &malformed, on: malformedSocket).isEmpty)
        #expect(malformed.status == .failed(.unreadableReply))

        var (noisy, noisySocket, noisyTransport) = lookingUp()
        let serverRequest = #"{"jsonrpc":"2.0","id":"srv-1","method":"approval","params":{"session_id":"live-1"}}"#
        let event = #"{"jsonrpc":"2.0","method":"event","params":{"type":"session.event","session_id":"live-1","seq":1}}"#
        let unrelated = #"{"jsonrpc":"2.0","id":99,"result":{"sessions":[]}}"#
        #expect(noisyTransport.deliver(serverRequest, to: &noisy, on: noisySocket).isEmpty)
        #expect(noisyTransport.deliver(event, to: &noisy, on: noisySocket).isEmpty)
        #expect(noisyTransport.deliver(unrelated, to: &noisy, on: noisySocket).isEmpty)
        #expect(noisy.status == .lookingUp)
        #expect(noisyTransport.recorded.count == 1)
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#
        #expect(noisyTransport.deliver(reply, to: &noisy, on: noisySocket).isEmpty)
        #expect(noisy.status == .missing)

        var idle = BotChatLookup(bot: bot)
        let idleTransport = RecordingGatewayTransport()
        let idleSocket = idle.openSocket()
        ready(&idle, on: idleSocket, transport: idleTransport)
        #expect(idleTransport.deliver("{broken", to: &idle, on: idleSocket).isEmpty)
        #expect(idle.status == .idle)
    }

    @Test func createOnlyWorksFromMissingAndDoubleTapSendsOnce() {
        var (usingFound, foundSocket, foundTransport) = lookingUp()
        let foundReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#
        _ = foundTransport.deliver(foundReply, to: &usingFound, on: foundSocket)
        let foundStatus = usingFound.status
        #expect(usingFound.create().isEmpty)
        #expect(usingFound.status == foundStatus)
        #expect(foundTransport.recorded.count == 1)

        var (lookup, socket, transport) = lookingUp()
        let lookingStatus = lookup.status
        #expect(lookup.create().isEmpty)
        #expect(lookup.status == lookingStatus)
        #expect(transport.recorded.count == 1)

        let missingReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#
        _ = transport.deliver(missingReply, to: &lookup, on: socket)
        #expect(lookup.status == .missing)
        let createEffects = lookup.create()
        transport.record(createEffects)
        let expected = #"{"jsonrpc":"2.0","id":2,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(lookup.status == .creating)
        #expect(createEffects == [.send(expected, on: socket)])
        #expect(lookup.create().isEmpty)
        #expect(lookup.open().isEmpty)
        #expect(lookup.status == .creating)
        #expect(transport.recorded == [
            #"{"jsonrpc":"2.0","id":1,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#,
            expected
        ])
    }

    private func readyForCreate() -> (BotChatLookup, SocketID, RecordingGatewayTransport) {
        var (lookup, socket, transport) = lookingUp()
        let empty = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#
        _ = transport.deliver(empty, to: &lookup, on: socket)
        #expect(lookup.status == .missing)
        return (lookup, socket, transport)
    }

    private func atLegacyCreateSessionRequest() -> (BotChatLookup, SocketID, RecordingGatewayTransport) {
        var (lookup, socket, transport) = readyForCreate()
        transport.record(lookup.create())
        let empty2 = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#
        let effects = transport.deliver(empty2, to: &lookup, on: socket)
        #expect(effects.count == 1)
        return (lookup, socket, transport)
    }

    private func atLegacyTitleRequest() -> (BotChatLookup, SocketID, RecordingGatewayTransport) {
        var (lookup, socket, transport) = atLegacyCreateSessionRequest()
        let created = #"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-7","stored_session_id":"stored-ignored"}}"#
        _ = transport.deliver(created, to: &lookup, on: socket)
        return (lookup, socket, transport)
    }

    private func atLegacyConfirmingLookup() -> (BotChatLookup, SocketID, RecordingGatewayTransport) {
        var (lookup, socket, transport) = atLegacyTitleRequest()
        let titled = #"{"jsonrpc":"2.0","id":4,"result":{"pending":false,"title":"Bot Chat"}}"#
        _ = transport.deliver(titled, to: &lookup, on: socket)
        return (lookup, socket, transport)
    }

    @Test func legacyCreateSessionFailuresSendNoTitleRequest() {
        for (reply, expected) in [
            (#"{"jsonrpc":"2.0","id":3,"error":{"code":5007,"message":"synthetic"}}"#, BotChatLookupFailure.serverError),
            (#"{"jsonrpc":"2.0","id":3,"result":{}}"#, .unreadableReply),
            (#"{"jsonrpc":"2.0","id":3,"result":{"stored_session_id":"stored-ignored"}}"#, .unreadableReply),
            (#"{"jsonrpc":"2.0","id":3,"result":{"session_id":"bad id"}}"#, .unreadableReply),
            (#"{"jsonrpc":"2.0","id":3,"result":{"session_id":7}}"#, .unreadableReply),
            (#"{"jsonrpc":"2.0","id":3,"result":null}"#, .unreadableReply)
        ] {
            var (lookup, socket, transport) = atLegacyCreateSessionRequest()
            let effects = transport.deliver(reply, to: &lookup, on: socket)
            #expect(effects.isEmpty)
            #expect(lookup.status == .failed(expected))
            #expect(transport.recorded.count == 3)
            #expect(!transport.recorded.contains(where: { $0.contains("session.title") }))
        }
    }

    @Test func preLookupErrorsMalformedAndAmbiguousStopCreate() {
        for (reply, expected) in [
            (#"{"jsonrpc":"2.0","id":2,"error":{"code":5006,"message":"synthetic"}}"#, BotChatLookupFailure.serverError),
            (#"{"jsonrpc":"2.0","id":2,"result":{"sessions":"nope"}}"#, .unreadableReply),
            (#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[{"id":"s-1","title":"Bot Chat"},{"id":"s-2","title":"Bot Chat"}]}}"#, .ambiguous),
            ("{broken", .unreadableReply)
        ] {
            var (lookup, socket, transport) = readyForCreate()
            transport.record(lookup.create())
            let effects = transport.deliver(reply, to: &lookup, on: socket)
            #expect(effects.isEmpty)
            #expect(lookup.status == .failed(expected))
            #expect(transport.recorded.count == 2)
        }
    }

    @Test func confirmingLookupErrorsMalformedAndAmbiguousFail() {
        for (reply, expected) in [
            (#"{"jsonrpc":"2.0","id":5,"error":{"code":5006,"message":"synthetic"}}"#, BotChatLookupFailure.serverError),
            (#"{"jsonrpc":"2.0","id":5,"result":{"sessions":[7]}}"#, .unreadableReply),
            (#"{"jsonrpc":"2.0","id":5,"result":{"sessions":[{"id":"s-1","title":"Bot Chat"},{"id":"s-2","title":"Bot Chat"}]}}"#, .ambiguous),
            ("{broken", .unreadableReply)
        ] {
            var (lookup, socket, transport) = atLegacyConfirmingLookup()
            let effects = transport.deliver(reply, to: &lookup, on: socket)
            #expect(effects.isEmpty)
            #expect(lookup.status == .failed(expected))
            #expect(transport.recorded.count == 5)
        }
    }

    @Test func malformedFrameDuringCreateStepFailsUnreadable() {
        var (lookup, socket, transport) = atLegacyCreateSessionRequest()
        let effects = transport.deliver("{broken", to: &lookup, on: socket)
        #expect(effects.isEmpty)
        #expect(lookup.status == .failed(.unreadableReply))
        #expect(transport.recorded.count == 3)
    }

    @Test func socketCloseDuringCreateTitleAndConfirmingStepsFailsConnectionLost() {
        let stages: [(BotChatLookup, SocketID, RecordingGatewayTransport, String)] = [
            {
                let (lookup, socket, transport) = atLegacyCreateSessionRequest()
                return (lookup, socket, transport, #"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-7","stored_session_id":"stored-ignored"}}"#)
            }(),
            {
                let (lookup, socket, transport) = atLegacyTitleRequest()
                return (lookup, socket, transport, #"{"jsonrpc":"2.0","id":4,"result":{"pending":false,"title":"Bot Chat"}}"#)
            }(),
            {
                let (lookup, socket, transport) = atLegacyConfirmingLookup()
                return (lookup, socket, transport, #"{"jsonrpc":"2.0","id":5,"result":{"sessions":[{"id":"registry-9","title":"Bot Chat"}]}}"#)
            }()
        ]
        for (initial, socket, transport, lateReply) in stages {
            var lookup = initial
            let before = transport.recorded.count
            lookup.socketClosed(socket)
            #expect(lookup.status == .failed(.connectionLost))
            #expect(lookup.receive(lateReply, on: socket).isEmpty)
            #expect(transport.recorded.count == before)
            let newSocket = lookup.openSocket()
            ready(&lookup, on: newSocket, transport: transport)
            #expect(lookup.status == .failed(.connectionLost))
        }
    }

    @Test func repeatedReadyWhileOutstandingDoesNotDisruptRequest() {
        var (lookup, socket, transport) = lookingUp()
        let readyAgain = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-b"}}}"#
        #expect(transport.deliver(readyAgain, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .lookingUp)
        #expect(transport.recorded.count == 1)
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#
        #expect(transport.deliver(reply, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .found(BotChat(bot: bot, registryID: "registry-1", openID: "registry-1")))
        #expect(transport.recorded.count == 1)
    }

    @Test func repeatedReadyDuringCreateStepDoesNotDisruptRequest() {
        var (lookup, socket, transport) = authorityLookup()
        transport.record(lookup.open())
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
        transport.record(lookup.create())
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
        #expect(lookup.status == .creating)
        #expect(transport.recorded.count == 3)
        let readyAgain = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-b"}}}"#
        #expect(transport.deliver(readyAgain, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .creating)
        #expect(transport.recorded.count == 3)
        let created = #"{"jsonrpc":"2.0","id":3,"result":{}}"#
        let effects = transport.deliver(created, to: &lookup, on: socket)
        let expectedConfirm = #"{"jsonrpc":"2.0","id":4,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(effects == [.send(expectedConfirm, on: socket)])
        #expect(lookup.status == .creating)
    }

    @Test func createStopsWhenFreshLookupFindsChat() {
        var (lookup, socket, transport) = readyForCreate()
        let first = lookup.create()
        transport.record(first)
        let second = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[{"id":"registry-1","resolved_id":"open-2","title":"Bot Chat"}]}}"#
        #expect(transport.deliver(second, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .found(BotChat(bot: bot, registryID: "registry-1", openID: "open-2")))
        #expect(transport.recorded.count == 2)
    }

    @Test func createCreatesTitlesAndConfirmsFromConfirmingRow() {
        var (lookup, socket, transport) = readyForCreate()
        let list2 = lookup.create()
        transport.record(list2)
        #expect(lookup.status == .creating)
        let expectedList2 = #"{"jsonrpc":"2.0","id":2,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(list2 == [.send(expectedList2, on: socket)])

        let empty2 = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#
        let createEffects = transport.deliver(empty2, to: &lookup, on: socket)
        let expectedCreate = #"{"jsonrpc":"2.0","id":3,"method":"session.create","params":{"profile":"profile-a","hidden":true,"follow_profile_config":true}}"#
        #expect(createEffects == [.send(expectedCreate, on: socket)])

        let created = #"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-7","stored_session_id":"stored-ignored"}}"#
        let titleEffects = transport.deliver(created, to: &lookup, on: socket)
        let expectedTitle = #"{"jsonrpc":"2.0","id":4,"method":"session.title","params":{"session_id":"runtime-7","title":"Bot Chat"}}"#
        #expect(titleEffects == [.send(expectedTitle, on: socket)])

        let titled = #"{"jsonrpc":"2.0","id":4,"result":{"pending":false,"title":"Bot Chat"}}"#
        let confirmEffects = transport.deliver(titled, to: &lookup, on: socket)
        let expectedConfirm = #"{"jsonrpc":"2.0","id":5,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(confirmEffects == [.send(expectedConfirm, on: socket)])

        let confirmed = #"{"jsonrpc":"2.0","id":5,"result":{"sessions":[{"id":"registry-9","resolved_id":"open-10","title":"Bot Chat"}]}}"#
        #expect(transport.deliver(confirmed, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .found(BotChat(bot: bot, registryID: "registry-9", openID: "open-10")))
        #expect(transport.recorded == [
            #"{"jsonrpc":"2.0","id":1,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#,
            expectedList2,
            expectedCreate,
            expectedTitle,
            expectedConfirm
        ])
        #expect(transport.recorded.allSatisfy { !$0.contains("prompt.submit") && !$0.contains("stored-ignored") })
    }

    @Test func createTitleConflictUsesConfirmingLookupOrReportsTitleUnavailable() {
        var (won, wonSocket, wonTransport) = readyForCreate()
        wonTransport.record(won.create())
        _ = wonTransport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &won, on: wonSocket)
        _ = wonTransport.deliver(#"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-7","stored_session_id":"stored-ignored"}}"#, to: &won, on: wonSocket)
        let conflict = #"{"jsonrpc":"2.0","id":4,"error":{"code":4022,"message":"title already held"}}"#
        let conflictEffects = wonTransport.deliver(conflict, to: &won, on: wonSocket)
        let expectedConfirm = #"{"jsonrpc":"2.0","id":5,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(conflictEffects == [.send(expectedConfirm, on: wonSocket)])
        let wonReply = #"{"jsonrpc":"2.0","id":5,"result":{"sessions":[{"id":"registry-other","title":"Bot Chat"}]}}"#
        #expect(wonTransport.deliver(wonReply, to: &won, on: wonSocket).isEmpty)
        #expect(won.status == .found(BotChat(bot: bot, registryID: "registry-other", openID: "registry-other")))

        var (lost, lostSocket, lostTransport) = readyForCreate()
        lostTransport.record(lost.create())
        _ = lostTransport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lost, on: lostSocket)
        _ = lostTransport.deliver(#"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-8","stored_session_id":"stored-ignored"}}"#, to: &lost, on: lostSocket)
        _ = lostTransport.deliver(#"{"jsonrpc":"2.0","id":4,"error":{"code":4022,"message":"title already held"}}"#, to: &lost, on: lostSocket)
        let emptyConfirm = #"{"jsonrpc":"2.0","id":5,"result":{"sessions":[]}}"#
        #expect(lostTransport.deliver(emptyConfirm, to: &lost, on: lostSocket).isEmpty)
        #expect(lost.status == .failed(.titleUnavailable))
        #expect(lostTransport.recorded.count == 5)
    }

    @Test func createRejectsBadTitleRepliesAndUnconfirmedRows() {
        for titleReply in [
            #"{"jsonrpc":"2.0","id":4,"result":{"pending":false}}"#,
            #"{"jsonrpc":"2.0","id":4,"error":{"code":5007,"message":"synthetic"}}"#,
            #"{"jsonrpc":"2.0","id":4,"result":{"pending":true,"title":"Bot Chat"}}"#,
            #"{"jsonrpc":"2.0","id":4,"result":{"pending":false,"title":"Other"}}"#,
            #"{"jsonrpc":"2.0","id":4,"result":{"pending":0,"title":"Bot Chat"}}"#
        ] {
            var (lookup, socket, transport) = readyForCreate()
            transport.record(lookup.create())
            _ = transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
            _ = transport.deliver(#"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-7","stored_session_id":"stored-ignored"}}"#, to: &lookup, on: socket)
            let effects = transport.deliver(titleReply, to: &lookup, on: socket)
            #expect(effects.isEmpty)
            #expect(lookup.status == .failed(.unconfirmed))
            #expect(transport.recorded.count == 4)
        }

        var (lookup, socket, transport) = readyForCreate()
        transport.record(lookup.create())
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-7","stored_session_id":"stored-ignored"}}"#, to: &lookup, on: socket)
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":4,"result":{"pending":false,"title":"Bot Chat"}}"#, to: &lookup, on: socket)
        let confirmEmpty = #"{"jsonrpc":"2.0","id":5,"result":{"sessions":[]}}"#
        #expect(transport.deliver(confirmEmpty, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .failed(.unconfirmed))
        #expect(transport.recorded.count == 5)
    }

    @Test func failuresDoNotRetryAndUserTapStartsFreshLookup() {
        var (failed, socket, transport) = lookingUp()
        let errorReply = #"{"jsonrpc":"2.0","id":1,"error":{"code":5006,"message":"synthetic failure"}}"#
        _ = transport.deliver(errorReply, to: &failed, on: socket)
        #expect(failed.status == .failed(.serverError))
        #expect(transport.recorded.count == 1)
        #expect(failed.receive(#"{"jsonrpc":"2.0","method":"event","params":{"type":"other"}}"#, on: socket).isEmpty)
        #expect(transport.recorded.count == 1)
        let retry = failed.open()
        transport.record(retry)
        let expected = #"{"jsonrpc":"2.0","id":2,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(retry == [.send(expected, on: socket)])
        #expect(failed.status == .lookingUp)
        #expect(failed.open().isEmpty)
        #expect(transport.recorded == [
            #"{"jsonrpc":"2.0","id":1,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#,
            expected
        ])
    }

    @Test func socketCloseAndReconnectRules() {
        var (lookup, socket, transport) = lookingUp()
        lookup.socketClosed(socket)
        #expect(lookup.status == .failed(.connectionLost))
        let newSocket = lookup.openSocket()
        #expect(newSocket != socket)
        ready(&lookup, on: newSocket, transport: transport)
        let lateReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#
        #expect(lookup.receive(lateReply, on: socket).isEmpty)
        #expect(lookup.status == .failed(.connectionLost))
        #expect(transport.recorded.count == 1)

        var (found, foundSocket, foundTransport) = lookingUp()
        _ = foundTransport.deliver(#"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#, to: &found, on: foundSocket)
        let foundChat = BotChat(bot: bot, registryID: "registry-1", openID: "registry-1")
        #expect(found.status == .found(foundChat))
        let foundNewSocket = found.openSocket()
        #expect(foundNewSocket != foundSocket)
        #expect(found.status == .found(foundChat))
        found.socketClosed(foundNewSocket)
        #expect(found.status == .found(foundChat))

        var (missing, missingSocket, missingTransport) = readyForCreate()
        let missingNewSocket = missing.openSocket()
        #expect(missingNewSocket != missingSocket)
        #expect(missing.status == .idle)
        #expect(missingTransport.recorded.count == 1)
        ready(&missing, on: missingNewSocket, transport: missingTransport)
        let createBeforeReadyLookup = missing.open()
        #expect(createBeforeReadyLookup.count == 1)

        var (createClosed, createSocket, createTransport) = readyForCreate()
        _ = createClosed.create()
        createClosed.socketClosed(createSocket)
        #expect(createClosed.status == .failed(.connectionLost))
        let createNewSocket = createClosed.openSocket()
        ready(&createClosed, on: createNewSocket, transport: createTransport)
        let oldCreateReply = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#
        #expect(createClosed.receive(oldCreateReply, on: createSocket).isEmpty)
        #expect(createClosed.status == .failed(.connectionLost))
    }

    @Test func openSocketTransitionsFromActiveMissingFoundAndFailedStatuses() {
        var (looking, lookingSocket, _) = lookingUp()
        #expect(looking.openSocket() != lookingSocket)
        #expect(looking.status == .failed(.connectionLost))
        let failedSocket = looking.openSocket()
        #expect(looking.status == .failed(.connectionLost))
        _ = failedSocket

        var (creating, createSocket, createTransport) = readyForCreate()
        createTransport.record(creating.create())
        #expect(creating.openSocket() != createSocket)
        #expect(creating.status == .failed(.connectionLost))

        var (missing, missingSocket, _) = readyForCreate()
        #expect(missing.openSocket() != missingSocket)
        #expect(missing.status == .idle)

        var (found, foundSocket, foundTransport) = lookingUp()
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#
        _ = foundTransport.deliver(reply, to: &found, on: foundSocket)
        let foundChat = BotChat(bot: bot, registryID: "registry-1", openID: "registry-1")
        #expect(found.status == .found(foundChat))
        #expect(found.openSocket() != foundSocket)
        #expect(found.status == .found(foundChat))
    }

    @Test func openBeforeReadyFailsConnectionLost() {
        var (lookup, socket, transport) = readyForCreate()
        let secondSocket = lookup.openSocket()
        #expect(secondSocket != socket)
        #expect(lookup.status == .idle)
        let beforeReady = lookup.open()
        #expect(beforeReady.isEmpty)
        #expect(lookup.status == .failed(.connectionLost))
        #expect(transport.recorded.count == 1)
    }

    @Test func createBeforeReadyFailsConnectionLostAndSendsNothing() {
        var (lookup, socket, transport) = readyForCreate()
        lookup.socketClosed(socket)
        #expect(lookup.status == .missing)
        let effects = lookup.create()
        transport.record(effects)
        #expect(effects.isEmpty)
        #expect(lookup.status == .failed(.connectionLost))
        #expect(transport.recorded.count == 1)
    }

    @Test func logOutIsTerminal() {
        var (lookup, socket, transport) = readyForCreate()
        transport.record(lookup.create())
        lookup.logOut()
        #expect(lookup.status == .idle)
        let reply = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#
        #expect(lookup.receive(reply, on: socket).isEmpty)
        #expect(transport.recorded.count == 2)
        #expect(lookup.open().isEmpty)
        #expect(lookup.create().isEmpty)
        #expect(lookup.openSocket() == SocketID(generation: 1))
        lookup.socketClosed(socket)
        #expect(lookup.status == .idle)
        #expect(transport.recorded.count == 2)
    }

    private func authorityLookup() -> (BotChatLookup, SocketID, RecordingGatewayTransport) {
        var lookup = BotChatLookup(bot: bot)
        let transport = RecordingGatewayTransport()
        let socket = lookup.openSocket()
        ready(&lookup, on: socket, transport: transport, sessionAuthority: "true")
        return (lookup, socket, transport)
    }

    @Test func authorityCreateFlowSkipsTitleAndConfirmsFromRow() {
        var (lookup, socket, transport) = authorityLookup()
        let list1 = lookup.open()
        transport.record(list1)
        let empty1 = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#
        _ = transport.deliver(empty1, to: &lookup, on: socket)
        #expect(lookup.status == .missing)
        let list2 = lookup.create()
        transport.record(list2)
        let empty2 = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#
        let createEffects = transport.deliver(empty2, to: &lookup, on: socket)
        let expectedCreate = #"{"jsonrpc":"2.0","id":3,"method":"session.create","params":{"profile":"profile-a","title":"Bot Chat","source":"gui","hidden":true,"follow_profile_config":true}}"#
        #expect(createEffects == [.send(expectedCreate, on: socket)])
        let created = #"{"jsonrpc":"2.0","id":3,"result":{"anything":true}}"#
        let confirmEffects = transport.deliver(created, to: &lookup, on: socket)
        let expectedConfirm = #"{"jsonrpc":"2.0","id":4,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(confirmEffects == [.send(expectedConfirm, on: socket)])
        let confirmed = #"{"jsonrpc":"2.0","id":4,"result":{"sessions":[{"id":"registry-9","resolved_id":"open-10","title":"Bot Chat #2","root_title":"Bot Chat"}]}}"#
        #expect(transport.deliver(confirmed, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .found(BotChat(bot: bot, registryID: "registry-9", openID: "open-10")))
        #expect(transport.recorded == [
            #"{"jsonrpc":"2.0","id":1,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#,
            expectedCreate,
            expectedConfirm
        ])
        #expect(!transport.recorded.contains(where: { $0.contains("session.title") }))
    }

    @Test func authorityCreateErrorsAndEmptyConfirmation() {
        for (createReply, expected) in [
            (#"{"jsonrpc":"2.0","id":3,"error":{"code":5007,"message":"synthetic"}}"#, BotChatLookupFailure.serverError),
            (#"{"jsonrpc":"2.0","id":3,"result":[]}"#, .unreadableReply)
        ] {
            var (lookup, socket, transport) = authorityLookup()
            transport.record(lookup.open())
            _ = transport.deliver(#"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
            transport.record(lookup.create())
            _ = transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
            let effects = transport.deliver(createReply, to: &lookup, on: socket)
            #expect(effects.isEmpty)
            #expect(lookup.status == .failed(expected))
            #expect(transport.recorded.count == 3)
        }

        var (lookup, socket, transport) = authorityLookup()
        transport.record(lookup.open())
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
        transport.record(lookup.create())
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":3,"result":{}}"#, to: &lookup, on: socket)
        let emptyConfirm = #"{"jsonrpc":"2.0","id":4,"result":{"sessions":[]}}"#
        #expect(transport.deliver(emptyConfirm, to: &lookup, on: socket).isEmpty)
        #expect(lookup.status == .failed(.unconfirmed))
        #expect(transport.recorded.count == 4)
    }

    @Test func authorityFlagResetsOnNewSocketAndAbsentOrFalseStaysLegacy() {
        for authority in [nil, "null", "false"] {
            var lookup = BotChatLookup(bot: bot)
            let transport = RecordingGatewayTransport()
            let socket = lookup.openSocket()
            ready(&lookup, on: socket, transport: transport, sessionAuthority: authority)
            transport.record(lookup.open())
            _ = transport.deliver(#"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
            transport.record(lookup.create())
            let effects = transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lookup, on: socket)
            let expectedCreate = #"{"jsonrpc":"2.0","id":3,"method":"session.create","params":{"profile":"profile-a","hidden":true,"follow_profile_config":true}}"#
            #expect(effects == [.send(expectedCreate, on: socket)])
        }

        var (lookup, socket, transport) = authorityLookup()
        transport.record(lookup.open())
        lookup.socketClosed(socket)
        let secondSocket = lookup.openSocket()
        ready(&lookup, on: secondSocket, transport: transport)
        transport.record(lookup.open())
        _ = transport.deliver(#"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#, to: &lookup, on: secondSocket)
        transport.record(lookup.create())
        let effects = transport.deliver(#"{"jsonrpc":"2.0","id":3,"result":{"sessions":[]}}"#, to: &lookup, on: secondSocket)
        let expectedCreate = #"{"jsonrpc":"2.0","id":4,"method":"session.create","params":{"profile":"profile-a","hidden":true,"follow_profile_config":true}}"#
        #expect(effects == [.send(expectedCreate, on: secondSocket)])
    }

    @Test func readyWithNonBooleanSessionAuthorityIsRejected() {
        for value in ["1", "\"true\"", "{}", "[]"] {
            var lookup = BotChatLookup(bot: bot)
            let transport = RecordingGatewayTransport()
            let socket = lookup.openSocket()
            let frame = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"gateway.ready\",\"payload\":{\"replay_epoch\":\"epoch-a\",\"session_authority\":\(value)}}}"
            #expect(lookup.receive(frame, on: socket).isEmpty)
            #expect(lookup.open().isEmpty)
            #expect(lookup.status == .failed(.connectionLost))
            #expect(transport.recorded.isEmpty)
        }
    }

    @Test func openSendsLookupOnlyAfterReady() {
        var lookup = BotChatLookup(bot: bot)
        let transport = RecordingGatewayTransport()
        let socket = lookup.openSocket()
        #expect(lookup.status == .idle)

        let beforeReady = lookup.open()
        transport.record(beforeReady)
        #expect(beforeReady.isEmpty)
        #expect(lookup.status == .failed(.connectionLost))
        #expect(transport.recorded.isEmpty)

        ready(&lookup, on: socket, transport: transport)
        let effects = lookup.open()
        transport.record(effects)
        let expected = #"{"jsonrpc":"2.0","id":1,"method":"session.list","params":{"profile":"profile-a","title":"Bot Chat","limit":200,"include_hidden":true}}"#
        #expect(lookup.status == .lookingUp)
        #expect(effects == [.send(expected, on: socket)])
        #expect(transport.recorded == [expected])
    }
}
