import Foundation

struct HTTPResponse: Sendable {
    let status: Int
    let headerFields: [String: String]
    let data: Data
    let url: URL?

    func header(_ name: String) -> String? {
        let target = name.lowercased()
        for (key, value) in headerFields where key.lowercased() == target {
            return value
        }
        return nil
    }
}

extension HTTPResponse: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "HTTPResponse(redacted)" }
    var debugDescription: String { "HTTPResponse(redacted)" }
    var customMirror: Mirror {
        Mirror(self, unlabeledChildren: ["HTTPResponse(redacted)"], displayStyle: .struct)
    }
}

@MainActor
protocol HTTPTransport {
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

@MainActor
protocol SocketConnection: AnyObject {
    func open(_ request: URLRequest) async throws
    func send(_ text: String) async throws
    func receive() async throws -> String?
    func close() async
}

@MainActor
protocol SocketProvider {
    func makeSocket() -> any SocketConnection
}

/// Builds every request from one configured origin and adds Cloudflare headers
/// and bearer tokens in this one place. It never accepts a caller-supplied URL
/// and refuses response bodies over 8 MiB.
@MainActor
struct OriginClient {
    static let maximumBodyBytes = 8 * 1024 * 1024

    let address: ServerAddress
    let cloudflare: CloudflareAccess?
    let transport: any HTTPTransport

    func makeRequest(
        method: String,
        path: String,
        query: [(String, String)] = [],
        body: Data? = nil,
        bearer: String? = nil,
        additionalHeaders: [String: String] = [:]
    ) -> URLRequest {
        let url = makeURL(path: path, query: query)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.httpBody = body
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let cloudflare {
            request.setValue(cloudflare.clientID, forHTTPHeaderField: "CF-Access-Client-Id")
            request.setValue(cloudflare.clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        }
        if let bearer {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        for (name, value) in additionalHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    func makeWebSocketRequest(ticket: String) -> URLRequest {
        let scheme = "wss"
        let ticketValue = Self.percentEncode(ticket)
        let urlString = "\(scheme)://\(address.authority)/api/ws?ticket=\(ticketValue)"
        var request = URLRequest(url: URL(string: urlString)!)
        request.timeoutInterval = 20
        request.httpMethod = "GET"
        if let cloudflare {
            request.setValue(cloudflare.clientID, forHTTPHeaderField: "CF-Access-Client-Id")
            request.setValue(cloudflare.clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        }
        return request
    }

    func makeURL(path: String, query: [(String, String)]) -> URL {
        var value = address.origin + path
        if !query.isEmpty {
            let encoded = query
                .map { "\(Self.percentEncode($0.0))=\(Self.percentEncode($0.1))" }
                .joined(separator: "&")
            value += "?\(encoded)"
        }
        return URL(string: value)!
    }

    func send(
        method: String,
        path: String,
        query: [(String, String)] = [],
        body: Data? = nil,
        bearer: String? = nil
    ) async throws -> HTTPResponse {
        let request = makeRequest(
            method: method,
            path: path,
            query: query,
            body: body,
            bearer: bearer
        )
        guard Self.sameOrigin(request.url, as: address) else {
            throw LiveFailure.wrongAddress
        }
        do {
            let (data, response) = try await transport.perform(request)
            guard data.count <= Self.maximumBodyBytes else {
                throw LiveFailure.unreadableReply
            }
            let fields = response.allHeaderFields.reduce(into: [String: String]()) { result, item in
                if let name = item.key as? String, let value = item.value as? String {
                    result[name] = value
                } else {
                    result[String(describing: item.key)] = String(describing: item.value)
                }
            }
            return HTTPResponse(
                status: response.statusCode,
                headerFields: fields,
                data: data,
                url: response.url ?? request.url
            )
        } catch let failure as LiveFailure {
            throw failure
        } catch let error as URLError where error.code == .timedOut {
            throw LiveFailure.timedOut
        } catch {
            throw LiveFailure.serverUnreachable
        }
    }

    static func sameOrigin(_ url: URL?, as address: ServerAddress) -> Bool {
        guard let url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return false }
        guard components.scheme?.lowercased() == "https" else { return false }
        guard components.host?.lowercased() == address.host else { return false }
        return normalizedPort(components.port) == normalizedPort(address.port)
    }

    private static func normalizedPort(_ port: Int?) -> Int? {
        port == 443 ? nil : port
    }

    static func isCloudflareAccessHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host.hasSuffix(".cloudflareaccess.com")
    }

    private static func percentEncode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}

/// Thin URLSession-backed transport. Ephemeral configuration, no disk cache,
/// 20 s timeouts, redirects never followed, one session also serves sockets.
@MainActor
final class URLSessionClient: NSObject, HTTPTransport, SocketProvider, URLSessionTaskDelegate {
    private var storedSession: URLSession?

    private var session: URLSession {
        if let storedSession { return storedSession }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        configuration.waitsForConnectivity = false
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        storedSession = created
        return created
    }

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    func makeSocket() -> any SocketConnection {
        URLSessionSocket(session: session)
    }

    func invalidate() {
        storedSession?.invalidateAndCancel()
        storedSession = nil
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Thin URLSessionWebSocketTask-backed socket. The one-use ticket is the only
/// secret ever placed in a URL.
@MainActor
final class URLSessionSocket: SocketConnection {
    private let session: URLSession
    private var task: URLSessionWebSocketTask?

    init(session: URLSession) {
        self.session = session
    }

    func open(_ request: URLRequest) async throws {
        let created = session.webSocketTask(with: request)
        created.maximumMessageSize = GatewayFrameCodec.maximumInputBytes
        task = created
        created.resume()
    }

    func send(_ text: String) async throws {
        guard let task else { throw URLError(.badServerResponse) }
        try await task.send(.string(text))
    }

    func receive() async throws -> String? {
        guard let task else { return nil }
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            guard data.count <= GatewayFrameCodec.maximumInputBytes,
                  let text = String(data: data, encoding: .utf8)
            else { throw URLError(.cannotParseResponse) }
            return text
        @unknown default:
            return nil
        }
    }

    func close() async {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }
}
