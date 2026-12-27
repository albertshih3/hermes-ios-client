import Foundation
import Testing
@testable import Hermes

struct LiveAppModelTests {
    @MainActor
    private func productionModel(
        store: FakeCredentialStore,
        http: FakeHTTP,
        sockets: FakeSockets,
        timeout: Duration = .seconds(20),
        now: @escaping () -> Date = Date.init
    ) -> AppModel {
        AppModel(
            configuration: LaunchConfiguration(mode: .productionDisconnected),
            credentialStore: store,
            http: http,
            sockets: sockets,
            lookupTimeout: timeout,
            now: now
        )
    }

    @MainActor
    private func makeSignInHTTP(
        events: TestEventLog? = nil,
        passwordStatus: Int = 200,
        tokenStatus: Int = 200
    ) -> (FakeHTTP, TestBox<String>) {
        let stateBox = TestBox("")
        let http = FakeHTTP(events: events) { request in
            let url = request.url!
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            let method = request.httpMethod ?? "GET"
            if method == "GET", components.path == "/api/auth/providers" {
                return FakeHTTP.reply(
                    200,
                    body: #"{"providers":[{"name":"basic","display_name":"Basic","supports_password":true}]}"#,
                    for: request
                )
            }
            if method == "GET", components.path == "/auth/native/authorize" {
                stateBox.value = components.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return FakeHTTP.reply(302, headers: ["Location": "/login"], for: request)
            }
            if method == "POST", components.path == "/auth/password-login" {
                if passwordStatus != 200 {
                    return FakeHTTP.reply(passwordStatus, body: #"{"detail":"synthetic"}"#, for: request)
                }
                let next = "http://127.0.0.1/callback?code=code-1&state=\(stateBox.value)"
                return FakeHTTP.reply(200, body: "{\"ok\":true,\"next\":\"\(next)\"}", for: request)
            }
            if method == "POST", components.path == "/auth/native/token" {
                if tokenStatus != 200 {
                    return FakeHTTP.reply(tokenStatus, body: "{}", for: request)
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"access_token":"access-1","refresh_token":"refresh-1","token_type":"Bearer","expires_at":1999999999,"provider":"basic","user_id":"user-1"}"#,
                    headers: ["X-Hermes-Login-Id": "login-1"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        return (http, stateBox)
    }

    @MainActor
    @Test func defaultInitDoesNotTouchNetworkOrKeychain() {
        let model = AppModel()
        #expect(model.live.state == .notSignedIn)
        #expect(model.isSignedIn == false)
        #expect(model.chat.connection == .disconnected)
        #expect(model.chat.messages.isEmpty)
        #expect(model.chat.draft.isEmpty)
        #expect(model.live.hasAttemptedNetwork == false)
        #expect(model.headerTitle == "Not connected")
        #expect(model.drawerSubtitle == "Not connected")
        #expect(model.drawerFooterText == "No connection was attempted.")
        #expect(model.headerShowsReadOnly == false)
        #expect(model.composerPlaceholder == "Not connected")
    }

    @MainActor
    @Test func fixtureModeIsUnchangedAndNeverTouchesStoreOrNetwork() {
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let http = FakeHTTP { request in
            FakeHTTP.reply(500, for: request)
        }
        let sockets = FakeSockets()
        let model = AppModel(
            configuration: LaunchConfiguration(mode: .debugFixtures(FixtureLaunchOptions())),
            credentialStore: store,
            http: http,
            sockets: sockets
        )
        #expect(model.isFixtureMode)
        #expect(model.isSignedIn == false)
        #expect(store.loadCount == 0)
        #expect(http.recorded.isEmpty)
        #expect(sockets.sockets.isEmpty)
        #expect(model.activeAgentID == "agent-hermes")
        #expect(model.chat.connection == .fixtureOffline)
        #expect(model.chat.messages.count == 3)
        #expect(model.drawerFooterText == "Fixture runs stay on this device. Nothing connects to a live service.")
        model.openConnectSheet()
        #expect(model.isConnectSheetPresented == false)
        model.updateDraft("hello fixture")
        model.sendDraft()
        #expect(model.chat.messages.count == 4)
        #expect(http.recorded.isEmpty)
    }

    @MainActor
    @Test func savedSignInLaunchesSignedInWithoutConnectingAndOpenChatShowsReadOnlyHistory() async {
        let events = TestEventLog()
        let http = FakeHTTP(events: events, handler: LiveTestData.openChatHandler(events: events))
        let sockets = FakeSockets(events: events) { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let fixedDate = Date(timeIntervalSince1970: 7000)
        let model = productionModel(store: store, http: http, sockets: sockets, now: { fixedDate })
        #expect(model.isSignedIn)
        #expect(model.liveState == .signedIn)
        #expect(model.headerTitle == "Hermes")
        #expect(model.headerShowsReadOnly)
        #expect(model.drawerSubtitle == "Signed in")
        #expect(model.drawerFooterText == "Read-only. Messages are not sent.")
        #expect(http.recorded.isEmpty)
        #expect(sockets.sockets.isEmpty)
        #expect(model.chat.connection == .liveReadOnly)
        #expect(model.chat.messages.isEmpty)
        #expect(model.hasLoadedLiveHistory == false)

        model.openDrawer()
        await model.openLiveChat()
        #expect(model.isDrawerOpen == false)
        #expect(model.hasLoadedLiveHistory)
        #expect(model.liveState == .showing(lastLoaded: fixedDate))
        #expect(model.liveLastLoadedText != nil)
        #expect(model.chat.messages.map(\.id) == ["hermes-1", "hermes-2"])
        #expect(model.chat.messages.allSatisfy { $0.delivery == .delivered })
        #expect(model.chat.connection == .liveReadOnly)
        #expect(model.headerTitle == "Hermes")
        #expect(model.headerShowsReadOnly)
        #expect(model.composerPlaceholder == "Read-only")
        #expect(model.composerPlaceholder(isAccessibilitySize: true) == "Read-only")
        let sentBefore = sockets.sockets[0].sent

        model.updateDraft("a message")
        model.sendDraft()
        #expect(model.notice == "Sending isn't available yet. This is read-only.")
        #expect(model.chat.inlineNotice == "Sending isn't available yet. This is read-only.")
        #expect(model.chat.draft == "a message")
        #expect(model.chat.messages.map(\.id) == ["hermes-1", "hermes-2"])
        #expect(sockets.sockets[0].sent == sentBefore)
        #expect(sockets.sockets[0].sent.count == 1)
    }

    @MainActor
    @Test func connectSheetSuccessAndInlineFailure() async {
        let (http, _) = makeSignInHTTP()
        let store = FakeCredentialStore()
        let sockets = FakeSockets()
        let model = productionModel(store: store, http: http, sockets: sockets)
        model.openConnectSheet()
        #expect(model.isConnectSheetPresented)
        await model.connect(
            address: "chat.example",
            username: "user-a",
            password: "pw-a",
            cloudflareID: "cf-id-a",
            cloudflareSecret: "cf-secret-a"
        )
        #expect(model.isSignedIn)
        #expect(model.signInFailure == nil)
        #expect(model.isConnectSheetPresented == false)
        #expect(model.headerTitle == "Hermes")
        #expect(store.saves.count == 1)

        let (badHTTP, _) = makeSignInHTTP(passwordStatus: 401)
        let badStore = FakeCredentialStore()
        let badModel = productionModel(store: badStore, http: badHTTP, sockets: FakeSockets())
        badModel.openConnectSheet()
        await badModel.connect(
            address: "chat.example",
            username: "user-a",
            password: "wrong",
            cloudflareID: "",
            cloudflareSecret: ""
        )
        #expect(badModel.isSignedIn == false)
        #expect(badModel.isConnectSheetPresented)
        #expect(badModel.signInFailure == .wrongUsernameOrPassword)
        #expect(badModel.signInFailure?.message == "Wrong username or password.")
        #expect(badStore.saves.isEmpty)
        #expect(badHTTP.recorded.count == 3)
    }

    @MainActor
    @Test func connectRefusedAddressShowsInlineErrorWithoutNetwork() async {
        let (http, _) = makeSignInHTTP()
        let store = FakeCredentialStore()
        let model = productionModel(store: store, http: http, sockets: FakeSockets())
        model.openConnectSheet()
        await model.connect(
            address: "http://chat.example",
            username: "user-a",
            password: "pw-a",
            cloudflareID: "",
            cloudflareSecret: ""
        )
        #expect(model.signInFailure == .addressRefused)
        #expect(model.isConnectSheetPresented)
        #expect(model.isSignedIn == false)
        #expect(http.recorded.isEmpty)
        #expect(LiveFailure.addressRefused.message == model.signInFailure?.message)
    }

    @MainActor
    @Test func loadEarlierFailureKeepsMessagesAndSetsNoticeThenSuccessPrepends() async {
        let cursorState = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.contains("/messages") {
                if url.contains("before_cursor=cursor-1") {
                    cursorState.value += 1
                    if cursorState.value == 1 {
                        return FakeHTTP.reply(500, body: "{}", for: request)
                    }
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":0,"role":"user","content":"older","timestamp":0}],"pagination":{"has_more":false,"next_cursor":null}}"#,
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
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let model = productionModel(store: store, http: http, sockets: sockets)
        await model.openLiveChat()
        #expect(model.chat.messages.map(\.id) == ["hermes-2"])
        #expect(model.canLoadEarlier)

        await model.loadEarlierMessages()
        #expect(model.chat.messages.map(\.id) == ["hermes-2"])
        #expect(model.notice == "The server’s reply couldn’t be read.")
        #expect(model.chat.inlineNotice == "The server’s reply couldn’t be read.")
        #expect(model.canLoadEarlier)

        await model.loadEarlierMessages()
        #expect(model.chat.messages.map(\.id) == ["hermes-0", "hermes-2"])
        #expect(model.notice == nil)
        #expect(model.canLoadEarlier == false)
    }

    @MainActor
    @Test func refreshReloadsThroughRuleSevenAndReplacesMessages() async {
        let historyCount = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.contains("/messages") {
                historyCount.value += 1
                let body: String
                if historyCount.value == 1 {
                    body = #"{"session_id":"open-2","profile":"default","messages":[{"id":1,"role":"user","content":"one","timestamp":1}],"pagination":{"has_more":false,"next_cursor":null}}"#
                } else {
                    body = #"{"session_id":"open-2","profile":"default","messages":[{"id":2,"role":"assistant","content":"two","timestamp":2}],"pagination":{"has_more":false,"next_cursor":null}}"#
                }
                return FakeHTTP.reply(200, body: body, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let clock = TestBox(Date(timeIntervalSince1970: 100))
        let model = productionModel(
            store: store,
            http: http,
            sockets: sockets,
            now: { clock.value }
        )
        await model.openLiveChat()
        #expect(model.chat.messages.map(\.text) == ["one"])
        clock.value = Date(timeIntervalSince1970: 200)
        model.openDrawer()
        await model.refreshLiveChat()
        #expect(model.isDrawerOpen == false)
        #expect(model.chat.messages.map(\.text) == ["two"])
        #expect(model.liveState == .showing(lastLoaded: Date(timeIntervalSince1970: 200)))
        #expect(sockets.sockets.count == 2)
        #expect(sockets.sockets.allSatisfy { $0.sent == [LiveTestData.lookupRequest] })
        #expect(sockets.sockets.allSatisfy { $0.closeCount == 1 })
    }

    @MainActor
    @Test func signOutClearsImmediatelyBeforeLogoutAndKeepsOnlyAddressPrefill() async {
        let logoutGate = TestBox(false)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.contains("/messages") {
                return FakeHTTP.reply(200, body: LiveTestData.historyPage, for: request)
            }
            if url.hasSuffix("/auth/native/logout") {
                while !logoutGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(200, body: "{}", for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let model = productionModel(store: store, http: http, sockets: sockets)
        await model.openLiveChat()
        #expect(model.chat.messages.count == 2)
        model.updateDraft("draft to clear")
        let task = Task { await model.signOut() }
        await waitUntil { store.deleteCount == 1 }
        #expect(model.isSignedIn == false)
        #expect(model.live.credentials == nil)
        #expect(model.chat.messages.isEmpty)
        #expect(model.chat.draft.isEmpty)
        #expect(model.notice == nil)
        #expect(model.chat.inlineNotice == nil)
        #expect(model.chat.connection == .disconnected)
        #expect(model.headerTitle == "Not connected")
        #expect(model.headerShowsReadOnly == false)
        #expect(model.drawerFooterText == "Signed out. Nothing is connected.")
        #expect(model.live.prefillAddress == "https://chat.example")
        #expect(model.live.prefillCloudflare == nil)
        logoutGate.value = true
        await task.value
        #expect(model.isSignedIn == false)
        #expect(model.chat.messages.isEmpty)
        #expect(model.chat.draft.isEmpty)
    }

    @MainActor
    @Test func closeConnectSheetCancelsHeldSignInWithoutNetworkOrSave() async {
        let gate = TestBox(false)
        let started = TestBox(false)
        let http = FakeHTTP { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            if components.path == "/api/auth/providers" {
                started.value = true
                while !gate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"providers":[{"name":"basic","display_name":"Basic","supports_password":true}]}"#,
                    for: request
                )
            }
            return FakeHTTP.reply(500, body: "{}", for: request)
        }
        let store = FakeCredentialStore()
        let model = productionModel(store: store, http: http, sockets: FakeSockets())
        model.openConnectSheet()
        let task = Task {
            await model.connect(
                address: "chat.example",
                username: "user-a",
                password: "pw-a",
                cloudflareID: "",
                cloudflareSecret: ""
            )
        }
        await waitUntil { started.value }
        model.closeConnectSheet()
        #expect(model.isConnectSheetPresented == false)
        #expect(model.isSigningIn == false)
        #expect(model.live.state == .notSignedIn)
        gate.value = true
        await task.value
        #expect(http.recorded.count == 1)
        #expect(store.saves.isEmpty)
        #expect(model.isSignedIn == false)
        #expect(model.live.state == .notSignedIn)
        #expect(model.signInFailure == nil)
    }

    @MainActor
    @Test func saveWarningIsShownAsNoticeAfterSignInAndRefreshSaveFailure() async {
        let (signInHTTP, _) = makeSignInHTTP()
        let signInStore = FakeCredentialStore()
        signInStore.saveError = FakeHTTPError()
        let signInModel = productionModel(
            store: signInStore,
            http: signInHTTP,
            sockets: FakeSockets()
        )
        signInModel.openConnectSheet()
        await signInModel.connect(
            address: "chat.example",
            username: "user-a",
            password: "pw-a",
            cloudflareID: "cf-id-a",
            cloudflareSecret: "cf-secret-a"
        )
        #expect(signInModel.isSignedIn)
        #expect(signInStore.saves.isEmpty)
        let signInWarning = signInModel.live.saveWarning ?? ""
        #expect(!signInWarning.isEmpty)
        #expect(signInModel.notice == signInWarning)
        #expect(signInModel.chat.inlineNotice == signInWarning)
        #expect(!signInWarning.contains("pw-a"))
        #expect(!signInWarning.contains("access-1"))

        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer access-2" {
                    return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
                }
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
            if request.httpMethod == "GET", url.contains("/messages") {
                return FakeHTTP.reply(200, body: LiveTestData.historyPage, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let refreshStore = FakeCredentialStore(stored: LiveTestData.credentials())
        refreshStore.saveError = FakeHTTPError()
        let model = productionModel(store: refreshStore, http: http, sockets: sockets)
        await model.openLiveChat()
        #expect(model.liveState != .opening)
        #expect(model.isShowingLiveHistory)
        #expect(model.live.credentials?.accessToken == "access-2")
        #expect(refreshStore.saves.isEmpty)
        let refreshWarning = model.live.saveWarning ?? ""
        #expect(!refreshWarning.isEmpty)
        #expect(model.notice == refreshWarning)
        #expect(model.chat.inlineNotice == refreshWarning)
    }

    @MainActor
    @Test func successfulOpenAndLoadClearFailureNoticesEvenWithSaveWarning() async {
        let failOpen = TestBox(false)
        let failEarlier = TestBox(false)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                if failOpen.value {
                    return FakeHTTP.reply(500, body: "{}", for: request)
                }
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer access-2" {
                    return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
                }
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
            if request.httpMethod == "GET", url.contains("/messages") {
                if url.contains("before_cursor=c1") {
                    if failEarlier.value {
                        return FakeHTTP.reply(500, body: "{}", for: request)
                    }
                    return FakeHTTP.reply(
                        200,
                        body: #"{"session_id":"open-2","profile":"default","messages":[{"id":0,"role":"user","content":"older","timestamp":0}],"pagination":{"has_more":false,"next_cursor":null}}"#,
                        for: request
                    )
                }
                return FakeHTTP.reply(
                    200,
                    body: #"{"session_id":"open-2","profile":"default","messages":[{"id":2,"role":"assistant","content":"recent","timestamp":2}],"pagination":{"has_more":true,"next_cursor":"c1"}}"#,
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        store.saveError = FakeHTTPError()
        let model = productionModel(store: store, http: http, sockets: sockets)

        await model.openLiveChat()
        #expect(model.isShowingLiveHistory)
        let warning = model.live.saveWarning ?? ""
        #expect(!warning.isEmpty)
        #expect(model.notice == warning)

        await model.openLiveChat()
        #expect(model.isShowingLiveHistory)
        #expect(model.notice == warning)

        model.dismissNotice()
        #expect(model.notice == nil)
        failOpen.value = true
        await model.openLiveChat()
        #expect(model.notice == LiveFailure.unreadableReply.message)
        #expect(model.chat.inlineNotice == LiveFailure.unreadableReply.message)

        failOpen.value = false
        await model.openLiveChat()
        #expect(model.isShowingLiveHistory)
        #expect(model.notice == nil)
        #expect(model.chat.inlineNotice == nil)

        failEarlier.value = true
        await model.loadEarlierMessages()
        #expect(model.notice == LiveFailure.unreadableReply.message)
        #expect(model.chat.inlineNotice == LiveFailure.unreadableReply.message)

        failEarlier.value = false
        await model.loadEarlierMessages()
        #expect(model.chat.messages.map(\.id) == ["hermes-0", "hermes-2"])
        #expect(model.notice == nil)
        #expect(model.chat.inlineNotice == nil)
        #expect(model.live.saveWarning == warning)
    }

    @MainActor
    @Test func signInEndedDuringRefreshClearsSecretsMessagesAndDraft() async {
        let refreshStage = TestBox(0)
        let http = FakeHTTP { request in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: LiveTestData.wsTicketBody, for: request)
            }
            if url.contains("/messages") {
                if refreshStage.value == 0 {
                    return FakeHTTP.reply(200, body: LiveTestData.historyPage, for: request)
                }
                return FakeHTTP.reply(401, body: #"{"detail":"expired"}"#, for: request)
            }
            if url.hasSuffix("/auth/native/refresh") {
                return FakeHTTP.reply(401, body: #"{"error":"session_expired"}"#, for: request)
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let sockets = FakeSockets { _, socket in
            socket.incoming = [LiveTestData.readyFrame, LiveTestData.lookupReply]
        }
        let store = FakeCredentialStore(stored: LiveTestData.credentials())
        let model = productionModel(store: store, http: http, sockets: sockets)
        await model.openLiveChat()
        #expect(model.chat.messages.count == 2)
        model.updateDraft("draft")
        refreshStage.value = 1

        await model.openLiveChat()

        #expect(model.liveState == .failed(.signInEnded))
        #expect(model.liveFailure == .signInEnded)
        #expect(model.isSignedIn == false)
        #expect(model.chat.messages.isEmpty)
        #expect(model.chat.draft.isEmpty)
        #expect(model.notice == "Your sign-in ended. Sign in again.")
        #expect(model.chat.connection == .disconnected)
        #expect(store.stored == nil)
        #expect(store.deleteCount == 1)
        #expect(model.live.prefillAddress == "https://chat.example")
        #expect(model.live.prefillCloudflare == LiveTestData.cloudflare)
        model.updateDraft("after")
        model.sendDraft()
        #expect(model.notice == "Not connected. Nothing was sent.")
    }
}
