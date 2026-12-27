import Foundation
@testable import Hermes

@MainActor
final class TestEventLog {
    private(set) var entries: [String] = []

    func add(_ entry: String) {
        entries.append(entry)
    }
}

struct FakeHTTPError: Error {}

@MainActor
final class TestBox<Value> {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

@MainActor
final class FakeCredentialStore: CredentialStore {
    var stored: StoredCredentials?
    var loadError: Error?
    var saveError: Error?
    var deleteError: Error?
    private(set) var loadCount = 0
    private(set) var saves: [StoredCredentials] = []
    private(set) var deleteCount = 0
    private let events: TestEventLog?

    init(stored: StoredCredentials? = nil, events: TestEventLog? = nil) {
        self.stored = stored
        self.events = events
    }

    func load() throws -> StoredCredentials? {
        loadCount += 1
        if let loadError { throw loadError }
        return stored
    }

    func save(_ credentials: StoredCredentials) throws {
        events?.add("store.save")
        if let saveError { throw saveError }
        saves.append(credentials)
        stored = credentials
    }

    func delete() throws {
        events?.add("store.delete")
        deleteCount += 1
        if let deleteError { throw deleteError }
        stored = nil
    }
}

@MainActor
final class FakeHTTP: HTTPTransport {
    struct Recorded {
        let method: String
        let url: String
        let headers: [String: String]
        let body: String?
        let request: URLRequest

        func header(_ name: String) -> String? {
            let target = name.lowercased()
            return headers.first(where: { $0.key.lowercased() == target })?.value
        }
    }

    private(set) var recorded: [Recorded] = []
    var handler: @MainActor (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let events: TestEventLog?

    init(
        events: TestEventLog? = nil,
        handler: @escaping @MainActor (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) {
        self.events = events
        self.handler = handler
    }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) }
        let method = request.httpMethod ?? "GET"
        let url = request.url?.absoluteString ?? ""
        let headers = request.allHTTPHeaderFields ?? [:]
        recorded.append(
            Recorded(
                method: method,
                url: url,
                headers: headers,
                body: body,
                request: request
            )
        )
        events?.add("http:\(method) \(url)")
        return try await handler(request)
    }

    static func reply(
        _ status: Int,
        body: String = "",
        headers: [String: String] = [:],
        for request: URLRequest
    ) -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://unused.invalid/")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        )!
        return (Data(body.utf8), response)
    }
}

@MainActor
final class FakeSocket: SocketConnection {
    var incoming: [String] = []
    private var waiters: [CheckedContinuation<String?, Error>] = []
    private(set) var openedRequest: URLRequest?
    private(set) var sent: [String] = []
    private(set) var closeCount = 0
    private(set) var closed = false
    var openError: Error?
    var sendError: Error?
    var receiveError: Error?
    var closesAfterFirstSend = false
    private let events: TestEventLog?

    init(events: TestEventLog? = nil, incoming: [String] = []) {
        self.events = events
        self.incoming = incoming
    }

    func open(_ request: URLRequest) async throws {
        openedRequest = request
        events?.add("socket.open")
        if let openError { throw openError }
    }

    func send(_ text: String) async throws {
        if let sendError { throw sendError }
        sent.append(text)
        events?.add("socket.send")
        if closesAfterFirstSend {
            closed = true
        }
    }

    func receive() async throws -> String? {
        if !incoming.isEmpty {
            return incoming.removeFirst()
        }
        if let receiveError {
            throw receiveError
        }
        if closed {
            return nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func push(_ text: String) {
        guard !closed else { return }
        if !waiters.isEmpty {
            waiters.removeFirst().resume(returning: text)
        } else {
            incoming.append(text)
        }
    }

    func push(error: Error) {
        guard !closed else { return }
        if !waiters.isEmpty {
            waiters.removeFirst().resume(throwing: error)
        } else {
            incoming.removeAll()
        }
    }

    func close() async {
        closeCount += 1
        closed = true
        events?.add("socket.close")
        while !waiters.isEmpty {
            waiters.removeFirst().resume(returning: nil)
        }
    }
}

@MainActor
final class FakeSockets: SocketProvider {
    private(set) var sockets: [FakeSocket] = []
    let events: TestEventLog?
    let configure: @MainActor (Int, FakeSocket) -> Void

    init(
        events: TestEventLog? = nil,
        configure: @escaping @MainActor (Int, FakeSocket) -> Void = { _, _ in }
    ) {
        self.events = events
        self.configure = configure
    }

    func makeSocket() -> any SocketConnection {
        let socket = FakeSocket(events: events)
        configure(sockets.count, socket)
        sockets.append(socket)
        return socket
    }
}

@MainActor
func waitUntil(
    _ predicate: @MainActor () -> Bool,
    maxYields: Int = 500
) async {
    for _ in 0..<maxYields {
        if predicate() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
}

enum LiveTestData {
    static let origin = "https://chat.example"
    static let cloudflare = CloudflareAccess(
        clientID: "cf-id-a",
        clientSecret: "cf-secret-a"
    )

    static func credentials(
        origin: String = LiveTestData.origin,
        cloudflare: CloudflareAccess? = LiveTestData.cloudflare,
        provider: String = "basic",
        accessToken: String = "access-1",
        refreshToken: String = "refresh-1",
        loginID: String = "login-1"
    ) -> StoredCredentials {
        StoredCredentials(
            origin: origin,
            cloudflareClientID: cloudflare?.clientID ?? "",
            cloudflareClientSecret: cloudflare?.clientSecret ?? "",
            provider: provider,
            accessToken: accessToken,
            refreshToken: refreshToken,
            loginID: loginID
        )
    }

    static let readyFrame = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
    static let lookupReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","resolved_id":"open-2","title":"Bot Chat"}]}}"#
    static let lookupRequest = #"{"jsonrpc":"2.0","id":1,"method":"session.list","params":{"profile":"default","title":"Bot Chat","limit":200,"include_hidden":true}}"#
    static let wsTicketBody = #"{"ticket":"ticket-1","ttl_seconds":30}"#
    static let historyURL = "https://chat.example/api/sessions/open-2/messages?profile=default&limit=100&order=latest&include_compacted=true&inline_images=false&tool_preview_chars=200"

    static let historyPage = #"{"session_id":"open-2","profile":"default","messages":[{"id":1,"role":"user","content":"hello","timestamp":1000,"display_kind":null},{"id":2,"role":"assistant","content":"hi there","timestamp":1001.5}],"pagination":{"has_more":false,"next_cursor":null}}"#

    static func openChatHandler(
        events: TestEventLog? = nil,
        page: String = historyPage,
        ticket: String = wsTicketBody
    ) -> @MainActor (URLRequest) async throws -> (Data, HTTPURLResponse) {
        { request in
            let method = request.httpMethod ?? "GET"
            let url = request.url?.absoluteString ?? ""
            if method == "POST", url.hasSuffix("/api/auth/ws-ticket") {
                return FakeHTTP.reply(200, body: ticket, for: request)
            }
            if method == "GET", url.contains("/messages") {
                events?.add("http.history")
                return FakeHTTP.reply(200, body: page, for: request)
            }
            return FakeHTTP.reply(404, body: #"{"detail":"not found"}"#, for: request)
        }
    }
}
