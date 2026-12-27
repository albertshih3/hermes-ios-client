import Foundation

struct BotChat: Equatable, Sendable {
    let bot: BotScope
    let registryID: String
    let openID: String
}

enum BotChatLookupFailure: Equatable, Sendable {
    case invalidBot, connectionLost, serverError, unreadableReply
    case unsupportedServer, ambiguous, unconfirmed, titleUnavailable
}

enum BotChatLookupStatus: Equatable, Sendable {
    case idle, lookingUp, found(BotChat), missing, creating
    case failed(BotChatLookupFailure)
}

/// Pure reducer bound to one bot and one socket. The exact-title lookup can
/// restore an archived Bot Chat, so it is only sent for a user tap and never
/// automatically; creation is only from an explicit Start chat tap on `missing`.
/// If a reply never comes, the caller must time out and close the socket. Socket
/// ids are per instance, so never route one instance's frames to another.
struct BotChatLookup: Equatable, Sendable {
    private static let botChatTitle = "Bot Chat"

    let bot: BotScope
    private(set) var status: BotChatLookupStatus = .idle

    private var socketGeneration = 0
    private var currentSocket: SocketID?
    private var ready = false
    private var nextRequestID = 1
    private var pending: Pending?
    private var sessionAuthority = false
    private var loggedOut = false

    private enum Pending: Equatable, Sendable {
        case lookup(id: Int), createLookup(id: Int)
        case createSession(id: Int, authority: Bool), title(id: Int)
        case confirm(id: Int, titleConflict: Bool)

        var requestID: Int {
            switch self {
            case .lookup(let id), .createLookup(let id), .title(let id): return id
            case .createSession(let id, _), .confirm(let id, _): return id
            }
        }
    }

    init(bot: BotScope) {
        self.bot = bot
    }

    mutating func openSocket() -> SocketID {
        guard !loggedOut else { return SocketID(generation: socketGeneration) }
        socketGeneration += 1
        let socket = SocketID(generation: socketGeneration)
        currentSocket = socket
        ready = false
        pending = nil
        sessionAuthority = false
        switch status {
        case .lookingUp, .creating: status = .failed(.connectionLost)
        case .missing: status = .idle
        case .idle, .found, .failed: break
        }
        return socket
    }

    mutating func socketClosed(_ socket: SocketID) {
        guard !loggedOut, socket == currentSocket else { return }
        currentSocket = nil
        ready = false
        if pending != nil {
            pending = nil
            status = .failed(.connectionLost)
        }
    }

    mutating func open() -> [GatewayEffect] {
        guard !loggedOut else { return [] }
        if status == .lookingUp || status == .creating { return [] }
        guard hasValidProfile else { return fail(.invalidBot) }
        guard let socket = currentSocket, ready else { return fail(.connectionLost) }
        status = .lookingUp
        let id = allocateRequestID()
        pending = .lookup(id: id)
        return [.send(GatewayFrameCodec.encodeSessionList(id: id, profile: bot.profileID, title: Self.botChatTitle), on: socket)]
    }

    mutating func create() -> [GatewayEffect] {
        guard !loggedOut, status == .missing else { return [] }
        guard let socket = currentSocket, ready else { return fail(.connectionLost) }
        status = .creating
        let id = allocateRequestID()
        pending = .createLookup(id: id)
        return [.send(GatewayFrameCodec.encodeSessionList(id: id, profile: bot.profileID, title: Self.botChatTitle), on: socket)]
    }

    mutating func receive(_ text: String, on socket: SocketID) -> [GatewayEffect] {
        guard !loggedOut, socket == currentSocket else { return [] }
        switch GatewayFrameCodec.decode(text) {
        case .failure:
            guard pending != nil else { return [] }
            return fail(.unreadableReply)
        case .success(.ready(_, let authority)):
            ready = true
            sessionAuthority = authority
            return []
        case .success(.ignored), .success(.sessionEvent), .success(.serverRequest):
            return []
        case .success(.response(let response)):
            guard let pending, response.id == pending.requestID else { return [] }
            self.pending = nil
            switch pending {
            case .lookup: return applyLookupReply(response)
            case .createLookup: return applyCreateLookupReply(response, on: socket)
            case .createSession(_, let authority):
                return applyCreateSessionReply(response, authority: authority, on: socket)
            case .title: return applyTitleReply(response, on: socket)
            case .confirm(_, let titleConflict):
                return applyConfirmReply(response, titleConflict: titleConflict)
            }
        }
    }

    mutating func logOut() {
        guard !loggedOut else { return }
        loggedOut = true
        currentSocket = nil
        ready = false
        pending = nil
        status = .idle
    }

    private mutating func fail(_ reason: BotChatLookupFailure) -> [GatewayEffect] {
        pending = nil
        status = .failed(reason)
        return []
    }

    private mutating func applyLookupReply(_ response: GatewayResponse) -> [GatewayEffect] {
        switch parseLookup(response) {
        case .found(let chat): status = .found(chat)
        case .missing: status = .missing
        case .failure(let reason): status = .failed(reason)
        }
        return []
    }

    private mutating func applyCreateLookupReply(_ response: GatewayResponse, on socket: SocketID) -> [GatewayEffect] {
        switch parseLookup(response) {
        case .found(let chat):
            status = .found(chat)
            return []
        case .missing:
            let id = allocateRequestID()
            let authority = sessionAuthority
            pending = .createSession(id: id, authority: authority)
            let frame = authority
                ? GatewayFrameCodec.encodeTitledSessionCreate(id: id, profile: bot.profileID, title: Self.botChatTitle)
                : GatewayFrameCodec.encodeSessionCreate(id: id, profile: bot.profileID)
            return [.send(frame, on: socket)]
        case .failure(let reason):
            return fail(reason)
        }
    }

    private mutating func applyCreateSessionReply(_ response: GatewayResponse, authority: Bool, on socket: SocketID) -> [GatewayEffect] {
        switch response {
        case .error:
            return fail(.serverError)
        case .result(_, let value):
            if authority {
                guard value.objectValue != nil else { return fail(.unreadableReply) }
                return sendConfirmingLookup(on: socket, titleConflict: false)
            }
            guard let object = value.objectValue,
                  let runtimeID = object["session_id"]?.stringValue,
                  GatewayFrameCodec.isValidIdentifier(runtimeID)
            else { return fail(.unreadableReply) }
            let id = allocateRequestID()
            pending = .title(id: id)
            return [.send(GatewayFrameCodec.encodeSessionTitle(id: id, sessionID: runtimeID, title: Self.botChatTitle), on: socket)]
        }
    }

    private mutating func applyTitleReply(_ response: GatewayResponse, on socket: SocketID) -> [GatewayEffect] {
        switch response {
        case .error(_, let code):
            guard code == 4022 else { return fail(.unconfirmed) }
            return sendConfirmingLookup(on: socket, titleConflict: true)
        case .result(_, let value):
            guard let object = value.objectValue,
                  object["pending"]?.boolValue == false,
                  let title = object["title"]?.stringValue,
                  isExactBotChatTitle(title)
            else { return fail(.unconfirmed) }
            return sendConfirmingLookup(on: socket, titleConflict: false)
        }
    }

    private mutating func applyConfirmReply(_ response: GatewayResponse, titleConflict: Bool) -> [GatewayEffect] {
        switch parseLookup(response) {
        case .found(let chat): status = .found(chat)
        case .missing: status = .failed(titleConflict ? .titleUnavailable : .unconfirmed)
        case .failure(let reason): status = .failed(reason)
        }
        return []
    }

    private mutating func sendConfirmingLookup(on socket: SocketID, titleConflict: Bool) -> [GatewayEffect] {
        let id = allocateRequestID()
        pending = .confirm(id: id, titleConflict: titleConflict)
        return [.send(GatewayFrameCodec.encodeSessionList(id: id, profile: bot.profileID, title: Self.botChatTitle), on: socket)]
    }

    private enum LookupOutcome {
        case found(BotChat), missing, failure(BotChatLookupFailure)
    }

    private func parseLookup(_ response: GatewayResponse) -> LookupOutcome {
        switch response {
        case .error:
            return .failure(.serverError)
        case .result(_, let value):
            guard let object = value.objectValue,
                  let sessions = object["sessions"]?.arrayValue
            else { return .failure(.unreadableReply) }
            var matches: [BotChat] = []
            for entry in sessions {
                guard let row = entry.objectValue,
                      let id = row["id"]?.stringValue,
                      isAbsentOrString(row["title"]),
                      isAbsentOrString(row["root_title"]),
                      isAbsentOrString(row["resolved_id"])
                else { return .failure(.unreadableReply) }
                let title = row["title"]?.stringValue ?? ""
                let rootTitle = row["root_title"]?.stringValue ?? ""
                let resolvedID = row["resolved_id"]?.stringValue
                let matchesTitle = isExactBotChatTitle(rootTitle.isEmpty ? title : rootTitle)
                guard matchesTitle else { continue }
                guard GatewayFrameCodec.isValidIdentifier(id),
                      resolvedID.map(GatewayFrameCodec.isValidIdentifier) ?? true
                else { return .failure(.unreadableReply) }
                matches.append(BotChat(bot: bot, registryID: id, openID: resolvedID ?? id))
            }
            if matches.count > 1 { return .failure(.ambiguous) }
            if let match = matches.first { return .found(match) }
            if sessions.isEmpty { return .missing }
            return .failure(.unsupportedServer)
        }
    }

    static func isValidProfile(_ profile: String) -> Bool {
        !profile.isEmpty
            && profile == profile.trimmingCharacters(in: .whitespacesAndNewlines)
            && !profile.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private var hasValidProfile: Bool {
        Self.isValidProfile(bot.profileID)
    }

    private func isAbsentOrString(_ value: GatewayJSON?) -> Bool {
        guard let value else { return true }
        return value == .null || value.stringValue != nil
    }

    private func isExactBotChatTitle(_ title: String) -> Bool {
        title.utf8.elementsEqual(Self.botChatTitle.utf8)
    }

    private mutating func allocateRequestID() -> Int {
        let id = nextRequestID
        nextRequestID += 1
        return id
    }
}
