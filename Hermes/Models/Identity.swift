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
        self.accountID = AccountScope.normalizedAccountID(accountID)
        self.origin = AccountScope.normalizedOrigin(origin)
        self.profileID = profileID
        self.storedSessionID = storedSessionID
    }

    /// Trims an account id and maps an empty value to the default account.
    static func normalizedAccountID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "account-default" : trimmed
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

/// Identity of one bot: account, normalized origin and profile. The bot's main
/// chat session id is not known until the title lookup resolves.
struct BotScope: Hashable, Sendable {
    let accountID: String
    let origin: String
    let profileID: String

    init(accountID: String = "account-default", origin: String, profileID: String) {
        let scope = AccountScope(accountID: accountID, origin: origin, profileID: profileID, storedSessionID: "")
        self.accountID = scope.accountID
        self.origin = scope.origin
        self.profileID = scope.profileID
    }

    func accountScope(storedSessionID: String) -> AccountScope {
        AccountScope(accountID: accountID, origin: origin, profileID: profileID, storedSessionID: storedSessionID)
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

/// Ticket captured when the user taps a bot, before its main chat lookup has
/// an id to key a stored session by.
struct BotTicket: Equatable, Sendable {
    let bot: BotScope
    let generation: Int
    let logoutGeneration: Int
}

/// Result of completing a bot ticket with its found main chat.
enum BotNavigationResult: Equatable, Sendable {
    case navigate(SessionKey)
    case superseded, cancelled, wrongBot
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
    private var intentGeneration = 0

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
        intentGeneration += 1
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
        intentGeneration += 1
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

    /// Captures a ticket for one bot tap. Any later selection, accepted push,
    /// bot tap or account switch supersedes this ticket.
    mutating func beginBotResolution(for bot: BotScope) -> BotTicket {
        intentGeneration += 1
        return BotTicket(bot: bot, generation: intentGeneration, logoutGeneration: logoutGenerationByAccount[bot.accountID] ?? 0)
    }

    /// Completes a bot ticket with the lookup's found chat. The latest intent
    /// across the app wins; logout of the ticket's account always cancels it,
    /// even after logging back in. Navigation becomes the explicit target.
    mutating func resolveBot(_ ticket: BotTicket, found: BotChat) -> BotNavigationResult {
        if ticket.logoutGeneration != (logoutGenerationByAccount[ticket.bot.accountID] ?? 0) {
            return .cancelled
        }
        guard ticket.generation == intentGeneration else { return .superseded }
        guard found.bot == ticket.bot else { return .wrongBot }
        let scope = ticket.bot.accountScope(storedSessionID: found.registryID)
        let key = SessionKey(scope: scope, conversationID: found.openID)
        explicitTargets[scope] = key
        bump(scope)
        intentGeneration += 1
        return .navigate(key)
    }

    /// Explicit account switch supersedes all outstanding bot tickets without
    /// changing any current target.
    mutating func accountSwitched() {
        intentGeneration += 1
    }

    /// Current latest explicit target for a scope, if any.
    func explicitTarget(for scope: AccountScope) -> SessionKey? {
        explicitTargets[scope]
    }

    /// Logout purge: removes all ephemeral aliases, explicit targets, route
    /// dedupe state and generations for one account across every scope.
    mutating func purge(accountID: String) {
        let normalized = AccountScope.normalizedAccountID(accountID)
        bindings = bindings.filter { $0.value.scope.accountID != normalized }
        explicitTargets = explicitTargets.filter { $0.key.accountID != normalized }
        acceptedPushRouteIDs = acceptedPushRouteIDs.filter { $0.key.accountID != normalized }
        generationByScope = generationByScope.filter { $0.key.accountID != normalized }
        logoutGenerationByAccount[normalized, default: 0] += 1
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
        let normalized = AccountScope.normalizedAccountID(accountID)
        transcripts = transcripts.filter { $0.key.scope.accountID != normalized }
        seenMessageIDs = seenMessageIDs.filter { $0.key.scope.accountID != normalized }
    }
}
