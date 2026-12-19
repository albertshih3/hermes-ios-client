import Foundation

/// Stable identity of one stored account scope: account, normalized origin,
/// profile and stored session.
struct AccountScope: Hashable, Sendable, Codable {
    let accountID: String
    let origin: String
    let profileID: String
    let storedSessionID: String

    init(
        accountID: String = "account-default",
        origin: String,
        profileID: String,
        storedSessionID: String
    ) {
        let trimmedAccount = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accountID = trimmedAccount.isEmpty ? "account-default" : trimmedAccount
        self.origin = AccountScope.normalizedOrigin(origin)
        self.profileID = profileID
        self.storedSessionID = storedSessionID
    }

    /// Normalizes an origin to lowercase scheme/host with optional explicit port
    /// and no trailing slash or path. Non-URL fixture tokens are trimmed and
    /// lowercased.
    static func normalizedOrigin(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        guard !value.isEmpty else { return "" }
        if let components = URLComponents(string: value),
           let scheme = components.scheme,
           let host = components.host,
           !scheme.isEmpty,
           !host.isEmpty {
            var normalized = "\(scheme.lowercased())://\(host.lowercased())"
            if let port = components.port {
                normalized += ":\(port)"
            }
            return normalized
        }
        return value.lowercased()
    }
}

/// Fully qualified conversation key. Two sessions are independent whenever any
/// component differs, including the conversation identifier within one scope.
struct SessionKey: Hashable, Sendable, Codable {
    let scope: AccountScope
    let conversationID: String
}

/// Ephemeral, in-memory alias bound to a scoped session key. Aliases are never
/// persisted and never cross scopes.
struct LiveAlias: Hashable, Sendable {
    let token: UUID
    let key: SessionKey
}

/// A live route requested by the user, or delivered by a push to an alias.
enum RouteSource: Equatable, Sendable {
    case userSelected
    case push
    case defaultRoute
}

/// Ticket captured before an asynchronous default-route lookup starts.
struct DefaultTicket: Equatable, Sendable {
    let scope: AccountScope
    let generation: Int
    let logoutGeneration: Int
}

/// Result of resolving a previously captured default ticket.
enum DefaultResolution: Equatable, Sendable {
    case resolved(SessionKey)
    case supersededBy(SessionKey)
    case cancelled
    case wrongScope
}

/// Result of delivering a push route to an ephemeral alias.
enum PushAcceptance: Equatable, Sendable {
    case accepted(SessionKey)
    case duplicate(routeID: String)
    case unknownAlias
}

/// Pure, value-type router that keeps live session targeting scoped and
/// deterministic. The latest explicit action (push or user selection) wins,
/// and a late default never overwrites it.
struct LiveSessionRouter: Sendable {
    private var bindings: [LiveAlias: SessionKey] = [:]
    private var explicitTargets: [AccountScope: SessionKey] = [:]
    private var acceptedPushRouteIDs: [AccountScope: Set<String>] = [:]
    private var generationByScope: [AccountScope: Int] = [:]
    private var logoutGenerationByAccount: [String: Int] = [:]

    init() {}

    /// Creates an ephemeral live alias for a scoped session. No persistence.
    mutating func bindLiveAlias(for key: SessionKey) -> LiveAlias {
        let alias = LiveAlias(token: UUID(), key: key)
        bindings[alias] = key
        return alias
    }

    /// Resolves an ephemeral alias to its scoped key, if still bound.
    func resolve(alias: LiveAlias) -> SessionKey? {
        bindings[alias]
    }

    /// Explicit user selection for one scope. It becomes the latest explicit
    /// target, replacing an older push target. Other scopes are untouched.
    mutating func select(_ key: SessionKey) {
        explicitTargets[key.scope] = key
        bump(key.scope)
    }

    /// Push route for a live alias. Route IDs are deduplicated per scope; the
    /// same route ID in another scope is accepted independently. The latest
    /// explicit action wins.
    @discardableResult
    mutating func push(routeID: String, alias: LiveAlias) -> PushAcceptance {
        guard let key = bindings[alias] else { return .unknownAlias }
        return registerPush(routeID: routeID, key: key)
    }

    /// Push directly by scoped key for a route that was already bound out of band.
    @discardableResult
    mutating func push(routeID: String, key: SessionKey) -> PushAcceptance {
        registerPush(routeID: routeID, key: key)
    }

    private mutating func registerPush(routeID: String, key: SessionKey) -> PushAcceptance {
        var accepted = acceptedPushRouteIDs[key.scope, default: []]
        guard !accepted.contains(routeID) else {
            return .duplicate(routeID: routeID)
        }
        accepted.insert(routeID)
        acceptedPushRouteIDs[key.scope] = accepted
        explicitTargets[key.scope] = key
        bump(key.scope)
        return .accepted(key)
    }

    /// Captures a ticket for an asynchronous default-route lookup.
    func beginDefaultResolution(for scope: AccountScope) -> DefaultTicket {
        DefaultTicket(
            scope: scope,
            generation: generationByScope[scope] ?? 0,
            logoutGeneration: logoutGenerationByAccount[scope.accountID] ?? 0
        )
    }

    /// Completes a default lookup. If the account logged out after this ticket
    /// was issued it is cancelled; later logins take fresh tickets with the new
    /// logout generation. If a push or explicit selection landed after the
    /// ticket was issued, the late default loses and reports the winner.
    func resolveDefault(_ ticket: DefaultTicket, defaultConversationID: String) -> DefaultResolution {
        if ticket.logoutGeneration != (logoutGenerationByAccount[ticket.scope.accountID] ?? 0) {
            return .cancelled
        }
        let current = generationByScope[ticket.scope] ?? 0
        if current != ticket.generation, let winner = explicitTargets[ticket.scope] {
            return .supersededBy(winner)
        }
        if let winner = explicitTargets[ticket.scope] {
            return .resolved(winner)
        }
        return .resolved(SessionKey(scope: ticket.scope, conversationID: defaultConversationID))
    }

    /// Current latest explicit target for a scope, if any.
    func explicitTarget(for scope: AccountScope) -> SessionKey? {
        explicitTargets[scope]
    }

    /// Logout purge: removes all ephemeral aliases, explicit targets, route
    /// dedupe state and generations for one account across every scope.
    mutating func purge(accountID: String) {
        bindings = bindings.filter { $0.value.scope.accountID != accountID }
        explicitTargets = explicitTargets.filter { $0.key.accountID != accountID }
        acceptedPushRouteIDs = acceptedPushRouteIDs.filter { $0.key.accountID != accountID }
        generationByScope = generationByScope.filter { $0.key.accountID != accountID }
        logoutGenerationByAccount[accountID, default: 0] += 1
    }

    private mutating func bump(_ scope: AccountScope) {
        generationByScope[scope, default: 0] += 1
    }
}

/// Per-session transcript store proving explicit independent sessions stay
/// isolated, duplicate message IDs are appended at most once, and logout can
/// purge one account without touching another.
struct SessionTranscriptStore: Sendable {
    private var transcripts: [SessionKey: [ChatMessage]] = [:]
    private var seenMessageIDs: [SessionKey: Set<String>] = [:]

    init() {}

    @discardableResult
    mutating func append(_ message: ChatMessage, to session: SessionKey) -> Bool {
        if seenMessageIDs[session, default: []].contains(message.id) {
            return false
        }
        seenMessageIDs[session, default: []].insert(message.id)
        transcripts[session, default: []].append(message)
        return true
    }

    func messages(in session: SessionKey) -> [ChatMessage] {
        transcripts[session] ?? []
    }

    /// Logout purge for one account. Other accounts are untouched.
    mutating func purge(accountID: String) {
        transcripts = transcripts.filter { $0.key.scope.accountID != accountID }
        seenMessageIDs = seenMessageIDs.filter { $0.key.scope.accountID != accountID }
    }
}
