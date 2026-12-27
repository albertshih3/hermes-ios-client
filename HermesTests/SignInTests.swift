import CryptoKit
import Foundation
import Testing
@testable import Hermes

struct SignInTests {
    private let defaultProviders = #"{"providers":[{"name":"basic","display_name":"Basic sign-in","supports_password":true}]}"#
    private let defaultToken = #"{"access_token":"access-1","refresh_token":"refresh-1","token_type":"Bearer","expires_at":1999999999,"provider":"basic","user_id":"user-1","unknown_key":"ignored"}"#

    @MainActor
    private func makeSignInSystem(
        providers: (Int, String, [String: String])? = nil,
        authorize: (@MainActor (URLRequest, String) async -> (Int, String, [String: String])?)? = nil,
        password: (@MainActor (URLRequest, String) -> (Int, String, [String: String]))? = nil,
        token: (@MainActor (URLRequest) -> (Int, String, [String: String]))? = nil,
        events: TestEventLog? = nil
    ) -> (FakeHTTP, FakeCredentialStore, FakeSockets, TestBox<String>) {
        let stateBox = TestBox("")
        let providersReply = providers ?? (200, defaultProviders, [:])
        let http = FakeHTTP(events: events) { request in
            let url = request.url!
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            let method = request.httpMethod ?? "GET"
            if method == "GET", components.path == "/api/auth/providers" {
                return FakeHTTP.reply(
                    providersReply.0,
                    body: providersReply.1,
                    headers: providersReply.2,
                    for: request
                )
            }
            if method == "GET", components.path == "/auth/native/authorize" {
                let state = components.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                stateBox.value = state
                if let authorize, let reply = await authorize(request, state) {
                    return FakeHTTP.reply(reply.0, body: reply.1, headers: reply.2, for: request)
                }
                return FakeHTTP.reply(302, headers: ["Location": "/login"], for: request)
            }
            if method == "POST", components.path == "/auth/password-login" {
                if let password {
                    let reply = password(request, stateBox.value)
                    return FakeHTTP.reply(reply.0, body: reply.1, headers: reply.2, for: request)
                }
                let next = "http://127.0.0.1/callback?code=code-1&state=\(stateBox.value)"
                return FakeHTTP.reply(200, body: "{\"ok\":true,\"next\":\"\(next)\"}", for: request)
            }
            if method == "POST", components.path == "/auth/native/token" {
                if let token {
                    let reply = token(request)
                    return FakeHTTP.reply(reply.0, body: reply.1, headers: reply.2, for: request)
                }
                return FakeHTTP.reply(
                    200,
                    body: self.defaultToken,
                    headers: ["X-Hermes-Login-Id": "login-1"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let store = FakeCredentialStore()
        let sockets = FakeSockets()
        return (http, store, sockets, stateBox)
    }

    @MainActor
    private func signIn(
        _ live: LiveSession,
        address: String = "chat.example",
        username: String = "user-a",
        password: String = "pw-a",
        cfID: String = "cf-id-a",
        cfSecret: String = "cf-secret-a"
    ) async {
        await live.signIn(
            addressText: address,
            username: username,
            password: password,
            cloudflareID: cfID,
            cloudflareSecret: cfSecret
        )
    }

    @MainActor
    @Test func fourStepsInOrderUseExactRequestsAndSaveOneItem() async throws {
        let (http, store, sockets, _) = makeSignInSystem()
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
        #expect(live.state == .notSignedIn)
        #expect(http.recorded.isEmpty)
        #expect(store.loadCount == 1)

        await signIn(live)

        #expect(live.state == .signedIn)
        #expect(live.saveWarning == nil)
        #expect(sockets.sockets.isEmpty)
        #expect(http.recorded.count == 4)
        #expect(store.saves.count == 1)

        let providers = http.recorded[0]
        #expect(providers.method == "GET")
        #expect(providers.url == "https://chat.example/api/auth/providers")
        #expect(providers.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(providers.header("CF-Access-Client-Secret") == "cf-secret-a")
        #expect(providers.header("Authorization") == nil)
        #expect(providers.body == nil)

        let authorize = http.recorded[1]
        #expect(authorize.method == "GET")
        #expect(authorize.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(authorize.header("CF-Access-Client-Secret") == "cf-secret-a")
        let authorizeComponents = try #require(URLComponents(string: authorize.url))
        #expect(authorizeComponents.path == "/auth/native/authorize")
        let authorizeItems = authorizeComponents.queryItems ?? []
        #expect(authorizeItems.map(\.name) == [
            "provider",
            "code_challenge",
            "code_challenge_method",
            "redirect_uri",
            "state"
        ])
        #expect(authorizeItems[0].value == "basic")
        #expect(authorizeItems[2].value == "S256")
        #expect(authorizeItems[3].value == "http://127.0.0.1/callback")
        #expect(authorize.url.contains("redirect_uri=http%3A%2F%2F127.0.0.1%2Fcallback"))
        let stateValue = try #require(authorizeItems[4].value)
        #expect(stateValue.count == 43)
        #expect(stateValue.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        let challenge = try #require(authorizeItems[1].value)

        let password = http.recorded[2]
        #expect(password.method == "POST")
        #expect(password.url == "https://chat.example/auth/password-login")
        #expect(password.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(password.header("CF-Access-Client-Secret") == "cf-secret-a")
        #expect(password.header("Content-Type") == "application/json")
        #expect(password.header("Authorization") == nil)
        #expect(password.body == #"{"provider":"basic","username":"user-a","password":"pw-a"}"#)

        let token = http.recorded[3]
        #expect(token.method == "POST")
        #expect(token.url == "https://chat.example/auth/native/token")
        #expect(token.header("CF-Access-Client-Id") == "cf-id-a")
        #expect(token.header("CF-Access-Client-Secret") == "cf-secret-a")
        #expect(token.header("Authorization") == nil)
        let tokenJSON = try #require(
            try JSONSerialization.jsonObject(with: Data((token.body ?? "").utf8)) as? [String: Any]
        )
        let verifier = try #require(tokenJSON["code_verifier"] as? String)
        #expect(tokenJSON["code"] as? String == "code-1")
        #expect(verifier.count == 43)
        #expect(verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        let expectedChallenge = Data(SHA256.hash(data: Data(verifier.utf8)))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(challenge == expectedChallenge)
        #expect(token.body == "{\"code\":\"code-1\",\"code_verifier\":\"\(verifier)\"}")

        let saved = try #require(store.saves.first)
        #expect(saved.origin == "https://chat.example")
        #expect(saved.cloudflareClientID == "cf-id-a")
        #expect(saved.cloudflareClientSecret == "cf-secret-a")
        #expect(saved.provider == "basic")
        #expect(saved.accessToken == "access-1")
        #expect(saved.refreshToken == "refresh-1")
        #expect(saved.loginID == "login-1")
        #expect(live.credentials == saved)
        #expect(live.prefillAddress == "https://chat.example")
        let savedJSON = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        #expect(!savedJSON.contains("pw-a"))
        #expect(savedJSON.contains("access-1"))
    }

    @MainActor
    @Test func providerSelectionUsesOnlyPasswordProviderOrBasic() async {
        let cases: [(String, String?)] = [
            (#"{"providers":[]}"#, nil),
            (#"{"providers":[{"name":"sso","supports_password":false}]}"#, nil),
            (#"{"providers":[{"name":"sso","supports_password":false},{"name":"other","supports_password":true}]}"#, "other"),
            (#"{"providers":[{"name":"sso","supports_password":true},{"name":"basic","supports_password":true}]}"#, "basic"),
            (#"{"providers":[{"name":"alpha","supports_password":true},{"name":"beta","supports_password":true}]}"#, nil)
        ]
        for (providers, expected) in cases {
            let (http, store, sockets, _) = makeSignInSystem(
                providers: (200, providers, [:])
            )
            let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
            await signIn(live)
            if let expected {
                #expect(live.state == .signedIn)
                #expect(http.recorded.count == 4)
                let password = http.recorded[2]
                #expect(password.body == #"{"provider":"\#(expected)","username":"user-a","password":"pw-a"}"#)
            } else {
                #expect(live.state == .failed(.unsupportedSignIn))
                #expect(http.recorded.count == 1)
                #expect(store.saves.isEmpty)
            }
        }
    }

    @MainActor
    @Test func passwordStatusMapsToFailureAndStopsBeforeToken() async {
        let cases: [(Int, LiveFailure)] = [
            (401, .wrongUsernameOrPassword),
            (429, .tooManyAttempts),
            (404, .unreadableReply),
            (400, .unreadableReply),
            (503, .unreadableReply)
        ]
        for (status, expected) in cases {
            let (http, store, sockets, _) = makeSignInSystem(
                password: { request, _ in
                    (status, #"{"detail":"synthetic"}"#, [:])
                }
            )
            let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
            await signIn(live)
            #expect(live.state == .failed(expected))
            #expect(expected.message == failureMessage(expected))
            #expect(!expected.message.contains("synthetic"))
            #expect(http.recorded.count == 3)
            #expect(http.recorded.allSatisfy { !$0.url.hasSuffix("/auth/native/token") })
            #expect(live.credentials == nil)
            #expect(store.saves.isEmpty)
        }
    }

    @MainActor
    @Test func passwordNextMustBeLoopbackCallbackWithMatchingState() async {
        let badNexts: [@MainActor (String) -> String] = [
            { _ in "/" },
            { state in "http://127.0.0.1/callback?code=code-1&state=wrong-\(state)" },
            { state in "https://127.0.0.1/callback?code=code-1&state=\(state)" },
            { state in "http://evil.example/callback?code=code-1&state=\(state)" },
            { state in "http://127.0.0.1/wrong?code=code-1&state=\(state)" },
            { state in "http://127.0.0.1:8080/callback?code=code-1&state=\(state)" },
            { state in "http://127.0.0.1/callback?state=\(state)" },
            { state in "http://127.0.0.1/callback?code=&state=\(state)" }
        ]
        for makeNext in badNexts {
            let (http, store, sockets, _) = makeSignInSystem(
                password: { _, state in
                    let next = makeNext(state)
                    let body = "{\"ok\":true,\"next\":\"\(next)\"}"
                    return (200, body, [:])
                }
            )
            let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
            await signIn(live)
            #expect(live.state == .failed(.unreadableReply))
            #expect(http.recorded.count == 3)
            #expect(store.saves.isEmpty)
        }
    }

    @MainActor
    @Test func malformedOrIncompleteTokenReplyIsUnreadableAndNotSaved() async {
        let badTokens = [
            #"{not json"#,
            #"{"access_token":"access-1","refresh_token":"refresh-1","token_type":"Bearer","expires_at":1,"provider":"basic"}"#,
            #"{"access_token":"","refresh_token":"refresh-1","token_type":"Bearer","expires_at":1,"provider":"basic","user_id":"u"}"#,
            #"{"access_token":"access-1","refresh_token":"refresh-1","token_type":"bearer","expires_at":1,"provider":"basic","user_id":"u"}"#,
            #"{"access_token":"access-1","refresh_token":"refresh-1","token_type":"Bearer","expires_at":"1","provider":"basic","user_id":"u"}"#,
            #"{"access_token":"access-1","refresh_token":"refresh-1","token_type":"Bearer","expires_at":1,"provider":"basic","user_id":7}"#
        ]
        for body in badTokens {
            let (http, store, sockets, _) = makeSignInSystem(
                token: { _ in (200, body, ["X-Hermes-Login-Id": "login-1"]) }
            )
            let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
            await signIn(live)
            #expect(live.state == .failed(.unreadableReply))
            #expect(http.recorded.count == 4)
            #expect(store.saves.isEmpty)
        }
    }

    @MainActor
    @Test func authorizeFollowsOneSameOriginPublicHostHop() async throws {
        let hopBox = TestBox(0)
        let (http, store, sockets, stateBox) = makeSignInSystem(
            authorize: { request, state in
                if hopBox.value == 0 {
                    hopBox.value = 1
                    let location = "https://chat.example/auth/native/authorize?provider=basic&code_challenge=abc&code_challenge_method=S256&redirect_uri=http%3A%2F%2F127.0.0.1%2Fcallback&state=\(state)&public_host_hop=1"
                    return (302, "", ["Location": location])
                }
                return (302, "", ["Location": "/login"])
            }
        )
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
        await signIn(live)
        #expect(live.state == .signedIn)
        #expect(http.recorded.count == 5)
        #expect(http.recorded[1].url.contains("/auth/native/authorize"))
        #expect(http.recorded[2].url.contains("public_host_hop=1"))
        #expect(http.recorded[2].url.hasPrefix("https://chat.example/auth/native/authorize?"))
        #expect(http.recorded[2].header("CF-Access-Client-Id") == "cf-id-a")
        #expect(stateBox.value.count == 43)
    }

    @MainActor
    @Test func authorizeRejectsPublicHostHopToAnotherOriginAndCloudflare() async {
        let cases: [(String, LiveFailure)] = [
            (
                "https://other.invalid/auth/native/authorize?provider=basic&public_host_hop=1",
                .wrongAddress
            ),
            (
                "https://team.cloudflareaccess.com/cdn-cgi/access/login",
                .cloudflareRefused
            ),
            (
                "https://chat.example/elsewhere",
                .unreadableReply
            )
        ]
        for (location, expected) in cases {
            let (http, store, sockets, _) = makeSignInSystem(
                authorize: { _, _ in
                    (302, "", ["Location": location])
                }
            )
            let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
            await signIn(live)
            #expect(live.state == .failed(expected))
            #expect(http.recorded.count == 2)
            #expect(http.recorded.allSatisfy { $0.url.hasPrefix("https://chat.example/") })
            #expect(store.saves.isEmpty)
        }
    }

    @MainActor
    @Test func cloudflareRefusalByRedirectOrNonJSON403() async {
        let redirectSystem = makeSignInSystem(
            providers: (403, "<html>not json</html>", [:])
        )
        let redirectLive = LiveSession(
            credentialStore: redirectSystem.1,
            http: redirectSystem.0,
            sockets: redirectSystem.2
        )
        await signIn(redirectLive)
        #expect(redirectLive.state == .failed(.cloudflareRefused))
        #expect(redirectSystem.0.recorded.count == 1)

        let json403 = makeSignInSystem(
            password: { _, _ in (403, #"{"detail":"forbidden"}"#, [:]) }
        )
        let jsonLive = LiveSession(
            credentialStore: json403.1,
            http: json403.0,
            sockets: json403.2
        )
        await signIn(jsonLive)
        #expect(jsonLive.state == .failed(.unreadableReply))
        #expect(json403.0.recorded.count == 3)

        let cfPassword = makeSignInSystem(
            password: { _, _ in (403, "<html>cloudflare</html>", [:]) }
        )
        let cfLive = LiveSession(
            credentialStore: cfPassword.1,
            http: cfPassword.0,
            sockets: cfPassword.2
        )
        await signIn(cfLive)
        #expect(cfLive.state == .failed(.cloudflareRefused))
        #expect(LiveFailure.cloudflareRefused.message == "Cloudflare Access blocked the request. Check the Client ID and Client Secret.")
    }

    @MainActor
    @Test func cloudflareValuesAreTrimmedUsedAlwaysAndMustBeComplete() async {
        let (http, store, sockets, _) = makeSignInSystem()
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
        await signIn(
            live,
            address: "  chat.example\n",
            password: "  pw with spaces  ",
            cfID: "\n cf-id-a \t",
            cfSecret: " cf-secret-a \n"
        )
        #expect(live.state == .signedIn)
        #expect(http.recorded.count == 4)
        #expect(http.recorded.allSatisfy { $0.header("CF-Access-Client-Id") == "cf-id-a" })
        #expect(http.recorded.allSatisfy { $0.header("CF-Access-Client-Secret") == "cf-secret-a" })
        #expect(http.recorded[2].body?.contains(#""password":"  pw with spaces  ""#) == true)
        #expect(store.saves.first?.cloudflareClientID == "cf-id-a")
        #expect(store.saves.first?.cloudflareClientSecret == "cf-secret-a")
        #expect(live.prefillAddress == "https://chat.example")
        #expect(live.prefillCloudflare == CloudflareAccess(clientID: "cf-id-a", clientSecret: "cf-secret-a"))

        for (id, secret) in [("cf-id-a", "   "), ("  ", "cf-secret-a")] {
            let partial = makeSignInSystem()
            let partialLive = LiveSession(
                credentialStore: partial.1,
                http: partial.0,
                sockets: partial.2
            )
            await signIn(partialLive, cfID: id, cfSecret: secret)
            #expect(partialLive.state == .failed(.cloudflareTokenIncomplete))
            #expect(LiveFailure.cloudflareTokenIncomplete.message == "Enter both the Cloudflare Client ID and Cloudflare Client Secret.")
            #expect(partial.0.recorded.isEmpty)
            #expect(partial.1.saves.isEmpty)
            #expect(partialLive.hasAttemptedNetwork == false)
        }
    }

    @MainActor
    @Test func cancelSignInWhileStepOneIsHeldSendsNoFurtherStepAndSavesNothing() async {
        let gate = TestBox(false)
        let started = TestBox(false)
        let http = FakeHTTP { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            if components.path == "/api/auth/providers" {
                started.value = true
                while !gate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(200, body: self.defaultProviders, for: request)
            }
            return FakeHTTP.reply(500, body: "{}", for: request)
        }
        let store = FakeCredentialStore()
        let live = LiveSession(credentialStore: store, http: http, sockets: FakeSockets())
        let task = Task { await signIn(live) }
        await waitUntil { started.value }
        live.cancelSignIn()
        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
        gate.value = true
        await task.value
        #expect(http.recorded.count == 1)
        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
        #expect(store.saves.isEmpty)
        #expect(store.stored == nil)
        #expect(live.saveWarning == nil)
    }

    @MainActor
    @Test func cancelSignInWhileStepFourIsHeldSavesNothing() async {
        let tokenGate = TestBox(false)
        let tokenStarted = TestBox(false)
        let stateBox = TestBox("")
        let http = FakeHTTP { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let method = request.httpMethod ?? "GET"
            if method == "GET", components.path == "/api/auth/providers" {
                return FakeHTTP.reply(200, body: self.defaultProviders, for: request)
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
                tokenStarted.value = true
                while !tokenGate.value {
                    await Task.yield()
                }
                return FakeHTTP.reply(
                    200,
                    body: self.defaultToken,
                    headers: ["X-Hermes-Login-Id": "login-1"],
                    for: request
                )
            }
            return FakeHTTP.reply(404, body: "{}", for: request)
        }
        let store = FakeCredentialStore()
        let live = LiveSession(credentialStore: store, http: http, sockets: FakeSockets())
        let task = Task { await signIn(live) }
        await waitUntil { tokenStarted.value }
        #expect(http.recorded.count == 4)
        live.cancelSignIn()
        #expect(live.state == .notSignedIn)
        tokenGate.value = true
        await task.value
        #expect(http.recorded.count == 4)
        #expect(live.state == .notSignedIn)
        #expect(live.credentials == nil)
        #expect(store.saves.isEmpty)
        #expect(store.stored == nil)
        #expect(live.saveWarning == nil)
    }

    @MainActor
    @Test func refusedAddressNeverTouchesNetwork() async {
        let (http, store, sockets, _) = makeSignInSystem()
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
        for address in ["http://chat.example", "ftp://chat.example", "user@chat.example", "chat example"] {
            await signIn(live, address: address)
            #expect(live.state == .failed(.addressRefused))
            #expect(http.recorded.isEmpty)
            #expect(live.hasAttemptedNetwork == false)
            #expect(store.saves.isEmpty)
        }
    }

    @MainActor
    @Test func transportErrorsMapToUnreachableAndTimedOut() async {
        for (error, expected) in [
            (URLError(.cannotConnectToHost), LiveFailure.serverUnreachable),
            (URLError(.timedOut), LiveFailure.timedOut)
        ] {
            let http = FakeHTTP { _ in throw error }
            let store = FakeCredentialStore()
            let sockets = FakeSockets()
            let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
            await signIn(live)
            #expect(live.state == .failed(expected))
            #expect(http.recorded.count == 1)
            #expect(live.credentials == nil)
        }
    }

    @MainActor
    @Test func saveFailureStillSignsInAndWarnsWithoutSecrets() async {
        let (http, store, sockets, _) = makeSignInSystem()
        store.saveError = FakeHTTPError()
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
        await signIn(live)
        #expect(live.state == .signedIn)
        #expect(live.credentials?.accessToken == "access-1")
        #expect(store.saves.isEmpty)
        let warning = live.saveWarning ?? ""
        #expect(!warning.isEmpty)
        #expect(!warning.contains("access-1"))
        #expect(!warning.contains("refresh-1"))
        #expect(!warning.contains("pw-a"))
        #expect(!warning.contains("cf-secret-a"))
    }

    @MainActor
    @Test func doubleTapStartsOnlyOneSignInFlow() async {
        let (http, store, sockets, _) = makeSignInSystem()
        let live = LiveSession(credentialStore: store, http: http, sockets: sockets)
        async let first: Void = signIn(live)
        async let second: Void = signIn(live)
        _ = await (first, second)
        #expect(live.state == .signedIn)
        #expect(http.recorded.count == 4)
        #expect(store.saves.count == 1)
    }

    @MainActor
    @Test func secretTypesRedactDescriptionDebugDescriptionReflectingAndDump() {
        let credentials = LiveTestData.credentials(
            accessToken: "access-secret",
            refreshToken: "refresh-secret",
            loginID: "login-secret"
        )
        let cloudflare = CloudflareAccess(clientID: "cf-id-secret", clientSecret: "cf-client-secret")
        let secrets = [
            "access-secret",
            "refresh-secret",
            "login-secret",
            "cf-id-secret",
            "cf-client-secret"
        ]
        for value in [String(describing: credentials), String(reflecting: credentials)] {
            #expect(value.contains("redacted"))
            for secret in secrets {
                #expect(!value.contains(secret))
            }
        }
        #expect(String(describing: cloudflare).contains("redacted"))
        #expect(String(reflecting: cloudflare).contains("redacted"))
        for secret in ["cf-id-secret", "cf-client-secret"] {
            #expect(!String(describing: cloudflare).contains(secret))
            #expect(!String(reflecting: cloudflare).contains(secret))
        }
        var dumpOutput = ""
        dump(credentials, to: &dumpOutput)
        for secret in secrets {
            #expect(!dumpOutput.contains(secret))
        }
        var cloudflareDump = ""
        dump(cloudflare, to: &cloudflareDump)
        #expect(!cloudflareDump.contains("cf-id-secret"))
        #expect(!cloudflareDump.contains("cf-client-secret"))

        let response = HTTPResponse(
            status: 200,
            headerFields: ["X-Hermes-Login-Id": "login-secret"],
            data: Data(#"{"access_token":"access-secret"}"#.utf8),
            url: URL(string: "https://chat.example/api")
        )
        for value in [String(describing: response), String(reflecting: response)] {
            #expect(value.contains("redacted"))
            #expect(!value.contains("access-secret"))
            #expect(!value.contains("login-secret"))
        }
        var responseDump = ""
        dump(response, to: &responseDump)
        #expect(!responseDump.contains("access-secret"))
        #expect(!responseDump.contains("login-secret"))
    }

    private func failureMessage(_ failure: LiveFailure) -> String {
        failure.message
    }
}
