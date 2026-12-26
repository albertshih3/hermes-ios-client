import Foundation

struct SocketID: Equatable, Hashable, Sendable {
    let generation: Int
}

struct TranscriptRequest: Equatable, Sendable {
    let id: Int
    let session: SessionKey
    let sessionID: String
    let epoch: String
    let baselineSeq: Int
}

enum GatewayEffect: Equatable, Sendable {
    case send(String, on: SocketID)
    case fetchTranscript(TranscriptRequest)
}

enum GatewayStatus: Equatable, Sendable {
    case idle
    case awaitingReady
    case recovering
    case live
    case needsRetry
    case needsNewSocket
    case needsNewConversation
    /// The socket uses a format this reducer does not model.
    case wrongFormat
    case closed
}

struct DesktopOnlyRequest: Equatable, Sendable {
    let id: String
    let method: String
}

struct AnsweredApproval: Equatable, Sendable {
    let rpcRequestID: String
    let offer: ApprovalOffer
    let choice: ApprovalChoice
}

/// Pure gateway protocol reducer bound to one scoped conversation and one live
/// session id. One socket belongs to one conversation: read results carry no
/// session id, so sharing a socket between conversations would need a shared
/// client RPC id allocator first. Text frames in, recorded effects out. All
/// approval decisions are delegated to the existing `SessionApprovalGate`.
struct GatewayConversation: Equatable, Sendable {
    private static let maximumHeldLiveFrames = 1024
    private static let maximumRetainedEvents = 512

    private let maximumOpenRequests: Int
    private let maximumResolvedRequests: Int

    private static func successor(of value: Int) -> Int? {
        value == Int.max ? nil : value + 1
    }

    let session: SessionKey
    let sessionID: String

    private(set) var messages: [ChatMessage] = []
    private(set) var desktopOnlyRequests: [DesktopOnlyRequest] = []
    private(set) var answeredApprovals: [AnsweredApproval] = []

    var status: GatewayStatus {
        phase.status
    }

    private enum Phase: Equatable, Sendable {
        case idle
        case awaitingReady
        case baselineRead(id: Int)
        case transcript(TranscriptRequest)
        case coveringRead(id: Int, lastSeen: Int)
        case live
        case needsRetry(baseline: Bool)
        case needsNewSocket
        case needsNewConversation
        case wrongFormat
        case closed
        case loggedOut

        var status: GatewayStatus {
            switch self {
            case .idle:
                return .idle
            case .awaitingReady:
                return .awaitingReady
            case .baselineRead, .transcript, .coveringRead:
                return .recovering
            case .live:
                return .live
            case .needsRetry:
                return .needsRetry
            case .needsNewSocket:
                return .needsNewSocket
            case .needsNewConversation:
                return .needsNewConversation
            case .wrongFormat:
                return .wrongFormat
            case .closed, .loggedOut:
                return .closed
            }
        }

        var isReading: Bool {
            switch self {
            case .baselineRead, .transcript, .coveringRead:
                return true
            default:
                return false
            }
        }

        var isBaselineInProgress: Bool {
            switch self {
            case .baselineRead, .transcript:
                return true
            default:
                return false
            }
        }
    }

    private let hasValidSessionID: Bool
    private var gate: SessionApprovalGate
    private var phase: Phase = .idle
    private var socketGeneration = 0
    private var currentSocket: SocketID?
    private var epoch: String?
    private var cursor: Int?
    private var nextReadID = 1
    private var nextTranscriptID = 1
    private var consecutiveReads = 0
    private var observedRequests: [String: ObservedRequest] = [:]
    private var openRequestIDs: Set<String> = []
    private var resolvedRequestIDs: Set<String> = []
    private var eventContentBySeq: [Int: GatewayFingerprint] = [:]
    private var eventRetentionOrder = [Int](repeating: 0, count: 512)
    private var eventRetentionStart = 0
    private var eventRetentionCount = 0
    private var heldEvents: [HeldEvent] = []
    private var heldRequests: [HeldRequest] = []

    private struct HeldEvent: Equatable, Sendable {
        let seq: Int
        let fingerprint: GatewayFingerprint
    }

    private struct HeldRequest: Equatable, Sendable {
        let id: String
        let observation: ObservedRequest
    }

    private enum ObservedRequest: Equatable, Sendable {
        case approval(method: String, content: GatewayFingerprint)
        case desktopOnly(method: String)
        case invalidEnvelope(method: String)

        func matches(_ other: ObservedRequest) -> Bool {
            switch (self, other) {
            case (.desktopOnly(let left), .desktopOnly(let right)):
                return left == right
            case (.approval(let leftMethod, let leftContent), .approval(let rightMethod, let rightContent)):
                return leftMethod == rightMethod && leftContent == rightContent
            case (.invalidEnvelope(let left), .invalidEnvelope(let right)):
                return left == right
            default:
                return false
            }
        }
    }

    init(
        session: SessionKey,
        sessionID: String,
        maximumOpenRequests: Int = 1024,
        maximumResolvedRequests: Int = 65_536
    ) {
        self.session = session
        self.sessionID = sessionID
        self.hasValidSessionID = GatewayFrameCodec.isValidIdentifier(sessionID)
        self.maximumOpenRequests = maximumOpenRequests
        self.maximumResolvedRequests = maximumResolvedRequests
        self.gate = SessionApprovalGate(session: session)
    }

    mutating func openSocket() -> SocketID {
        socketGeneration += 1
        let socket = SocketID(generation: socketGeneration)
        if !hasValidSessionID || phase == .loggedOut || phase == .needsNewConversation {
            return socket
        }
        currentSocket = socket
        gate.prepareNewSocket()
        phase = .awaitingReady
        clearHeldAndObservations()
        consecutiveReads = 0
        answeredApprovals = []
        return socket
    }

    mutating func receive(_ text: String, on socket: SocketID) -> [GatewayEffect] {
        guard phase != .loggedOut, socket == currentSocket else { return [] }
        switch GatewayFrameCodec.decode(text) {
        case .failure:
            return handleMalformedFrame(on: socket)
        case .success(let frame):
            return apply(frame, on: socket)
        }
    }

    mutating func socketClosed(_ socket: SocketID) {
        guard socket == currentSocket else { return }
        currentSocket = nil
        gate.disconnect()
        clearHeldAndObservations()
        phase = .closed
    }

    mutating func receiveTranscript(
        _ messages: [ChatMessage],
        for request: TranscriptRequest
    ) -> [GatewayEffect] {
        guard let socket = currentSocket,
              case .transcript(let expected) = phase,
              expected == request
        else { return [] }
        gate.disconnect()
        self.messages = messages
        cursor = request.baselineSeq
        return requestRead(on: socket, forceBaseline: false)
    }

    mutating func transcriptFailed(_ request: TranscriptRequest) {
        guard case .transcript(let expected) = phase, expected == request else { return }
        gate.disconnect()
        phase = .needsRetry(baseline: true)
    }

    mutating func retry() -> [GatewayEffect] {
        guard let socket = currentSocket,
              case .needsRetry(let baselineNeeded) = phase,
              epoch != nil
        else { return [] }
        return requestRead(
            on: socket,
            allowFromNeedsRetry: true,
            forceBaseline: baselineNeeded ? true : nil
        )
    }

    mutating func logOut() {
        guard hasValidSessionID else { return }
        currentSocket = nil
        gate = SessionApprovalGate(session: session)
        epoch = nil
        cursor = nil
        messages = []
        desktopOnlyRequests = []
        answeredApprovals = []
        openRequestIDs = []
        resolvedRequestIDs = []
        observedRequests = [:]
        clearEventRetention()
        heldEvents = []
        heldRequests = []
        consecutiveReads = 0
        phase = .loggedOut
    }

    mutating func decide(
        token: ApprovalDecisionToken,
        choice: ApprovalChoice,
        now: Int
    ) -> (ApprovalDecision, [GatewayEffect]) {
        guard phase == .live, let socket = currentSocket else {
            return (.rejected(.suspended), [])
        }
        let decision = gate.decide(token: token, choice: choice, now: now)
        switch decision {
        case .accepted(let rpcRequestID, let acceptedChoice):
            answeredApprovals.append(
                AnsweredApproval(
                    rpcRequestID: rpcRequestID,
                    offer: token.offer,
                    choice: acceptedChoice
                )
            )
            let encoded = GatewayFrameCodec.encodeApprovalAnswer(id: rpcRequestID, choice: acceptedChoice)
            return (decision, [.send(encoded, on: socket)])
        case .rejected:
            return (decision, [])
        }
    }

    func presentedApprovals() -> [PresentedApproval] {
        guard phase == .live else { return [] }
        return gate.presentedApprovals()
    }

    // MARK: - Frame application

    private mutating func apply(_ frame: GatewayFrame, on socket: SocketID) -> [GatewayEffect] {
        if phase == .awaitingReady {
            guard case .ready(let newEpoch, let sessionAuthority) = frame else {
                if case .ignored = frame { return [] }
                burnSocket()
                return []
            }
            if sessionAuthority {
                currentSocket = nil
                clearHeldAndObservations()
                gate.disconnect()
                phase = .wrongFormat
                return []
            }
            return applyReady(newEpoch, on: socket)
        }
        switch frame {
        case .ready:
            burnSocket()
            return []
        case .ignored:
            return []
        case .serverRequest(let request):
            return applyLiveServerRequest(request, on: socket)
        case .sessionEvent(let event):
            return applySessionEvent(event, on: socket)
        case .response(let response):
            return applyResponse(response, on: socket)
        }
    }

    private mutating func handleMalformedFrame(on socket: SocketID) -> [GatewayEffect] {
        if phase == .awaitingReady {
            burnSocket()
            return []
        }
        guard epoch != nil, phase != .needsNewSocket, phase != .needsNewConversation, phase != .closed else {
            return []
        }
        if case .needsRetry = phase {
            gate.disconnect()
            return []
        }
        return requestRead(on: socket)
    }

    private mutating func burnSocket() {
        currentSocket = nil
        clearHeldAndObservations()
        gate.disconnect()
        phase = .needsNewSocket
    }

    private mutating func applyReady(_ newEpoch: String, on socket: SocketID) -> [GatewayEffect] {
        let sameEpoch = epoch == newEpoch
        if !sameEpoch {
            epoch = newEpoch
            cursor = nil
            resolvedRequestIDs = []
            observedRequests = [:]
            openRequestIDs = []
            clearEventRetention()
            heldEvents = []
            heldRequests = []
            desktopOnlyRequests = []
            messages = []
        } else {
            epoch = newEpoch
        }
        gate.applyGatewayReady(epoch: newEpoch)
        return requestRead(on: socket)
    }

    private mutating func requestRead(
        on socket: SocketID,
        allowFromNeedsRetry: Bool = false,
        forceBaseline: Bool? = nil
    ) -> [GatewayEffect] {
        guard socket == currentSocket, epoch != nil else { return [] }
        let retryBaseline: Bool?
        if case .needsRetry(let baselineInProgress) = phase {
            guard allowFromNeedsRetry else {
                gate.disconnect()
                return []
            }
            retryBaseline = baselineInProgress
        } else {
            switch phase {
            case .loggedOut, .closed, .needsNewSocket, .needsNewConversation, .wrongFormat, .idle:
                return []
            default:
                retryBaseline = nil
            }
        }
        gate.disconnect()
        let baselineNeeded: Bool
        if let forceBaseline {
            baselineNeeded = forceBaseline
        } else if let retryBaseline {
            baselineNeeded = retryBaseline
        } else if phase.isBaselineInProgress {
            baselineNeeded = true
        } else {
            baselineNeeded = cursor == nil
        }
        if allowFromNeedsRetry {
            consecutiveReads = 0
        }
        guard consecutiveReads < 3 else {
            phase = .needsRetry(baseline: baselineNeeded)
            return []
        }
        heldEvents = []
        if !heldRequests.isEmpty {
            for held in heldRequests {
                guard openRequestIDs.contains(held.id) || openRequestIDs.count < maximumOpenRequests else {
                    heldRequests = []
                    burnSocket()
                    return []
                }
                openRequestIDs.insert(held.id)
            }
            heldRequests = []
        }
        consecutiveReads += 1
        let id = nextReadID
        nextReadID += 1
        if baselineNeeded {
            phase = .baselineRead(id: id)
            let frame = GatewayFrameCodec.encodeSessionEventsSince(
                id: id,
                sessionID: sessionID,
                lastSeen: 0
            )
            return [.send(frame, on: socket)]
        }
        let lastSeen = cursor ?? 0
        phase = .coveringRead(id: id, lastSeen: lastSeen)
        let frame = GatewayFrameCodec.encodeSessionEventsSince(
            id: id,
            sessionID: sessionID,
            lastSeen: lastSeen
        )
        return [.send(frame, on: socket)]
    }

    private mutating func applyResponse(_ response: GatewayResponse, on socket: SocketID) -> [GatewayEffect] {
        switch phase {
        case .baselineRead(let id):
            guard response.id == id else { return [] }
            switch response {
            case .error:
                gate.disconnect()
                phase = .needsRetry(baseline: true)
                return []
            case .result(_, let value):
                return applyBaselineResult(value, on: socket)
            }
        case .coveringRead(let id, _):
            guard response.id == id else { return [] }
            switch response {
            case .error:
                gate.disconnect()
                phase = .needsRetry(baseline: false)
                return []
            case .result(_, let value):
                return applyReadResult(value, on: socket)
            }
        default:
            return []
        }
    }

    private mutating func applyBaselineResult(_ value: GatewayJSON, on socket: SocketID) -> [GatewayEffect] {
        guard let object = value.objectValue,
              let latestSeq = object["latest_seq"]?.strictIntValue,
              latestSeq >= 0,
              let responseEpoch = object["epoch"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(responseEpoch),
              responseEpoch == epoch,
              object["events"]?.arrayValue != nil,
              object["open_requests"]?.arrayValue != nil
        else {
            return requestRead(on: socket, forceBaseline: true)
        }
        if let existing = cursor, latestSeq < existing {
            return requestRead(on: socket, forceBaseline: true)
        }
        let transcript = TranscriptRequest(
            id: nextTranscriptID,
            session: session,
            sessionID: sessionID,
            epoch: epoch ?? "",
            baselineSeq: latestSeq
        )
        nextTranscriptID += 1
        phase = .transcript(transcript)
        return [.fetchTranscript(transcript)]
    }

    private mutating func applyReadResult(_ value: GatewayJSON, on socket: SocketID) -> [GatewayEffect] {
        guard let object = value.objectValue,
              let latestSeq = object["latest_seq"]?.strictIntValue,
              latestSeq >= 0,
              let responseEpoch = object["epoch"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(responseEpoch),
              responseEpoch == epoch,
              let truncated = object["truncated"]?.boolValue
        else {
            return requestRead(on: socket)
        }
        if truncated {
            return requestRead(on: socket, forceBaseline: true)
        }
        guard let events = object["events"]?.arrayValue,
              let count = object["count"]?.strictIntValue, count >= 0,
              count == events.count,
              let openRequests = object["open_requests"]?.arrayValue
        else {
            return requestRead(on: socket)
        }

        var lastSeen = 0
        if case .coveringRead(_, let seen) = phase {
            lastSeen = seen
        }
        var parsedEvents: [GatewaySessionEvent] = []
        let firstExpected = Self.successor(of: lastSeen)
        if let firstJSON = events.first {
            guard let firstEvent = decodeReadEvent(firstJSON),
                  let firstExpected,
                  firstEvent.seq <= latestSeq
            else {
                return requestRead(on: socket)
            }
            if firstEvent.seq > firstExpected {
                return requestRead(on: socket, forceBaseline: true)
            }
        }
        var expectedSeq = firstExpected
        for eventJSON in events {
            guard let expected = expectedSeq,
                  let event = decodeReadEvent(eventJSON),
                  event.seq == expected,
                  event.seq <= latestSeq
            else {
                return requestRead(on: socket)
            }
            parsedEvents.append(event)
            expectedSeq = Self.successor(of: expected)
        }
        let lastEventSeq = parsedEvents.last?.seq ?? lastSeen
        guard lastEventSeq <= latestSeq else {
            return requestRead(on: socket)
        }

        for event in parsedEvents {
            if case .requestCancel(let cancel) = event.payload {
                guard markResolved(cancel.id) else { return [] }
                gate.withdrawLive(rpcRequestID: cancel.id)
            }
        }

        var decodedOpenRequests: [GatewayServerRequest] = []
        var seenOpenIDs: Set<String> = []
        for entry in openRequests {
            guard let raw = decodeOpenRequestEntry(entry),
                  seenOpenIDs.insert(raw.id).inserted
            else {
                return requestRead(on: socket)
            }
            if resolvedRequestIDs.contains(raw.id) {
                return requestRead(on: socket)
            }
            decodedOpenRequests.append(raw)
        }
        guard seenOpenIDs.count <= maximumOpenRequests else {
            burnSocket()
            return []
        }

        if lastEventSeq < latestSeq {
            for event in parsedEvents {
                storeEventContent(event)
            }
            cursor = lastEventSeq
            return requestRead(on: socket)
        }

        for event in parsedEvents {
            storeEventContent(event)
        }
        cursor = latestSeq

        if let mergeEffects = mergeHeldEventsAfterRead(on: socket) {
            return mergeEffects
        }

        for openKey in openRequestIDs where !seenOpenIDs.contains(openKey) {
            guard markResolved(openKey) else { return [] }
        }

        var remainingHeld: [HeldRequest] = []
        for held in heldRequests {
            if resolvedRequestIDs.contains(held.id) {
                continue
            }
            if let snapshot = decodedOpenRequests.first(where: { $0.id == held.id }) {
                let snapshotObservation = classifyValidRequest(snapshot).0
                if held.observation.matches(snapshotObservation) {
                    continue
                }
            }
            remainingHeld.append(held)
        }
        heldRequests = remainingHeld
        if !heldRequests.isEmpty {
            return requestRead(on: socket)
        }

        var serverRequests: [ServerRequest] = []
        var rebuiltDesktopOnly: [DesktopOnlyRequest] = []
        for raw in decodedOpenRequests {
            let (newObservation, offer) = classifyValidRequest(raw)
            observedRequests[raw.id] = newObservation
            if let offer {
                serverRequests.append(approvalServerRequest(from: raw, offer: offer))
            } else {
                rebuiltDesktopOnly.append(DesktopOnlyRequest(id: raw.id, method: raw.method))
            }
        }
        desktopOnlyRequests = rebuiltDesktopOnly
        openRequestIDs = seenOpenIDs

        let recovery = AuthoritativeRecovery(
            session: session,
            epoch: epoch ?? "",
            latestSeq: cursor ?? 0,
            entries: [],
            openRequests: serverRequests
        )
        let result = gate.applyRecovery(recovery)
        if case .recoveryRejected = result {
            return requestRead(on: socket)
        }
        phase = .live
        consecutiveReads = 0
        return []
    }

    private mutating func mergeHeldEventsAfterRead(on socket: SocketID) -> [GatewayEffect]? {
        guard !heldEvents.isEmpty else { return nil }
        let sorted = heldEvents.sorted { $0.seq < $1.seq }
        var needsFollowUp = false
        for event in sorted {
            guard let currentCursor = cursor else { break }
            if event.seq <= currentCursor {
                if let existing = eventContentBySeq[event.seq], existing != event.fingerprint {
                    needsFollowUp = true
                }
                continue
            }
            if Self.successor(of: currentCursor) == event.seq {
                storeEventFingerprint(event.fingerprint, seq: event.seq)
                cursor = event.seq
                continue
            }
            heldEvents = []
            return requestRead(on: socket)
        }
        heldEvents = []
        if needsFollowUp {
            return requestRead(on: socket)
        }
        return nil
    }

    private func decodeReadEvent(_ entry: GatewayJSON) -> GatewaySessionEvent? {
        guard let params = entry.objectValue,
              let event = GatewayFrameCodec.decodeSessionEventParams(params),
              event.sessionID == sessionID
        else { return nil }
        return event
    }

    private func classifyValidRequest(_ request: GatewayServerRequest) -> (ObservedRequest, ApprovalOffer?) {
        if let offer = GatewayApprovalParser.offer(for: request, session: session) {
            let content = GatewayFingerprint.request(method: request.method, params: request.params)
            return (.approval(method: request.method, content: content), offer)
        }
        return (.desktopOnly(method: request.method), nil)
    }

    private func requestObservation(for request: GatewayServerRequest) -> (ObservedRequest, ApprovalOffer?) {
        guard let params = request.params.objectValue,
              params["session_id"]?.stringValue == sessionID
        else {
            return (.invalidEnvelope(method: request.method), nil)
        }
        return classifyValidRequest(request)
    }

    private mutating func applyLiveServerRequest(
        _ request: GatewayServerRequest,
        on socket: SocketID
    ) -> [GatewayEffect] {
        if let params = request.params.objectValue,
           let requestSessionID = params["session_id"]?.stringValue,
           !requestSessionID.isEmpty,
           requestSessionID != sessionID {
            return []
        }
        let key = request.id
        if resolvedRequestIDs.contains(key) {
            return requestRead(on: socket)
        }
        let (requestClassification, liveOffer) = requestObservation(for: request)
        let existingObservation = observedRequests[key]
        if let existingObservation {
            if existingObservation.matches(requestClassification) {
                return []
            }
            return requestRead(on: socket)
        }
        if case .needsRetry = phase {
            return []
        }
        observedRequests[key] = requestClassification
        if phase.isReading {
            if heldEvents.count + heldRequests.count >= Self.maximumHeldLiveFrames {
                clearHeldAndObservations()
                return requestRead(on: socket, forceBaseline: true)
            }
            heldRequests.append(
                HeldRequest(
                    id: request.id,
                    observation: requestClassification
                )
            )
            return []
        }
        guard openRequestIDs.contains(key) || openRequestIDs.count < maximumOpenRequests else {
            burnSocket()
            return []
        }
        openRequestIDs.insert(key)
        if let offer = liveOffer {
            gate.offerLive(offer)
        } else {
            recordDesktopOnly(id: request.id, method: request.method)
        }
        return []
    }

    private mutating func applySessionEvent(
        _ event: GatewaySessionEvent,
        on socket: SocketID
    ) -> [GatewayEffect] {
        guard event.sessionID == sessionID else { return [] }
        let fingerprint = GatewayFingerprint.event(event)
        if case .requestCancel(let cancel) = event.payload {
            guard markResolved(cancel.id) else { return [] }
            gate.withdrawLive(rpcRequestID: cancel.id)
        }
        let held = HeldEvent(seq: event.seq, fingerprint: fingerprint)
        if phase.isReading {
            return holdEvent(held, on: socket)
        }
        if case .needsRetry = phase {
            return []
        }
        guard phase == .live, let currentCursor = cursor else { return [] }
        if event.seq <= currentCursor {
            if let existing = eventContentBySeq[event.seq], existing != fingerprint {
                return requestRead(on: socket)
            }
            return []
        }
        if Self.successor(of: currentCursor) == event.seq {
            storeEventFingerprint(fingerprint, seq: event.seq)
            cursor = event.seq
            return []
        }
        return requestRead(on: socket)
    }

    private mutating func holdEvent(_ event: HeldEvent, on socket: SocketID) -> [GatewayEffect] {
        if heldEvents.count + heldRequests.count >= Self.maximumHeldLiveFrames {
            clearHeldAndObservations()
            return requestRead(on: socket, forceBaseline: true)
        }
        heldEvents.append(event)
        return []
    }

    private mutating func storeEventContent(_ event: GatewaySessionEvent) {
        storeEventFingerprint(GatewayFingerprint.event(event), seq: event.seq)
    }

    private mutating func storeEventFingerprint(_ fingerprint: GatewayFingerprint, seq: Int) {
        if eventContentBySeq[seq] != nil {
            eventContentBySeq[seq] = fingerprint
            return
        }
        if eventRetentionCount == Self.maximumRetainedEvents {
            let oldest = eventRetentionOrder[eventRetentionStart]
            eventRetentionStart = (eventRetentionStart + 1) % Self.maximumRetainedEvents
            eventRetentionCount -= 1
            eventContentBySeq.removeValue(forKey: oldest)
        }
        eventRetentionOrder[(eventRetentionStart + eventRetentionCount) % Self.maximumRetainedEvents] = seq
        eventRetentionCount += 1
        eventContentBySeq[seq] = fingerprint
    }

    private mutating func clearHeldAndObservations() {
        heldEvents = []
        heldRequests = []
        observedRequests = [:]
    }

    private mutating func clearEventRetention() {
        eventContentBySeq = [:]
        eventRetentionOrder = [Int](repeating: 0, count: Self.maximumRetainedEvents)
        eventRetentionStart = 0
        eventRetentionCount = 0
    }

    private mutating func markResolved(_ id: String) -> Bool {
        if resolvedRequestIDs.contains(id) {
            return true
        }
        guard resolvedRequestIDs.count < maximumResolvedRequests else {
            currentSocket = nil
            heldEvents = []
            heldRequests = []
            observedRequests = [:]
            gate.disconnect()
            phase = .needsNewConversation
            return false
        }
        resolvedRequestIDs.insert(id)
        observedRequests.removeValue(forKey: id)
        openRequestIDs.remove(id)
        desktopOnlyRequests.removeAll { $0.id == id }
        heldRequests.removeAll { $0.id == id }
        return true
    }

    private func decodeOpenRequestEntry(_ entry: GatewayJSON) -> GatewayServerRequest? {
        guard let object = entry.objectValue,
              let id = object["id"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(id),
              let method = object["method"]?.stringValue, !method.isEmpty,
              let params = object["params"],
              let paramsObject = params.objectValue,
              paramsObject["session_id"]?.stringValue == sessionID
        else { return nil }
        return GatewayServerRequest(id: id, method: method, params: params)
    }

    private mutating func recordDesktopOnly(id: String, method: String) {
        if !desktopOnlyRequests.contains(where: { $0.id == id && $0.method == method }) {
            desktopOnlyRequests.append(DesktopOnlyRequest(id: id, method: method))
        }
    }

    private func approvalServerRequest(from request: GatewayServerRequest, offer: ApprovalOffer) -> ServerRequest {
        ServerRequest(
            id: request.id,
            scope: session.scope,
            conversationID: session.conversationID,
            payload: .approval(offer)
        )
    }

}
