import Foundation
import Testing
@testable import Hermes

struct LiveSessionTests {
    @MainActor
    private func seeded(
        credentials: StoredCredentials = LiveTestData.credentials(),
        store: FakeCredentialStore? = nil,
        http: FakeHTTP,
        sockets: FakeSockets,
        timeout: Duration = .seconds(20),
        now: @escaping () -> Date = Date.init
    ) -> (LiveSession, FakeCredentialStore) {
        let credentialStore = store ?? FakeCredentialStore(stored: credentials)
        let live = LiveSession(
            credentialStore: credentialStore,
            http: http,
            sockets: sockets,
            lookupTimeout: timeout,
            now: now
        )
        return (live, credentialStore)
    }

    @MainActor
    @Test func savedSignInDoesNotConnectAtLaunch() {
        let http = FakeHTTP { request in
            FakeHTTP.reply(500, for: request)
        }
        let sockets = FakeSockets()
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
        #expect(live.state == .signedIn)
        #expect(live.credentials?.accessToken == "access-1")
        #expect(http.recorded.isEmpty)
        #expect(sockets.sockets.isEmpty)
        #expect(live.hasAttemptedNetwork == false)
        #expect(live.messages.isEmpty)
        #expect(live.prefillAddress == "https://chat.example")
    }

    @MainActor
    @Test func openChatUsesTicketSocketLookupThenHistoryAndSendsOneFrame() async throws {
        let events = TestEventLog()
        let http = FakeHTTP(events: events, handler: LiveTestData.openChatHandler(events: events))
        let sockets = FakeSockets(events: events) { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let fixedDate = Date(timeIntervalSince1970: 5000)
        let (live, _) = seeded(http: http, sockets: sockets, now: { fixedDate })

        await live.openChat()

        #expect(live.state == .showing(lastLoaded: fixedDate))
        #expect(live.lastLoadedAt == fixedDate)
        #expect(live.messages.map(\.id) == ["hermes-1", "hermes-2"])
        #expect(live.messages.map(\.text) == ["hello", "hi there"])
        #expect(live.messages.allSatisfy { $0.delivery == .delivered })
        #expect(live.hasMoreEarlier == false)
        #expect(live.nextCursor == nil)

        #expect(http.recorded.count == 2)
        let ticketRequest = http.recorded[0]
        #expect(ticketRequest.method == "POST")
        #expect(ticketRequest.url == "https://chat.example/api/auth/ws-ticket")
        #expect(ticketRequest.body == nil)
        #expect(ticketRequest.header("Authorization") == "Bearer access-1")
        #expect(ticketRequest.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(ticketRequest.header("CF-Access-Client-Secret") == "cf-secret-a")

        let historyRequest = http.recorded[1]
        #expect(historyRequest.method == "GET")
        #expect(historyRequest.url == LiveTestData.historyURL)
        #expect(historyRequest.body == nil)
        #expect(historyRequest.header("Authorization") == "Bearer access-1")
        #expect(historyRequest.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(historyRequest.header("CF-Access-Client-Secret") == "cf-secret-a")

        #expect(sockets.sockets.count == 1)
        let socket = try #require(sockets.sockets.first)
        let opened = try #require(socket.openedRequest)
        #expect(opened.url?.absoluteString == "wss://chat.example/api/ws?ticket=ticket-1")
        #expect(opened.value(forHTTPHeaderField: "CF-Access-Client-Id") == "cf-id-a")
        #expect(opened.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "cf-secret-a")
        #expect(opened.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(socket.sent == [LiveTestData.lookupRequest])
        #expect(socket.sent.allSatisfy { !$0.contains("session.create") && !$0.contains("prompt.submit") })
        #expect(socket.sent.count == 1)
        #expect(socket.closeCount == 1)
        #expect(socket.closed)

        for recorded in http.recorded {
            #expect(!recorded.url.contains("access-1"))
            #expect(!recorded.url.contains("refresh-1"))
            #expect(!recorded.url.contains("cf-secret-a"))
        }
        #expect(opened.url?.absoluteString.contains("access-1") == false)
        #expect(opened.url?.absoluteString.contains("cf-secret-a") == false)

        let closeIndex = try #require(events.entries.firstIndex(of: "socket.close"))
        let historyIndex = try #require(events.entries.firstIndex(where: { $0.hasPrefix("http:GET https://chat.example/api/sessions/") }))
        #expect(closeIndex < historyIndex)
        let ticketIndex = try #require(events.entries.firstIndex(where: { $0.hasPrefix("http:POST https://chat.example/api/auth/ws-ticket") }))
        let sendIndex = try #require(events.entries.firstIndex(of: "socket.send"))
        #expect(ticketIndex < closeIndex)
        #expect(sendIndex < closeIndex)
    }

    @MainActor
    @Test func missingMainChatFailsWithoutHistoryOrCreate() async {
        let http = FakeHTTP(handler: LiveTestData.openChatHandler())
        let sockets = FakeSockets { _, socket in
            socket.incoming = [
                LiveTestData.readyFrame,
                #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#
            ]
        }
        let (live, _) = seeded(http: http, sockets: sockets)
        await live.openChat()
        #expect(live.state == .failed(.noMainChatYet))
        #expect(LiveFailure.noMainChatYet.message == "This profile has no main chat yet. Start one from the desktop app.")
        #expect(http.recorded.count == 1)
        #expect(sockets.sockets.first?.sent == [LiveTestData.lookupRequest])
        #expect(sockets.sockets.first?.sent.allSatisfy { !$0.contains("session.create") } == true)
        #expect(sockets.sockets.first?.closeCount == 1)
    }

    @MainActor
    @Test func lookupFailuresCloseSocketAndMapToBotChatLookupFailures() async {
        let cases: [(String, LiveFailure)] = [
            (#"{"jsonrpc":"2.0","id":1,"error":{"code":5006,"message":"synthetic"}}"#, .lookup(.serverError)),
            ("{broken", .lookup(.unreadableReply)),
            (#"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"s-1","title":"Bot Chat"},{"id":"s-2","title":"Bot Chat"}]}}"#, .lookup(.ambiguous)),
            (#"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"s-1","title":"Other"}]}}"#, .lookup(.unsupportedServer))
        ]
        for (reply, expected) in cases {
            let http = FakeHTTP(handler: LiveTestData.openChatHandler())
            let sockets = FakeSockets { _, socket in
                socket.incoming = [LiveTestData.readyFrame, reply]
            }
            let (live, _) = seeded(http: http, sockets: sockets)
            await live.openChat()
            #expect(live.state == .failed(expected))
            #expect(!expected.message.contains("synthetic"))
            #expect(http.recorded.count == 1)
            #expect(sockets.sockets.first?.closeCount == 1)
        }
    }

    @MainActor
    @Test func socketCloseBeforeReplyAndOpenFailureFailAndClose() async {
        let http = FakeHTTP(handler: LiveTestData.openChatHandler())
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame]
            socket.closesAfterFirstSend = true
        }
        let (live, _) = seeded(http: http, sockets: sockets)
        await live.openChat()
        #expect(live.state == .failed(.lookup(.connectionLost)))
        #expect(sockets.sockets.first?.closeCount == 1)

        let openFailHTTP = FakeHTTP(handler: LiveTestData.openChatHandler())
        let openFailSockets = FakeSockets { _, socket in
            socket.openError = FakeHTTPError()
        }
        let (openFailLive, _) = seeded(http: openFailHTTP, sockets: openFailSockets)
        await openFailLive.openChat()
        #expect(openFailLive.state == .failed(.serverUnreachable))
        #expect(openFailSockets.sockets.first?.closeCount == 1)
    }

    @MainActor
    @Test func lookupTimeoutClosesSocketAndFailsTimedOut() async {
        let http = FakeHTTP(handler: LiveTestData.openChatHandler())
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame]
        }
        let (live, _) = seeded(http: http, sockets: sockets, timeout: .milliseconds(60))
        await live.openChat()
        #expect(live.state == .failed(.timedOut))
        #expect(sockets.sockets.first?.sent == [LiveTestData.lookupRequest])
        #expect(sockets.sockets.first?.closeCount == 1)
        #expect(http.recorded.count == 1)
    }

    @MainActor
    @Test func doubleTapOpenChatStartsOneFlow() async {
        let http = FakeHTTP(handler: LiveTestData.openChatHandler())
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame]
        }
        let (live, _) = seeded(http: http, sockets: sockets)
        let first = Task { await live.openChat() }
        await waitUntil { sockets.sockets.first?.sent.count == 1 }
        await live.openChat()
        #expect(sockets.sockets.count == 1)
        #expect(http.recorded.count == 1)
        #expect(live.state == .opening)
        sockets.sockets[0].push(LiveTestData.lookupReply)
        await first.value
        #expect(live.state == .showing(lastLoaded: live.lastLoadedAt ?? Date()))
        #expect(live.messages.map(\.id) == ["hermes-1", "hermes-2"])
        #expect(sockets.sockets.count == 1)
        #expect(sockets.sockets[0].sent == [LiveTestData.lookupRequest])
        #expect(sockets.sockets[0].closeCount == 1)
    }

    @MainActor
    @Test func socketReceiveAndSendErrorsCloseSocketAndFailLookup() async {
        let receiveHTTP = FakeHTTP(handler: LiveTestData.openChatHandler())
        let receiveSockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame]
            socket.receiveError = FakeHTTPError()
        }
        let (receiveLive, _) = seeded(http: receiveHTTP, sockets: receiveSockets)
        await receiveLive.openChat()
        #expect(receiveLive.state == .failed(.lookup(.connectionLost)))
        #expect(receiveSockets.sockets.first?.closeCount == 1)

        let sendHTTP = FakeHTTP(handler: LiveTestData.openChatHandler())
        let sendSockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame]
            socket.sendError = FakeHTTPError()
        }
        let (sendLive, _) = seeded(http: sendHTTP, sockets: sendSockets)
        await sendLive.openChat()
        #expect(sendLive.state == .failed(.lookup(.connectionLost)))
        #expect(sendSockets.sockets.first?.closeCount == 1)
    }

    @MainActor
    @Test func cancelClosesSocketAndDropsLateLookupResult() async {
        let http = FakeHTTP(handler: LiveTestData.openChatHandler())
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame]
        }
        let (live, _) = seeded(http: http, sockets: sockets)
        let task = Task { await live.openChat() }
        await waitUntil { sockets.sockets.first?.sent.count == 1 }
        await live.cancelOpen()
        let socket = sockets.sockets[0]
        #expect(socket.closeCount == 1)
        #expect(live.state == .signedIn)
        socket.push(LiveTestData.lookupReply)
        await task.value
        #expect(live.state == .signedIn)
        #expect(live.messages.isEmpty)
        #expect(http.recorded.count == 1)
    }

    @MainActor
    @Test func signOutClosesSocketClearsStateAndSendsBestEffortLogout() async throws {
        let events = TestEventLog()
        let http = FakeHTTP(events: events) { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.hasSuffix("/auth/native/logout") {
                return FakeHTTP.reply(200, body: #"{"revoked":false}"#, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets(events: events) { _, socket in
            socket.incoming = [LiveTestData.readyFrame]
        }
        let (live, store) = seeded(http: http, sockets: sockets)
        let task = Task { await live.openChat() }
        await waitUntil { sockets.sockets.first?.sent.count == 1 }
        let socket = sockets.sockets[0]

        await live.signOut()

        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
        #expect(live.messages.isEmpty)
        #expect(store.stored == nil)
        #expect(store.deleteCount == 1)
        #expect(live.prefillAddress == "https://chat.example")
        #expect(live.prefillCloudflare == nil)
        #expect(socket.closeCount == 1)
        socket.push(LiveTestData.lookupReply)
        await task.value
        #expect(live.messages.isEmpty)

        #expect(http.recorded.count == 2)
        let logout = http.recorded[1]
        #expect(logout.method == "POST")
        #expect(logout.url == "https://chat.example/auth/native/logout")
        #expect(logout.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(logout.header("CF-Access-Client-Secret") == "cf-secret-a")
        #expect(logout.header("Authorization") == nil)
        #expect(logout.body == #"{"login_id":"login-1","token":"refresh-1","access_token":"access-1"}"#)
    }

    @MainActor
    @Test func signOutClearsBeforeLogoutCompletesAndIgnoresLogoutFailure() async {
        let gate = TestBox(false)
        let http = FakeHTTP { request in
            if request.url?.absoluteString.hasSuffix("/auth/native/logout") == true {
                while !gate.value {
                    await Task.yield()
                }
                throw URLError(.cannotConnectToHost)
            }
            return FakeHTTP.reply(200, body: #"{"ticket":"ticket-1","ttl_seconds":30}"#, for: request)
        }
        let sockets = FakeSockets()
        let (live, store) = seeded(http: http, sockets: sockets)
        let task = Task { await live.signOut() }
        await waitUntil { store.deleteCount == 1 }
        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
        #expect(store.stored == nil)
        gate.value = true
        await task.value
        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
    }

    @MainActor
    @Test func signInAgainWhileLogoutIsHeldStaysSignedInWithNewCredentials() async {
        let logoutGate = TestBox(false)
        let logoutStarted = TestBox(false)
        let stateBox = TestBox("")
        let http = FakeHTTP { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let method = request.httpMethod ?? "GET"
            if method == "POST", components.path == "/auth/native/logout" {
                logoutStarted.value = true
                while !logoutGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(200, body: "{}", for: request)
            }
            if method == "GET", components.path == "/api/auth/providers" {
                return FakeHTTP.reply(200, body: #"{"providers":[{"name":"basic","display_name":"Basic","supports_password":true}]}"#, for: request)
            }
            if method == "GET", components.path == "/auth/native/authorize" {
                stateBox.value = components.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return FakeHTTP.reply(302, headers: ["Location": "/login"], for: request)
            }
            if method == "POST", components.path == "/auth/password-login" {
                let next = "http://127.0.0.1/callback?code=code-1&state=\(stateBox.value)"
                return FakeHTTP.reply(200, body: "{\"ok\":true,\"next\":\"\(next)\"}", for: request)
            }
            if method == "POST", components.path == "/auth/native/token" {
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-new","refresh_token":"refresh-new","token_type":"Bearer","expires_at":1,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-new"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let live = LiveSession(credentialStore: store, http: http, sockets: FakeSockets())
        let signOutTask = Task { await live.signOut() }
        await waitUntil { logoutStarted.value }
        #expect(live.state == .notSignedIn)

        await live.signIn(
            addressText: "chat.example",
            username: "user-a",
            password: "pw-a",
            cloudflareID: "cf-id-a",
            cloudflareSecret: "cf-secret-a"
        )
        #expect(live.state == .signedIn)
        #expect(live.credentials?.accessToken == "access-new")
        #expect(live.credentials?.refreshToken == "refresh-new")
        #expect(store.stored?.accessToken == "access-new")
        #expect(store.saves.count == 1)

        logoutGate.value = true
        await signOutTask.value
        #expect(live.state == .signedIn)
        #expect(live.credentials?.accessToken == "access-new")
        #expect(live.credentials?.refreshToken == "refresh-new")
        #expect(store.stored?.refreshToken == "refresh-new")
        #expect(store.saves.count == 1)
        #expect(store.deleteCount == 1)
    }

    @MainActor
    @Test func lateHistoryAfterSignOutIsDroppedAndChangesNothing() async {
        let historyGate = TestBox(false)
        let historyStarted = TestBox(false)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.contains("/messages") {
                historyStarted.value = true
                while !historyGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(200, body: LiveTestData.historyPage, for: request)
            }
            if url.hasSuffix("/auth/native/logout") {
                return FakeHTTP.reply(200, body: "{}", for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let (live, store) = seeded(http: http, sockets: sockets)
        let task = Task { await live.openChat() }
        await waitUntil { historyStarted.value }
        await live.signOut()
        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
        historyGate.value = true
        await task.value
        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
        #expect(live.messages.isEmpty)
        #expect(store.stored == nil)
    }

    @MainActor
    @Test func lateResultAfterNewerTapIsDropped() async {
        let firstHistoryGate = TestBox(false)
        let historyCount = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.contains("/messages") {
                historyCount.value += 1
                if historyCount.value == 1 {
                    while !firstHistoryGate.value {
                        await Task.yield()
                    }
                    let page = #"{"session_id":"open-2","profile":"default","messages":[{"id":1,"role":"user","content":"old","timestamp":1}],"pagination":{"has_more":false,"next_cursor":null}}"#
                    return FakeHTTP.reply(200, body: page, for: request)
                }
                let page = #"{"session_id":"open-2","profile":"default","messages":[{"id":2,"role":"assistant","content":"new","timestamp":2}],"pagination":{"has_more":false,"next_cursor":null}}"#
                return FakeHTTP.reply(200, body: page, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let (live, _) = seeded(http: http, sockets: sockets, timeout: .milliseconds(80))
        let firstTask = Task { await live.openChat() }
        await waitUntil { live.failure == .timedOut }
        let secondTask = Task { await live.openChat() }
        await secondTask.value
        #expect(live.state != .failed(.timedOut))
        #expect(live.messages.map(\.text) == ["new"])
        firstHistoryGate.value = true
        await firstTask.value
        #expect(live.messages.map(\.text) == ["new"])
        #expect(sockets.sockets.count == 2)
        #expect(sockets.sockets.allSatisfy { $0.closeCount == 1 })
    }

    @MainActor
    @Test func sharedRefreshSavesNewTokensFirstThenRetriesBothCallsOnce() async throws {
        let events = TestEventLog()
        let old401Count = TestBox(0)
        let refreshCount = TestBox(0)
        let http = FakeHTTP(events: events) { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "GET", url.contains("/messages") {
                let auth = request.value(forHTTPHeaderField: "Authorization")
                if auth == "Bearer access-1" {
                    old401Count.value += 1
                    if old401Count.value < 2 {
                        while old401Count.value < 2 {
                            await Task.yield()
                        }
                    }
                    return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
                }
                if auth == "Bearer access-2" {
                    return FakeHTTP.reply(200, body: LiveTestData.historyPage, for: request)
                }
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                refreshCount.value += 1
                try? await Task.sleep(for: .milliseconds(20))
                let body = #"{"access_token":"access-2","refresh_token":"refresh-2","token_type":"Bearer","expires_at":1999999999,"provider":"basic","user_id":"user-1"}"#
                return FakeHTTP.reply(
                    200,
                    body: body,
                    headers: ["X-Hermes-Login-Id": "login-2"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials(), events: events)
        let sockets = FakeSockets()
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)

        async let first = live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil)
        async let second = live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil)
        let results = await (first, second)

        for result in [results.0, results.1] {
            switch result {
            case .success(let page):
                #expect(page.messages.map(\.id) == ["hermes-1", "hermes-2"])
            case .failure(let failure):
                Issue.record("unexpected failure: \(failure)")
            }
        }
        #expect(refreshCount.value == 1)
        let refreshRequests = http.recorded.filter { $0.url.hasSuffix("/auth/native/refresh") }
        #expect(refreshRequests.count == 1)
        let refreshRequest = try #require(refreshRequests.first)
        #expect(refreshRequest.method == "POST")
        #expect(refreshRequest.body == #"{"refresh_token":"refresh-1","provider":"basic"}"#)
        #expect(refreshRequest.header("Authorization") == nil)
        #expect(refreshRequest.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(refreshRequest.header("CF-Access-Client-Secret") == "cf-secret-a")
        #expect(refreshRequest.header("Content-Type") == "application/json")
        #expect(store.saves.count == 1)
        #expect(live.credentials?.accessToken == "access-2")
        #expect(live.credentials?.refreshToken == "refresh-2")
        #expect(live.credentials?.loginID == "login-2")
        let retryRequests = http.recorded.filter {
            $0.method == "GET" && $0.header("Authorization") == "Bearer access-2"
        }
        #expect(retryRequests.count == 2)
        let saveIndex = try #require(events.entries.firstIndex(of: "store.save"))
        let refreshEventIndex = try #require(
            events.entries.firstIndex(where: {
                $0.hasPrefix("http:POST") && $0.hasSuffix("/auth/native/refresh")
            })
        )
        let historyEventIndices = events.entries.indices.filter {
            events.entries[$0].hasPrefix("http:GET https://chat.example/api/sessions/")
        }
        #expect(historyEventIndices.count == 4)
        let retryEventIndices = historyEventIndices.suffix(2)
        #expect(refreshEventIndex < saveIndex)
        for retryIndex in retryEventIndices {
            #expect(saveIndex < retryIndex)
        }
        let firstRetryRecordedIndex = try #require(
            http.recorded.firstIndex(where: { $0.header("Authorization") == "Bearer access-2" })
        )
        #expect(http.recorded[firstRetryRecordedIndex].header("Authorization") == "Bearer access-2")
    }

    @MainActor
    @Test func refreshAfterCancelStillSavesAndAdoptsRotatedTokens() async {
        let refreshGate = TestBox(false)
        let refreshStarted = TestBox(false)
        let refreshCount = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                refreshCount.value += 1
                refreshStarted.value = true
                while !refreshGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-2","refresh_token":"refresh-2","token_type":"Bearer","expires_at":1999999999,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-2"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let (live, store) = seeded(http: http, sockets: FakeSockets())
        let task = Task { await live.openChat() }
        await waitUntil { refreshStarted.value }
        await live.cancelOpen()
        #expect(live.state == .signedIn)
        refreshGate.value = true
        await task.value
        #expect(refreshCount.value == 1)
        #expect(live.credentials?.accessToken == "access-2")
        #expect(live.credentials?.refreshToken == "refresh-2")
        #expect(live.credentials?.loginID == "login-2")
        #expect(store.stored?.accessToken == "access-2")
        #expect(store.stored?.refreshToken == "refresh-2")
        #expect(store.saves.count == 1)
        #expect(live.state != .opening)
        #expect(live.state == .signedIn)
    }

    @MainActor
    @Test func refreshAfterCancelThenNewTapFinishesWithOneRefresh() async {
        let refreshGate = TestBox(false)
        let refreshStarted = TestBox(false)
        let refreshCount = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer access-2" {
                    return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
                }
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                refreshCount.value += 1
                refreshStarted.value = true
                while !refreshGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-2","refresh_token":"refresh-2","token_type":"Bearer","expires_at":1999999999,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-2"],
                    for: request
                )
            }
            if request.httpMethod == "GET", url.contains("/messages") {
                return FakeHTTP.reply(200, body: LiveTestData.historyPage, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let (live, store) = seeded(http: http, sockets: sockets)
        let first = Task { await live.openChat() }
        await waitUntil { refreshStarted.value }
        await live.cancelOpen()
        let second = Task { await live.openChat() }
        await waitUntil {
            http.recorded.filter { $0.url.hasSuffix("/api/auth/ws-ticket") }.count == 2
        }
        refreshGate.value = true
        await first.value
        await second.value
        #expect(refreshCount.value == 1)
        #expect(http.recorded.filter { $0.url.hasSuffix("/auth/native/refresh") }.count == 1)
        #expect(live.credentials?.accessToken == "access-2")
        #expect(store.stored?.refreshToken == "refresh-2")
        #expect(store.saves.count == 1)
        #expect(live.state == .showing(lastLoaded: live.lastLoadedAt ?? Date()))
        #expect(live.state != .opening)
        #expect(live.messages.map(\.id) == ["hermes-1", "hermes-2"])
        #expect(sockets.sockets.count == 1)
        #expect(sockets.sockets[0].sent == [LiveTestData.lookupRequest])
    }

    @MainActor
    @Test func refreshAfterTimeoutSavesAdoptedTokensAndKeepsTimedOutState() async {
        let refreshGate = TestBox(false)
        let refreshStarted = TestBox(false)
        let refreshCount = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                refreshCount.value += 1
                refreshStarted.value = true
                while !refreshGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-2","refresh_token":"refresh-2","token_type":"Bearer","expires_at":1999999999,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-2"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let (live, store) = seeded(http: http, sockets: FakeSockets(), timeout: .milliseconds(80))
        let task = Task { await live.openChat() }
        await waitUntil { refreshStarted.value }
        await waitUntil { live.failure == .timedOut }
        refreshGate.value = true
        await task.value
        #expect(refreshCount.value == 1)
        #expect(live.credentials?.accessToken == "access-2")
        #expect(store.stored?.refreshToken == "refresh-2")
        #expect(store.saves.count == 1)
        #expect(live.state == .failed(.timedOut))
        #expect(live.state != .opening)
        #expect(LiveFailure.timedOut.message == "The server took too long to answer.")
    }

    @MainActor
    @Test func refresh401AfterCancelStillEndsSignIn() async {
        let refreshGate = TestBox(false)
        let refreshStarted = TestBox(false)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                refreshStarted.value = true
                while !refreshGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(401, body: #"{"error":"session_expired"}"#, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let (live, store) = seeded(http: http, sockets: FakeSockets())
        let task = Task { await live.openChat() }
        await waitUntil { refreshStarted.value }
        await live.cancelOpen()
        refreshGate.value = true
        await task.value
        #expect(live.state == .failed(.signInEnded))
        #expect(live.credentials == nil)
        #expect(store.stored == nil)
        #expect(store.deleteCount == 1)
        #expect(live.prefillAddress == "https://chat.example")
        #expect(live.prefillCloudflare == LiveTestData.cloudflare)
    }

    @MainActor
    @Test func oldRefreshCompletionDoesNotClearNewerRefreshTask() async {
        let oldGate = TestBox(false)
        let oldStarted = TestBox(false)
        let newGate = TestBox(false)
        let newStarted = TestBox(false)
        let newRefreshCount = TestBox(0)
        let stateBox = TestBox("")
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let method = request.httpMethod ?? "GET"
            if method == "GET", components.path == "/api/auth/providers" {
                return FakeHTTP.reply(200, body: #"{"providers":[{"name":"basic","display_name":"Basic","supports_password":true}]}"#, for: request)
            }
            if method == "GET", components.path == "/auth/native/authorize" {
                stateBox.value = components.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return FakeHTTP.reply(302, headers: ["Location": "/login"], for: request)
            }
            if method == "POST", components.path == "/auth/password-login" {
                let next = "http://127.0.0.1/callback?code=code-1&state=\(stateBox.value)"
                return FakeHTTP.reply(200, body: "{\"ok\":true,\"next\":\"\(next)\"}", for: request)
            }
            if method == "POST", components.path == "/auth/native/token" {
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-3","refresh_token":"refresh-3","token_type":"Bearer","expires_at":1,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-3"],
                    for: request
                )
            }
            if method == "POST", url.hasSuffix("/auth/native/logout") {
                return FakeHTTP.reply(200, body: "{}", for: request)
            }
            if method == "POST", url.hasSuffix("/auth/native/refresh") {
                let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
                if body.contains("refresh-1") {
                    oldStarted.value = true
                    while !oldGate.value {
                        await Task.yield()
                    }
                    return FakeHTTP.reply(
                        200,
                        body: #"{"access_token":"access-old","refresh_token":"refresh-old","token_type":"Bearer","expires_at":1,"provider":"basic","user_id":"user-1"}"#,
                        headers: ["X-Hermes-Login-Id": "login-old"],
                        for: request
                    )
                }
                newRefreshCount.value += 1
                newStarted.value = true
                while !newGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-4","refresh_token":"refresh-4","token_type":"Bearer","expires_at":1,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-4"],
                    for: request
                )
            }
            if method == "GET", url.contains("/messages") {
                let auth = request.value(forHTTPHeaderField: "Authorization")
                if auth == "Bearer access-4" {
                    return FakeHTTP.reply(200, body: LiveTestData.historyPage, for: request)
                }
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let live = LiveSession(credentialStore: store, http: http, sockets: FakeSockets())
        let callA = Task { await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil) }
        await waitUntil { oldStarted.value }
        await live.signOut()
        await live.signIn(
            addressText: "chat.example",
            username: "user-a",
            password: "pw-a",
            cloudflareID: "cf-id-a",
            cloudflareSecret: "cf-secret-a"
        )
        #expect(live.credentials?.accessToken == "access-3")
        let callB = Task { await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil) }
        await waitUntil { newStarted.value }
        oldGate.value = true
        let resultA = await callA.value
        if case .success = resultA {
            Issue.record("stale call should not succeed")
        }
        let callC = Task { await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil) }
        await waitUntil {
            http.recorded.filter {
                $0.method == "GET" && $0.header("Authorization") == "Bearer access-3"
            }.count == 2
        }
        newGate.value = true
        let resultB = await callB.value
        let resultC = await callC.value
        for result in [resultB, resultC] {
            switch result {
            case .success(let page):
                #expect(page.messages.map(\.id) == ["hermes-1", "hermes-2"])
            case .failure(let failure):
                Issue.record("unexpected failure: \(failure)")
            }
        }
        #expect(newRefreshCount.value == 1)
        let newRefreshes = http.recorded.filter {
            $0.url.hasSuffix("/auth/native/refresh") && ($0.body?.contains("refresh-3") ?? false)
        }
        #expect(newRefreshes.count == 1)
        #expect(live.credentials?.accessToken == "access-4")
        #expect(live.credentials?.refreshToken == "refresh-4")
        #expect(store.stored?.refreshToken == "refresh-4")
    }

    @MainActor
    @Test func second401AfterRefreshDeletesTokensAndKeepsAddressAndCloudflare() async {
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "GET", url.contains("/messages") {
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-2","refresh_token":"refresh-2","token_type":"Bearer","expires_at":1,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-2"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let (live, store) = seeded(http: http, sockets: FakeSockets())
        let result = await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil)
        guard case .failure(let failure) = result else {
            Issue.record("expected failure")
            return
        }
        #expect(failure == .signInEnded)
        #expect(live.state == .failed(.signInEnded))
        #expect(LiveFailure.signInEnded.message == "Your sign-in ended. Sign in again.")
        #expect(live.credentials == nil)
        #expect(live.messages.isEmpty)
        #expect(store.stored == nil)
        #expect(store.deleteCount == 1)
        #expect(store.saves.count == 1)
        #expect(live.prefillAddress == "https://chat.example")
        #expect(live.prefillCloudflare == LiveTestData.cloudflare)
        #expect(http.recorded.map(\.method) == ["GET", "POST", "GET"])
        #expect(http.recorded[2].header("Authorization") == "Bearer access-2")
    }

    @MainActor
    @Test func refusedRefresh401DeletesTokensAndKeepsAddressAndCloudflare() async {
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "GET", url.contains("/messages") {
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                return FakeHTTP.reply(401, body: #"{"error":"session_expired"}"#, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let (live, store) = seeded(http: http, sockets: FakeSockets())
        let result = await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil)
        guard case .failure(let failure) = result else {
            Issue.record("expected failure")
            return
        }
        #expect(failure == .signInEnded)
        #expect(live.state == .failed(.signInEnded))
        #expect(live.credentials == nil)
        #expect(store.stored == nil)
        #expect(store.deleteCount == 1)
        #expect(store.saves.isEmpty)
        #expect(live.prefillAddress == "https://chat.example")
        #expect(live.prefillCloudflare == LiveTestData.cloudflare)
        #expect(http.recorded.count == 2)
    }

    @MainActor
    @Test func uncertainRefreshKeepsTokensAndReportsRetryableFailure() async {
        let cases: [@MainActor (URLRequest) async throws -> (Data, HTTPURLResponse)] = [
            { request in
                FakeHTTP.reply(503, body: #"{"detail":"provider unreachable"}"#, for: request)
            },
            { _ in
                throw URLError(.cannotConnectToHost)
            }
        ]
        for refreshBehavior in cases {
            let http = FakeHTTP { request in
                let url = request.url?.absoluteString ?? ""
                if url.hasSuffix("/api/auth/ws-ticket") {
                    return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
                }
                if request.httpMethod == "GET", url.contains("/messages") {
                    return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
                }
                if request.httpMethod == "POST", url.hasSuffix("/auth/native/refresh") {
                    return try await refreshBehavior(request)
                }
                return FakeHTTP.reply(404, body: "{}", for: request)
            }
            let sockets = FakeSockets { _, socket in
                socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
            }
            let (live, store) = seeded(http: http, sockets: sockets)
            await live.openChat()
            #expect(live.state == .failed(.serverUnreachable))
            #expect(live.credentials?.accessToken == "access-1")
            #expect(live.credentials?.refreshToken == "refresh-1")
            #expect(store.stored?.accessToken == "access-1")
            #expect(store.deleteCount == 0)
            #expect(store.saves.isEmpty)
            #expect(live.messages.isEmpty)
            #expect(live.prefillAddress == "https://chat.example")
        }
    }

    @MainActor
    @Test func responseBodyOverEightMiBIsRefused() async {
        let head = "{\"session_id\":\"open-2\",\"profile\":\"default\",\"messages\":[{\"id\":1,\"role\":\"user\",\"content\":\"hello\",\"timestamp\":1000,\"display_kind\":null}],\"pagination\":{\"has_more\":false,\"next_cursor\":null},\"padding\":\""
        let tail = "\"}"
        let baseCount = head.utf8.count + tail.utf8.count
        let underBody = head + String(
            repeating: "a",
            count: OriginClient.maximumBodyBytes - 1 - baseCount
        ) + tail
        let overBody = head + String(
            repeating: "a",
            count: OriginClient.maximumBodyBytes + 1 - baseCount
        ) + tail
        #expect(underBody.utf8.count == OriginClient.maximumBodyBytes - 1)
        #expect(overBody.utf8.count == OriginClient.maximumBodyBytes + 1)
        let body = TestBox(Data(underBody.utf8))
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/messages") {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (body.value, response)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let (live, _) = seeded(http: http, sockets: FakeSockets())
        let underResult = await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil)
        guard case .success(let page) = underResult else {
            Issue.record("expected under-limit valid page to load")
            return
        }
        #expect(page.messages.map(\.id) == ["hermes-1"])
        #expect(page.hasMore == false)

        body.value = Data(overBody.utf8)
        let overResult = await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil)
        guard case .failure(let failure) = overResult else {
            Issue.record("expected oversized refusal")
            return
        }
        #expect(failure == .unreadableReply)
        #expect(http.recorded.count == 2)
    }

    @MainActor
    @Test func redirectsAreNeverFollowedAndSecretsNeverReachAnotherOrigin() async {
        let cases: [(String, LiveFailure)] = [
            ("https://evil.invalid/steal", .wrongAddress),
            ("https://team.cloudflareaccess.com/cdn-cgi/access/login", .cloudflareRefused)
        ]
        for (location, expected) in cases {
            let http = FakeHTTP { request in
                FakeHTTP.reply(302, headers: ["Location": location], for: request)
            }
            let (live, _) = seeded(http: http, sockets: FakeSockets())
            let result = await live.loadHistoryPage(sessionID: "open-2", beforeCursor: nil)
            guard case .failure(let failure) = result else {
                Issue.record("expected redirect refusal")
                continue
            }
            #expect(failure == expected)
            #expect(http.recorded.count == 1)
            #expect(http.recorded.allSatisfy { $0.url.hasPrefix("https://chat.example/") })
            #expect(!failure.message.contains("access-1"))
            #expect(!failure.message.contains("cf-secret-a"))
            #expect(!failure.message.contains("refresh-1"))
        }
    }

    @MainActor
    @Test func loadEarlierPrependsDedupesKeepsStateAndHandlesEmptyPagesAndFailure() async throws {
        let earlierGate = TestBox(false)
        let pageState = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if request.httpMethod == "GET", url.contains("/messages") {
                if url.contains("before_cursor=cursor-1") {
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":0,"role":"user","content":"zero","timestamp":0},{"id":1,"role":"user","content":"hello","timestamp":1},{"id":2,"role":"assistant","content":"dup","timestamp":2}],"pagination":{"has_more":true,"next_cursor":"cursor-2"}}"#,
                        for: request
                    )
                }
                if url.contains("before_cursor=cursor-2") {
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":99,"role":"assistant","content":"hidden","timestamp":1,"display_kind":"hidden"}],"pagination":{"has_more":true,"next_cursor":"cursor-3"}}"#,
                        for: request
                    )
                }
                if url.contains("before_cursor=cursor-3") {
                    if pageState.value == 0 {
                        pageState.value = 1
                        return FakeHTTP.reply(500, body: "{}", for: request)
                    }
                    if pageState.value == 1 {
                        pageState.value = 2
                        while !earlierGate.value {
                            await Task.yield()
                        }
                        return FakeHTTP.reply(
                            200,
                            body: #"{"session_id":"open-2","profile":"default","messages":[{"id":-1,"role":"user","content":"oldest","timestamp":-1}],"pagination":{"has_more":false,"next_cursor":null}}"#,
                            for: request
                        )
                    }
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":-1,"role":"user","content":"oldest","timestamp":-1}],"pagination":{"has_more":false,"next_cursor":null}}"#,
                        for: request
                    )
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"session_id":"open-2","profile":"default","messages":[{"id":2,"role":"assistant","content":"recent","timestamp":2}],"pagination":{"has_more":true,"next_cursor":"cursor-1"}}"#,
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let fixedDate = Date(timeIntervalSince1970: 9000)
        let (live, _) = seeded(http: http, sockets: sockets, now: { fixedDate })
        await live.openChat()
        #expect(live.messages.map(\.id) == ["hermes-2"])
        #expect(live.hasMoreEarlier)
        #expect(live.nextCursor == "cursor-1")

        await live.loadEarlierMessages()
        #expect(live.messages.map(\.id) == ["hermes-0", "hermes-1", "hermes-2"])
        #expect(live.messages.map(\.text) == ["zero", "hello", "recent"])
        #expect(live.hasMoreEarlier)
        #expect(live.nextCursor == "cursor-2")
        #expect(live.state == .showing(lastLoaded: fixedDate))
        #expect(live.lastLoadedAt == fixedDate)
        let cursorRequest = try #require(http.recorded.last)
        #expect(cursorRequest.url.contains("profile=default&limit=100&order=latest&include_compacted=true&inline_images=false&tool_preview_chars=200&before_cursor=cursor-1"))

        await live.loadEarlierMessages()
        #expect(live.messages.map(\.id) == ["hermes-0", "hermes-1", "hermes-2"])
        #expect(live.hasMoreEarlier)
        #expect(live.nextCursor == "cursor-3")

        await live.loadEarlierMessages()
        #expect(live.earlierFailure == .unreadableReply)
        #expect(live.messages.map(\.id) == ["hermes-0", "hermes-1", "hermes-2"])
        #expect(live.hasMoreEarlier)
        #expect(live.nextCursor == "cursor-3")
        #expect(live.state == .showing(lastLoaded: fixedDate))

        let retryTask = Task { await live.loadEarlierMessages() }
        await waitUntil { pageState.value == 2 }
        earlierGate.value = true
        await retryTask.value
        #expect(live.messages.map(\.id) == ["hermes--1", "hermes-0", "hermes-1", "hermes-2"])
        #expect(live.hasMoreEarlier == false)
        #expect(live.nextCursor == nil)
        #expect(live.earlierFailure == nil)
        #expect(live.state == .showing(lastLoaded: fixedDate))
    }

    @MainActor
    @Test func historyRequestsLatestOrderAndLoadsOlderPagesWithIt() async throws {
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if request.httpMethod == "GET", url.contains("/messages") {
                if url.contains("before_cursor=cursor-1") {
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":0,"role":"user","content":"older","timestamp":0}],"pagination":{"has_more":false,"next_cursor":null}}"#,
                        for: request
                    )
                }
                if url.contains("order=latest") {
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":2,"role":"user","content":"earlier latest page","timestamp":2},{"id":3,"role":"assistant","content":"latest","timestamp":3}],"pagination":{"has_more":true,"next_cursor":"cursor-1"}}"#,
                        for: request
                    )
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"session_id":"open-2","profile":"default","messages":[{"id":0,"role":"user","content":"older","timestamp":0},{"id":1,"role":"assistant","content":"oldest","timestamp":1}],"pagination":{"limit":100,"offset":0,"order":"oldest","returned":2}}"#,
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let (live, _) = seeded(http: http, sockets: sockets)
        await live.openChat()

        #expect(live.messages.map(\.id) == ["hermes-2", "hermes-3"])
        #expect(live.messages.map(\.text) == ["earlier latest page", "latest"])
        #expect(live.hasMoreEarlier)
        #expect(live.nextCursor == "cursor-1")

        await live.loadEarlierMessages()
        #expect(live.messages.map(\.id) == ["hermes-0", "hermes-2", "hermes-3"])
        #expect(live.hasMoreEarlier == false)
        #expect(live.nextCursor == nil)

        let historyRequests = http.recorded.filter {
            $0.method == "GET" && $0.url.contains("/messages")
        }
        #expect(historyRequests.count == 2)
        let firstRequest = try #require(historyRequests.first)
        #expect(firstRequest.url == LiveTestData.historyURL)
        let olderRequest = try #require(historyRequests.last)
        #expect(olderRequest.url.contains("order=latest"))
        #expect(olderRequest.url.contains("before_cursor=cursor-1"))
        #expect(olderRequest.url == "https://chat.example/api/sessions/open-2/messages?profile=default&limit=100&order=latest&include_compacted=true&inline_images=false&tool_preview_chars=200&before_cursor=cursor-1")
    }

    @MainActor
    @Test func staleEarlierLoadDoesNotClearNewerLoadingFlag() async {
        let gateA = TestBox(false)
        let gateB = TestBox(false)
        let olderRequests = TestBox(0)
        let latestRequests = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if request.httpMethod == "GET", url.contains("/messages") {
                if url.contains("before_cursor=c1") {
                    olderRequests.value += 1
                    if olderRequests.value == 1 {
                        while !gateA.value {
                            await Task.yield()
                        }
                        return FakeHTTP.reply(
                            200,
                            body: #"{"session_id":"open-2","profile":"default","messages":[{"id":4,"role":"user","content":"old A","timestamp":4}],"pagination":{"has_more":false,"next_cursor":null}}"#,
                            for: request
                        )
                    }
                    while !gateB.value {
                        await Task.yield()
                    }
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":3,"role":"user","content":"old B","timestamp":3}],"pagination":{"has_more":false,"next_cursor":null}}"#,
                        for: request
                    )
                }
                latestRequests.value += 1
                return FakeHTTP.reply(
                    200,
                    body: #"{"session_id":"open-2","profile":"default","messages":[{"id":5,"role":"assistant","content":"latest","timestamp":5}],"pagination":{"has_more":true,"next_cursor":"c1"}}"#,
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let (live, _) = seeded(http: http, sockets: sockets)
        await live.openChat()
        #expect(live.messages.map(\.id) == ["hermes-5"])
        #expect(live.isLoadingEarlier == false)

        let loadA = Task { await live.loadEarlierMessages() }
        await waitUntil { olderRequests.value == 1 }
        #expect(live.isLoadingEarlier)

        await live.openChat()
        #expect(live.messages.map(\.id) == ["hermes-5"])
        #expect(live.isLoadingEarlier == false)

        let loadB = Task { await live.loadEarlierMessages() }
        await waitUntil { olderRequests.value == 2 }
        #expect(live.isLoadingEarlier)

        gateA.value = true
        await loadA.value
        #expect(live.isLoadingEarlier)
        #expect(live.messages.map(\.id) == ["hermes-5"])

        gateB.value = true
        await loadB.value
        #expect(live.isLoadingEarlier == false)
        #expect(live.messages.map(\.id) == ["hermes-3", "hermes-5"])
    }

    @MainActor
    @Test func refreshOpenReloadsThroughRuleSevenAndReplacesMessages() async {
        let runCount = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.contains("/messages") {
                runCount.value += 1
                let body: String
                if runCount.value == 1 {
                    body = #"{"session_id":"open-2","profile":"default","messages":[{"id":1,"role":"user","content":"first","timestamp":1}],"pagination":{"has_more":false,"next_cursor":null}}"#
                } else {
                    body = #"{"session_id":"open-2","profile":"default","messages":[{"id":2,"role":"assistant","content":"second","timestamp":2}],"pagination":{"has_more":false,"next_cursor":null}}"#
                }
                return FakeHTTP.reply(200, body: body, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let clock = TestBox(Date(timeIntervalSince1970: 10))
        let (live, _) = seeded(http: http, sockets: sockets, now: { clock.value })
        await live.openChat()
        #expect(live.messages.map(\.text) == ["first"])
        #expect(live.state == .showing(lastLoaded: Date(timeIntervalSince1970: 10)))
        clock.value = Date(timeIntervalSince1970: 20)
        await live.openChat()
        #expect(live.messages.map(\.text) == ["second"])
        #expect(live.state == .showing(lastLoaded: Date(timeIntervalSince1970: 20)))
        #expect(http.recorded.filter { $0.url.hasSuffix("/api/auth/ws-ticket") }.count == 2)
        #expect(http.recorded.filter { $0.url.contains("/messages") }.count == 2)
        #expect(sockets.sockets.count == 2)
        #expect(sockets.sockets.allSatisfy { $0.sent == [LiveTestData.lookupRequest] })
        #expect(sockets.sockets.allSatisfy { $0.closeCount == 1 })
    }
}
