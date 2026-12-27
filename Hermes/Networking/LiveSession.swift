import CryptoKit
import Foundation
import Observation

/// Owns the live sign-in, read-only history and best-effort refresh/logout.
/// Nothing touches the network at init; sockets are closed on every path and
/// results from older taps or after sign-out are dropped.
@MainActor
@Observable
final class LiveSession {
    private(set) var state: LiveState = .notSignedIn
    private(set) var messages: [ChatMessage] = []
    private(set) var hasMoreEarlier = false
    private(set) var nextCursor: String?
    private(set) var lastLoadedAt: Date?
    private(set) var earlierFailure: LiveFailure?
    private(set) var isLoadingEarlier = false
    private(set) var saveWarning: String?
    private(set) var prefillAddress: String?
    private(set) var prefillCloudflare: CloudflareAccess?
    private(set) var credentials: StoredCredentials?
    private(set) var hasAttemptedNetwork = false

    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let store: any CredentialStore
    @ObservationIgnored private let injectedHTTP: (any HTTPTransport)?
    @ObservationIgnored private let injectedSockets: (any SocketProvider)?
    @ObservationIgnored private let lookupTimeout: Duration
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var lazyURLSessionClient: URLSessionClient?
    @ObservationIgnored private var currentAddress: ServerAddress?
    @ObservationIgnored private var currentCloudflare: CloudflareAccess?
    @ObservationIgnored private var currentOpenID: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var signInGeneration = 0
    @ObservationIgnored private var flowActive = false
    @ObservationIgnored private var flowTask: Task<OpenOutcome, Never>?
    @ObservationIgnored private var activeSocket: (any SocketConnection)?
    @ObservationIgnored private var refreshTask: Task<RefreshOutcome, Never>?
    @ObservationIgnored private var refreshTaskID: UUID?

    private static let saveFailureMessage = "Signed in, but this sign-in couldn’t be saved on this device."

    init(
        credentialStore: any CredentialStore = InMemoryCredentialStore(),
        http: (any HTTPTransport)? = nil,
        sockets: (any SocketProvider)? = nil,
        lookupTimeout: Duration = .seconds(20),
        now: @escaping () -> Date = Date.init
    ) {
        self.store = credentialStore
        self.injectedHTTP = http
        self.injectedSockets = sockets
        self.lookupTimeout = lookupTimeout
        self.now = now
        loadStoredCredentials()
    }

    var isSignedIn: Bool {
        credentials != nil
    }

    var isShowingHistory: Bool {
        if case .showing = state { return true }
        return false
    }

    var failure: LiveFailure? {
        if case .failed(let failure) = state { return failure }
        return nil
    }

    var isOpenFlowActive: Bool {
        flowActive
    }

    // MARK: - Credential loading

    private func loadStoredCredentials() {
        guard let stored = try? store.load(),
              let address = ServerAddress.parse(stored.origin)
        else { return }
        credentials = stored
        currentAddress = address
        currentCloudflare = stored.cloudflare
        prefillAddress = stored.origin
        prefillCloudflare = stored.cloudflare
        state = .signedIn
    }

    // MARK: - Lazy real transport

    private func lazyClient() -> URLSessionClient {
        if lazyURLSessionClient == nil { lazyURLSessionClient = URLSessionClient() }
        return lazyURLSessionClient!
    }

    private func transport() -> any HTTPTransport {
        injectedHTTP ?? lazyClient()
    }

    private func socketProvider() -> any SocketProvider {
        injectedSockets ?? lazyClient()
    }

    private func originClient(
        address: ServerAddress,
        cloudflare: CloudflareAccess?
    ) -> OriginClient {
        OriginClient(address: address, cloudflare: cloudflare, transport: transport())
    }

    private func currentOriginClient() -> OriginClient? {
        guard let address = currentAddress else { return nil }
        return originClient(address: address, cloudflare: currentCloudflare)
    }

    private func dropURLSession() {
        lazyURLSessionClient?.invalidate()
        lazyURLSessionClient = nil
    }

    // MARK: - Sign-in

    func signIn(
        addressText: String,
        username: String,
        password: String,
        cloudflareID: String,
        cloudflareSecret: String
    ) async {
        guard state != .signingIn, credentials == nil else { return }
        generation += 1
        signInGeneration += 1
        let gen = generation
        flowActive = false
        flowTask?.cancel()
        flowTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        saveWarning = nil
        earlierFailure = nil
        isLoadingEarlier = false
        state = .signingIn
        notify()
        dropURLSession()

        let trimmedAddress = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCloudflareID = cloudflareID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCloudflareSecret = cloudflareSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        prefillAddress = trimmedAddress
        guard let address = ServerAddress.parse(trimmedAddress) else {
            guard gen == generation else { return }
            prefillCloudflare = nil
            state = .failed(.addressRefused)
            notify()
            return
        }
        prefillAddress = address.origin
        guard trimmedCloudflareID.isEmpty == trimmedCloudflareSecret.isEmpty else {
            guard gen == generation else { return }
            prefillCloudflare = nil
            state = .failed(.cloudflareTokenIncomplete)
            notify()
            return
        }
        let cloudflare = CloudflareAccess.make(
            clientID: trimmedCloudflareID,
            clientSecret: trimmedCloudflareSecret
        )
        prefillCloudflare = cloudflare
        hasAttemptedNetwork = true
        let client = originClient(address: address, cloudflare: cloudflare)

        do {
            let stored = try await runSignIn(
                client: client,
                address: address,
                cloudflare: cloudflare,
                username: username,
                password: password,
                gen: gen
            )
            guard gen == generation else { return }
            do {
                try store.save(stored)
                saveWarning = nil
            } catch {
                saveWarning = Self.saveFailureMessage
            }
            credentials = stored
            currentAddress = address
            currentCloudflare = cloudflare
            prefillAddress = address.origin
            prefillCloudflare = cloudflare
            messages = []
            hasMoreEarlier = false
            nextCursor = nil
            lastLoadedAt = nil
            currentOpenID = nil
            state = .signedIn
            notify()
        } catch let failure as LiveFailure {
            guard gen == generation else { return }
            state = .failed(failure)
            notify()
            dropURLSession()
        } catch {
            guard gen == generation else { return }
            state = .failed(.serverUnreachable)
            notify()
            dropURLSession()
        }
    }

    func cancelSignIn() {
        guard state == .signingIn else { return }
        generation += 1
        signInGeneration += 1
        saveWarning = nil
        clearSessionData()
        prefillCloudflare = nil
        state = .notSignedIn
        notify()
        dropURLSession()
    }

    private func clearSessionData() {
        credentials = nil
        currentAddress = nil
        currentCloudflare = nil
        messages = []
        hasMoreEarlier = false
        nextCursor = nil
        lastLoadedAt = nil
        earlierFailure = nil
        isLoadingEarlier = false
        currentOpenID = nil
    }

    private struct TokenReply: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let accessToken: String
        let refreshToken: String
        let provider: String
        let loginID: String?

        var description: String { "TokenReply(redacted)" }
        var debugDescription: String { "TokenReply(redacted)" }
        var customMirror: Mirror {
            Mirror(self, unlabeledChildren: ["TokenReply(redacted)"], displayStyle: .struct)
        }
    }

    private func runSignIn(
        client: OriginClient,
        address: ServerAddress,
        cloudflare: CloudflareAccess?,
        username: String,
        password: String,
        gen: Int
    ) async throws -> StoredCredentials {
        // Step 1: providers.
        let providersHTTP = try await client.send(method: "GET", path: "/api/auth/providers")
        guard gen == generation else { throw LiveFailure.signInEnded }
        if let failure = commonFailure(providersHTTP, address: address) { throw failure }
        guard providersHTTP.status == 200 else { throw LiveFailure.unreadableReply }
        let provider = try parseProviders(providersHTTP.data)

        // Step 2: native authorize (with at most one same-origin public host hop).
        let verifier = Self.randomBase64URL()
        let stateValue = Self.randomBase64URL()
        let challenge = Self.sha256Base64URL(verifier)
        let authorizeQuery: [(String, String)] = [
            ("provider", provider),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            ("redirect_uri", "http://127.0.0.1/callback"),
            ("state", stateValue)
        ]
        var authorizeResponse = try await client.send(
            method: "GET",
            path: "/auth/native/authorize",
            query: authorizeQuery
        )
        guard gen == generation else { throw LiveFailure.signInEnded }
        var hopped = false
        while true {
            let response = authorizeResponse
            if let failure = commonFailure(response, address: address) { throw failure }
            guard (300..<400).contains(response.status) else {
                throw LiveFailure.unreadableReply
            }
            guard let location = response.header("Location"),
                  let base = response.url,
                  let target = URL(string: location, relativeTo: base)?.absoluteURL,
                  let targetComponents = URLComponents(url: target, resolvingAgainstBaseURL: false)
            else { throw LiveFailure.unreadableReply }
            let targetPath = targetComponents.path
            guard targetPath.hasPrefix("/") else { throw LiveFailure.unreadableReply }
            let targetItems = targetComponents.queryItems ?? []
            if targetPath == "/auth/native/authorize",
               targetItems.contains(where: { $0.name == "public_host_hop" }) {
                guard !hopped else { throw LiveFailure.wrongAddress }
                hopped = true
                let nextQuery = targetItems.map { ($0.name, $0.value ?? "") }
                authorizeResponse = try await client.send(
                    method: "GET",
                    path: targetPath,
                    query: nextQuery
                )
                guard gen == generation else { throw LiveFailure.signInEnded }
                continue
            }
            if targetPath == "/login" { break }
            throw LiveFailure.unreadableReply
        }

        // Step 3: password login.
        let passwordBody = "{\"provider\":\(GatewayJSON.encodeJSONString(provider)),\"username\":\(GatewayJSON.encodeJSONString(username)),\"password\":\(GatewayJSON.encodeJSONString(password))}"
        let passwordHTTP = try await client.send(
            method: "POST",
            path: "/auth/password-login",
            body: Data(passwordBody.utf8)
        )
        guard gen == generation else { throw LiveFailure.signInEnded }
        if let failure = commonFailure(passwordHTTP, address: address) { throw failure }
        switch passwordHTTP.status {
        case 401: throw LiveFailure.wrongUsernameOrPassword
        case 429: throw LiveFailure.tooManyAttempts
        case 200: break
        default: throw LiveFailure.unreadableReply
        }
        guard let code = parsePasswordNext(passwordHTTP.data, expectedState: stateValue) else {
            throw LiveFailure.unreadableReply
        }

        // Step 4: token exchange.
        let tokenBody = "{\"code\":\(GatewayJSON.encodeJSONString(code)),\"code_verifier\":\(GatewayJSON.encodeJSONString(verifier))}"
        let tokenHTTP = try await client.send(
            method: "POST",
            path: "/auth/native/token",
            body: Data(tokenBody.utf8)
        )
        guard gen == generation else { throw LiveFailure.signInEnded }
        if let failure = commonFailure(tokenHTTP, address: address) { throw failure }
        guard tokenHTTP.status == 200,
              let tokens = parseTokenReply(tokenHTTP, fallbackProvider: provider)
        else { throw LiveFailure.unreadableReply }
        return StoredCredentials(
            origin: address.origin,
            cloudflareClientID: cloudflare?.clientID ?? "",
            cloudflareClientSecret: cloudflare?.clientSecret ?? "",
            provider: tokens.provider,
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            loginID: tokens.loginID ?? ""
        )
    }

    private func commonFailure(_ response: HTTPResponse, address: ServerAddress) -> LiveFailure? {
        if (300..<400).contains(response.status) {
            guard let location = response.header("Location"),
                  let base = response.url,
                  let target = URL(string: location, relativeTo: base)?.absoluteURL
            else { return .unreadableReply }
            if OriginClient.isCloudflareAccessHost(target.host) {
                return .cloudflareRefused
            }
            if !OriginClient.sameOrigin(target, as: address) {
                return .wrongAddress
            }
            return nil
        }
        if response.status == 403, !isJSON(response.data) {
            return .cloudflareRefused
        }
        return nil
    }

    private func parseProviders(_ data: Data) throws -> String {
        guard let object = jsonObject(data),
              let providers = object["providers"]?.arrayValue
        else { throw LiveFailure.unreadableReply }
        var names: [String] = []
        for entry in providers {
            guard let row = entry.objectValue,
                  let name = row["name"]?.stringValue,
                  !name.isEmpty,
                  let supportsPassword = row["supports_password"]?.boolValue
            else { throw LiveFailure.unreadableReply }
            if supportsPassword { names.append(name) }
        }
        if names.count == 1 { return names[0] }
        if names.isEmpty { throw LiveFailure.unsupportedSignIn }
        guard let basic = names.first(where: { $0 == "basic" }) else {
            throw LiveFailure.unsupportedSignIn
        }
        return basic
    }

    private func parsePasswordNext(_ data: Data, expectedState: String) -> String? {
        guard let object = jsonObject(data),
              object["ok"]?.boolValue == true,
              let next = object["next"]?.stringValue,
              let components = URLComponents(string: next)
        else { return nil }
        guard components.scheme?.lowercased() == "http",
              components.host?.lowercased() == "127.0.0.1",
              components.port == nil,
              components.path == "/callback",
              components.user == nil,
              components.password == nil,
              components.fragment == nil
        else { return nil }
        let items = components.queryItems ?? []
        guard let code = items.first(where: { $0.name == "code" })?.value,
              !code.isEmpty,
              let state = items.first(where: { $0.name == "state" })?.value,
              state == expectedState
        else { return nil }
        return code
    }

    private func parseTokenReply(_ response: HTTPResponse, fallbackProvider: String) -> TokenReply? {
        guard let object = jsonObject(response.data),
              let accessToken = object["access_token"]?.stringValue,
              !accessToken.isEmpty,
              let refreshToken = object["refresh_token"]?.stringValue,
              !refreshToken.isEmpty,
              let tokenType = object["token_type"]?.stringValue,
              tokenType == "Bearer",
              let expiresAt = object["expires_at"],
              expiresAt.isNumberValue,
              let providerValue = object["provider"]?.stringValue,
              let userID = object["user_id"]?.stringValue,
              !userID.isEmpty
        else { return nil }
        let headerLogin = response.header("X-Hermes-Login-Id")
        let bodyLogin = object["login_id"]?.stringValue
        let loginID: String?
        if let headerLogin, !headerLogin.isEmpty {
            loginID = headerLogin
        } else if let bodyLogin, !bodyLogin.isEmpty {
            loginID = bodyLogin
        } else {
            loginID = nil
        }
        let provider = providerValue.isEmpty ? fallbackProvider : providerValue
        return TokenReply(
            accessToken: accessToken,
            refreshToken: refreshToken,
            provider: provider,
            loginID: loginID
        )
    }

    // MARK: - Authorized HTTP and shared refresh

    private enum AuthorizedResult {
        case success(HTTPResponse)
        case failure(LiveFailure)
    }

    private enum RefreshOutcome {
        case success(String)
        case refused
        case uncertain(LiveFailure)
        case cancelled
    }

    private enum OpenOutcome {
        case success(openID: String, page: ChatHistoryPage)
        case failure(LiveFailure)
        case cancelled
    }

    private func authorizedHTTP(
        method: String,
        path: String,
        query: [(String, String)] = [],
        body: Data? = nil,
        gen: Int
    ) async -> AuthorizedResult {
        guard gen == generation,
              let stored = credentials,
              let client = currentOriginClient()
        else { return .failure(.signInEnded) }
        let authGen = signInGeneration
        let usedToken = stored.accessToken
        do {
            let response = try await client.send(
                method: method,
                path: path,
                query: query,
                body: body,
                bearer: usedToken
            )
            guard gen == generation else { return .failure(.signInEnded) }
            if let failure = commonFailure(response, address: client.address) {
                return .failure(failure)
            }
            if response.status != 401 {
                return .success(response)
            }
            let refreshOutcome = await refreshIfNeeded(failedToken: usedToken, authGen: authGen)
            guard gen == generation else { return .failure(.signInEnded) }
            switch refreshOutcome {
            case .success(let newToken):
                let retryResponse: HTTPResponse
                do {
                    retryResponse = try await client.send(
                        method: method,
                        path: path,
                        query: query,
                        body: body,
                        bearer: newToken
                    )
                } catch let failure as LiveFailure {
                    guard gen == generation else { return .failure(.signInEnded) }
                    return .failure(failure)
                }
                if let failure = commonFailure(retryResponse, address: client.address) {
                    guard gen == generation else { return .failure(.signInEnded) }
                    return .failure(failure)
                }
                if retryResponse.status == 401 {
                    await expireSignIn(authGen: authGen)
                    return .failure(.signInEnded)
                }
                guard gen == generation else { return .failure(.signInEnded) }
                return .success(retryResponse)
            case .refused:
                return .failure(.signInEnded)
            case .uncertain(let failure):
                return .failure(failure)
            case .cancelled:
                return .failure(.signInEnded)
            }
        } catch let failure as LiveFailure {
            guard gen == generation else { return .failure(.signInEnded) }
            return .failure(failure)
        } catch {
            guard gen == generation else { return .failure(.signInEnded) }
            return .failure(.serverUnreachable)
        }
    }

    private func refreshIfNeeded(failedToken: String, authGen: Int) async -> RefreshOutcome {
        guard authGen == signInGeneration, let stored = credentials else { return .cancelled }
        if stored.accessToken != failedToken {
            return .success(stored.accessToken)
        }
        if let existing = refreshTask {
            return await existing.value
        }
        let task = Task { [weak self] in
            guard let self else { return RefreshOutcome.cancelled }
            return await self.performRefresh(authGen: authGen)
        }
        let taskID = UUID()
        refreshTask = task
        refreshTaskID = taskID
        let outcome = await task.value
        if refreshTaskID == taskID {
            refreshTask = nil
            refreshTaskID = nil
        }
        return outcome
    }

    private func performRefresh(authGen: Int) async -> RefreshOutcome {
        guard authGen == signInGeneration,
              let stored = credentials,
              let client = currentOriginClient()
        else { return .cancelled }
        hasAttemptedNetwork = true
        let bodyText = "{\"refresh_token\":\(GatewayJSON.encodeJSONString(stored.refreshToken)),\"provider\":\(GatewayJSON.encodeJSONString(stored.provider))}"
        do {
            let response = try await client.send(
                method: "POST",
                path: "/auth/native/refresh",
                body: Data(bodyText.utf8)
            )
            guard authGen == signInGeneration else { return .cancelled }
            if let failure = commonFailure(response, address: client.address) {
                return .uncertain(failure)
            }
            switch response.status {
            case 200:
                guard let tokens = parseTokenReply(response, fallbackProvider: stored.provider) else {
                    return .uncertain(.unreadableReply)
                }
                let updated = stored.replacingTokens(
                    accessToken: tokens.accessToken,
                    refreshToken: tokens.refreshToken,
                    provider: tokens.provider,
                    loginID: tokens.loginID ?? stored.loginID
                )
                let previousWarning = saveWarning
                do {
                    try store.save(updated)
                    saveWarning = nil
                } catch {
                    saveWarning = Self.saveFailureMessage
                }
                guard authGen == signInGeneration else { return .cancelled }
                credentials = updated
                if previousWarning != saveWarning {
                    notify()
                }
                return .success(updated.accessToken)
            case 401:
                await expireSignIn(authGen: authGen)
                return .refused
            default:
                if response.status == 503 {
                    return .uncertain(.serverUnreachable)
                }
                return .uncertain(.unreadableReply)
            }
        } catch let failure as LiveFailure {
            guard authGen == signInGeneration else { return .cancelled }
            return .uncertain(failure)
        } catch {
            guard authGen == signInGeneration else { return .cancelled }
            return .uncertain(.serverUnreachable)
        }
    }

    private func expireSignIn(authGen: Int) async {
        guard authGen == signInGeneration, let old = credentials else { return }
        signInGeneration += 1
        generation += 1
        flowActive = false
        flowTask?.cancel()
        flowTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        let session = activeSocket
        activeSocket = nil
        prefillAddress = old.origin
        prefillCloudflare = old.cloudflare
        clearSessionData()
        do {
            try store.delete()
        } catch {}
        dropURLSession()
        state = .failed(.signInEnded)
        notify()
        if let session {
            await session.close()
        }
    }

    // MARK: - Read-only history

    func loadHistoryPage(
        sessionID: String,
        beforeCursor: String?
    ) async -> Result<ChatHistoryPage, LiveFailure> {
        let gen = generation
        let encodedID = Self.percentEncodePathSegment(sessionID)
        var query: [(String, String)] = [
            ("profile", "default"),
            ("limit", "100"),
            ("order", "latest"),
            ("include_compacted", "true"),
            ("inline_images", "false"),
            ("tool_preview_chars", "200")
        ]
        if let beforeCursor {
            query.append(("before_cursor", beforeCursor))
        }
        let result = await authorizedHTTP(
            method: "GET",
            path: "/api/sessions/\(encodedID)/messages",
            query: query,
            gen: gen
        )
        guard gen == generation else { return .failure(.signInEnded) }
        switch result {
        case .failure(let failure):
            return .failure(failure)
        case .success(let response):
            guard response.status == 200,
                  let page = ChatHistoryDecoder.decode(response.data)
            else { return .failure(.unreadableReply) }
            return .success(page)
        }
    }

    func openChat() async {
        guard credentials != nil else {
            state = .notSignedIn
            notify()
            return
        }
        guard !flowActive, let client = currentOriginClient() else { return }
        generation += 1
        let gen = generation
        hasAttemptedNetwork = true
        flowActive = true
        earlierFailure = nil
        isLoadingEarlier = false
        state = .opening
        notify()

        let task = Task { [weak self] in
            guard let self else { return OpenOutcome.cancelled }
            return await self.runOpenFlow(gen: gen, client: client)
        }
        flowTask = task
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: self?.lookupTimeout ?? .seconds(20))
            } catch {
                return
            }
            await self?.handleOpenTimeout(gen: gen)
        }
        let outcome = await task.value
        timeoutTask.cancel()
        guard gen == generation else { return }
        flowTask = nil
        flowActive = false
        switch outcome {
        case .success(let openID, let page):
            guard credentials != nil else {
                state = .notSignedIn
                notify()
                return
            }
            applyLatestPage(page, openID: openID)
            let date = lastLoadedAt ?? now()
            state = .showing(lastLoaded: date)
            notify()
        case .failure(let failure):
            if failure == .signInEnded {
                if state == .opening {
                    state = .failed(.signInEnded)
                    notify()
                }
                return
            }
            state = .failed(failure)
            notify()
        case .cancelled:
            if credentials != nil {
                if let lastLoadedAt {
                    state = .showing(lastLoaded: lastLoadedAt)
                } else {
                    state = .signedIn
                }
            } else {
                state = .notSignedIn
            }
            notify()
        }
    }

    private func handleOpenTimeout(gen: Int) async {
        guard gen == generation, flowActive else { return }
        flowActive = false
        generation += 1
        flowTask?.cancel()
        flowTask = nil
        let session = activeSocket
        activeSocket = nil
        state = .failed(.timedOut)
        notify()
        if let session {
            await session.close()
        }
    }

    private func runOpenFlow(gen: Int, client: OriginClient) async -> OpenOutcome {
        guard gen == generation else { return .cancelled }
        let ticketResult = await fetchWSTicketForFlow(gen: gen)
        guard gen == generation else { return .cancelled }
        let ticket: String
        switch ticketResult {
        case .failure(let failure):
            return .failure(failure)
        case .success(let value):
            ticket = value
        }

        let request = client.makeWebSocketRequest(ticket: ticket)
        let socket = socketProvider().makeSocket()
        activeSocket = socket
        do {
            try await socket.open(request)
        } catch {
            guard gen == generation else { return .cancelled }
            await closeSocketIfActive(socket)
            return .failure(.serverUnreachable)
        }
        guard gen == generation else { return .cancelled }

        var lookup = BotChatLookup(
            bot: BotScope(origin: client.address.origin, profileID: "default")
        )
        let socketID = lookup.openSocket()

        while true {
            let frame: String?
            do {
                frame = try await socket.receive()
            } catch {
                guard gen == generation else { return .cancelled }
                lookup.socketClosed(socketID)
                return await closeLookupFailure(socket, lookup: lookup)
            }
            guard gen == generation else { return .cancelled }
            guard let frame else {
                lookup.socketClosed(socketID)
                return await closeLookupFailure(socket, lookup: lookup)
            }

            var isReady = false
            if case .success(.ready) = GatewayFrameCodec.decode(frame) {
                isReady = true
            }
            _ = lookup.receive(frame, on: socketID)
            if isReady, lookup.status == .idle {
                let effects = lookup.open()
                for effect in effects {
                    if case .send(let text, _) = effect {
                        do {
                            try await socket.send(text)
                        } catch {
                            guard gen == generation else { return .cancelled }
                            lookup.socketClosed(socketID)
                            await closeSocketIfActive(socket)
                            return .failure(.lookup(.connectionLost))
                        }
                        guard gen == generation else { return .cancelled }
                    }
                }
            }

            switch lookup.status {
            case .found(let chat):
                guard gen == generation else { return .cancelled }
                await closeSocketIfActive(socket)
                guard gen == generation else { return .cancelled }
                let pageResult = await loadHistoryPage(sessionID: chat.openID, beforeCursor: nil)
                guard gen == generation else { return .cancelled }
                switch pageResult {
                case .success(let page):
                    return .success(openID: chat.openID, page: page)
                case .failure(let failure):
                    return .failure(failure)
                }
            case .missing:
                await closeSocketIfActive(socket)
                return .failure(.noMainChatYet)
            case .failed(let failure):
                await closeSocketIfActive(socket)
                return .failure(.lookup(failure))
            case .idle, .lookingUp, .creating:
                continue
            }
        }
    }

    private func fetchWSTicketForFlow(gen: Int) async -> Result<String, LiveFailure> {
        let result = await authorizedHTTP(method: "POST", path: "/api/auth/ws-ticket", gen: gen)
        guard gen == generation else { return .failure(.signInEnded) }
        switch result {
        case .failure(let failure):
            return .failure(failure)
        case .success(let response):
            guard response.status == 200,
                  let object = jsonObject(response.data),
                  let ticket = object["ticket"]?.stringValue,
                  !ticket.isEmpty
            else { return .failure(.unreadableReply) }
            return .success(ticket)
        }
    }

    private func closeSocketIfActive(_ socket: (any SocketConnection)) async {
        guard let active = activeSocket, active === socket else { return }
        activeSocket = nil
        await socket.close()
    }

    private func closeLookupFailure(
        _ socket: (any SocketConnection),
        lookup: BotChatLookup
    ) async -> OpenOutcome {
        await closeSocketIfActive(socket)
        if case .failed(let reason) = lookup.status {
            return .failure(.lookup(reason))
        }
        return .failure(.lookup(.connectionLost))
    }

    private func applyLatestPage(_ page: ChatHistoryPage, openID: String) {
        var seen = Set<String>()
        var visible: [ChatMessage] = []
        for message in page.messages where seen.insert(message.id).inserted {
            visible.append(message)
        }
        messages = visible
        hasMoreEarlier = page.hasMore
        nextCursor = page.nextCursor
        lastLoadedAt = now()
        earlierFailure = nil
        isLoadingEarlier = false
        currentOpenID = openID
    }

    func loadEarlierMessages() async {
        guard case .showing = state,
              hasMoreEarlier,
              !isLoadingEarlier,
              let openID = currentOpenID,
              let cursor = nextCursor
        else { return }
        let gen = generation
        isLoadingEarlier = true
        earlierFailure = nil
        notify()
        let result = await loadHistoryPage(sessionID: openID, beforeCursor: cursor)
        guard gen == generation else { return }
        isLoadingEarlier = false
        switch result {
        case .success(let page):
            var seen = Set(messages.map(\.id))
            var older: [ChatMessage] = []
            for message in page.messages where seen.insert(message.id).inserted {
                older.append(message)
            }
            messages = older + messages
            hasMoreEarlier = page.hasMore
            nextCursor = page.nextCursor
            earlierFailure = nil
            notify()
        case .failure(let failure):
            if failure == .signInEnded { return }
            earlierFailure = failure
            notify()
        }
    }

    func cancelOpen() async {
        guard flowActive else { return }
        generation += 1
        flowActive = false
        flowTask?.cancel()
        flowTask = nil
        let session = activeSocket
        activeSocket = nil
        if credentials != nil {
            if let lastLoadedAt {
                state = .showing(lastLoaded: lastLoadedAt)
            } else {
                state = .signedIn
            }
        } else {
            state = .notSignedIn
        }
        notify()
        if let session {
            await session.close()
        }
    }

    // MARK: - Sign out

    func signOut() async {
        let old = credentials
        let session = activeSocket
        activeSocket = nil
        let oldLazyClient = lazyURLSessionClient
        lazyURLSessionClient = nil
        let logout: (client: OriginClient, urlSession: URLSessionClient?)?
        if let old, let address = ServerAddress.parse(old.origin) {
            if let injectedHTTP {
                logout = (
                    OriginClient(address: address, cloudflare: old.cloudflare, transport: injectedHTTP),
                    oldLazyClient
                )
            } else {
                let transport = oldLazyClient ?? URLSessionClient()
                logout = (
                    OriginClient(address: address, cloudflare: old.cloudflare, transport: transport),
                    transport
                )
            }
        } else {
            logout = nil
        }
        generation += 1
        signInGeneration += 1
        flowActive = false
        flowTask?.cancel()
        flowTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        prefillCloudflare = nil
        if let old {
            prefillAddress = old.origin
        }
        saveWarning = nil
        clearSessionData()
        do {
            try store.delete()
        } catch {}
        state = .notSignedIn
        notify()
        if let session {
            await session.close()
        }
        if let logout, let old {
            let body = "{\"login_id\":\(GatewayJSON.encodeJSONString(old.loginID)),\"token\":\(GatewayJSON.encodeJSONString(old.refreshToken)),\"access_token\":\(GatewayJSON.encodeJSONString(old.accessToken))}"
            _ = try? await logout.client.send(
                method: "POST",
                path: "/auth/native/logout",
                body: Data(body.utf8)
            )
            logout.urlSession?.invalidate()
        } else {
            oldLazyClient?.invalidate()
        }
    }

    // MARK: - Helpers

    private func notify() {
        onChange?()
    }

    private func jsonObject(_ data: Data) -> [String: GatewayJSON]? {
        guard let foundation = try? JSONSerialization.jsonObject(with: data),
              let value = GatewayJSON.from(foundation: foundation)
        else { return nil }
        return value.objectValue
    }

    private func isJSON(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    private static func randomBase64URL() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return base64URL(Data(bytes))
    }

    private static func sha256Base64URL(_ value: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(value.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func percentEncodePathSegment(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

private extension GatewayJSON {
    var isNumberValue: Bool {
        switch self {
        case .int, .double:
            return true
        default:
            return false
        }
    }
}
