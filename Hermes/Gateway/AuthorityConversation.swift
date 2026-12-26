import Foundation

enum AuthorityAnswerOutcome: Equatable, Sendable {
    /// The answer request was sent and is awaiting a reply.
    case sending
    /// The server confirmed the choice; the only outcome that may be shown as allowed or denied.
    case confirmed
    /// The answer did not take effect (already resolved or a 4001 refusal).
    case notApplied
    /// No trustworthy reply arrived; the server may or may not have applied the choice.
    case unknown
}

struct AuthorityAnswer: Equatable, Sendable {
    let promptID: String
    let offer: ApprovalOffer
    let choice: ApprovalChoice
    var outcome: AuthorityAnswerOutcome
}

/// Pure reducer for the newer session-authority format: one socket per
/// instance, text frames in, [GatewayEffect] out. A resume snapshot seeds the
/// chat epoch, cursor and prompts; all decisions go through SessionApprovalGate.
struct AuthorityConversation: Equatable, Sendable {
    private static let maxHeld = 1024

    let session: SessionKey
    let sessionID: String
    private let configured: Bool

    private(set) var desktopOnlyRequests: [DesktopOnlyRequest] = []
    private(set) var answers: [AuthorityAnswer] = []

    var status: GatewayStatus {
        phase.status
    }

    private enum Phase: Equatable, Sendable {
        case idle
        case awaitingReady
        case reading(id: Int)
        case live
        case needsRetry
        /// The socket announced the legacy format instead of session authority.
        case wrongFormat
        case needsNewSocket
        case closed
        case loggedOut

        var status: GatewayStatus {
            switch self {
            case .idle:
                return .idle
            case .awaitingReady:
                return .awaitingReady
            case .reading:
                return .recovering
            case .live:
                return .live
            case .needsRetry:
                return .needsRetry
            case .wrongFormat:
                return .wrongFormat
            case .needsNewSocket:
                return .needsNewSocket
            case .closed, .loggedOut:
                return .closed
            }
        }

        var isReading: Bool {
            if case .reading = self {
                return true
            }
            return false
        }
    }

    private struct PromptContent: Equatable, Sendable {
        let executionGeneration: Int
        let offer: ApprovalOffer?
        let method: String
    }

    private struct ParsedPrompt: Equatable, Sendable {
        let promptID: String
        let content: PromptContent
    }

    private struct ValidatedSnapshot: Equatable, Sendable {
        let sessionID: String
        let epoch: String
        let lastSequence: Int
        let prompts: [ParsedPrompt]
    }

    private var phase: Phase = .idle
    private var socketGeneration = 0
    private var currentSocket: SocketID?
    private var nextRequestID = 1
    private var consecutiveReads = 0
    private var chatEpoch: String?
    private var liveID: String
    private var cursor = 0
    private var gate: SessionApprovalGate
    private var heldEvents: [GatewaySessionEvent] = []
    private var promptContents: [String: PromptContent] = [:]
    private var closedPromptIDs: Set<String> = []
    private var pendingAnswers: [Int: String] = [:]

    init(session: SessionKey, sessionID: String) {
        self.session = session
        self.sessionID = sessionID
        self.liveID = sessionID
        self.configured = GatewayFrameCodec.isValidIdentifier(sessionID)
            && BotChatLookup.isValidProfile(session.scope.profileID)
        self.gate = SessionApprovalGate(session: session)
    }

    mutating func openSocket() -> SocketID {
        socketGeneration += 1
        let socket = SocketID(generation: socketGeneration)
        guard configured, phase != .loggedOut else { return socket }
        markPendingAnswersUnknown()
        currentSocket = socket
        gate.prepareNewSocket()
        phase = .awaitingReady
        consecutiveReads = 0
        clearTransient()
        cursor = 0
        liveID = sessionID
        return socket
    }

    mutating func socketClosed(_ socket: SocketID) {
        guard socket == currentSocket, phase != .loggedOut else { return }
        markPendingAnswersUnknown()
        currentSocket = nil
        gate.disconnect()
        phase = .closed
        clearTransient()
        cursor = 0
    }

    mutating func retry() -> [GatewayEffect] {
        guard let socket = currentSocket, case .needsRetry = phase else { return [] }
        return requestRead(on: socket, fromRetry: true)
    }

    mutating func receive(_ text: String, on socket: SocketID) -> [GatewayEffect] {
        guard socket == currentSocket, phase != .loggedOut else { return [] }
        switch GatewayFrameCodec.decode(text) {
        case .failure:
            return handleMalformedFrame(on: socket)
        case .success(let frame):
            return apply(frame, on: socket)
        }
    }

    func presentedApprovals() -> [PresentedApproval] {
        guard phase == .live, currentSocket != nil else { return [] }
        return gate.presentedApprovals()
    }

    mutating func decide(
        token: ApprovalDecisionToken,
        choice: ApprovalChoice,
        now: Int
    ) -> (ApprovalDecision, [GatewayEffect]) {
        guard phase == .live,
              let socket = currentSocket,
              let prompt = promptContents[token.rpcRequestID],
              prompt.offer != nil
        else {
            return (.rejected(.suspended), [])
        }
        let decision = gate.decide(token: token, choice: choice, now: now)
        guard case .accepted(let promptID, let acceptedChoice) = decision else {
            return (decision, [])
        }
        let id = allocateRequestID()
        let frame = GatewayFrameCodec.encodeApprovalRespond(
            id: id,
            profile: session.scope.profileID,
            sessionID: liveID,
            executionGeneration: prompt.executionGeneration,
            promptID: promptID,
            choice: acceptedChoice
        )
        pendingAnswers[id] = promptID
        recordAnswer(
            AuthorityAnswer(
                promptID: promptID,
                offer: token.offer,
                choice: acceptedChoice,
                outcome: .sending
            )
        )
        consecutiveReads = 0
        return (decision, [.send(frame, on: socket)])
    }

    mutating func logOut() {
        guard configured else { return }
        currentSocket = nil
        gate = SessionApprovalGate(session: session)
        phase = .loggedOut
        chatEpoch = nil
        liveID = sessionID
        cursor = 0
        consecutiveReads = 0
        clearTransient()
        answers = []
        closedPromptIDs = []
        pendingAnswers = [:]
    }

    // MARK: - Frame application

    private mutating func apply(_ frame: GatewayFrame, on socket: SocketID) -> [GatewayEffect] {
        if phase == .awaitingReady {
            switch frame {
            case .ignored:
                return []
            case .ready(_, let authority):
                guard authority else {
                    dropSocket(to: .wrongFormat)
                    return []
                }
                return requestRead(on: socket)
            default:
                burnSocket()
                return []
            }
        }
        switch frame {
        case .ready:
            burnSocket()
            return []
        case .ignored, .serverRequest:
            return []
        case .sessionEvent(let event):
            if case .needsRetry = phase {
                return []
            }
            if phase == .live {
                return applyEvent(event) ? requestRead(on: socket) : []
            }
            return phase.isReading ? holdEvent(event, on: socket) : []
        case .response(let response):
            return applyResponse(response, on: socket)
        }
    }

    private mutating func handleMalformedFrame(on socket: SocketID) -> [GatewayEffect] {
        switch phase {
        case .awaitingReady:
            burnSocket()
            return []
        case .reading, .live:
            return requestRead(on: socket)
        default:
            return []
        }
    }

    private mutating func holdEvent(_ event: GatewaySessionEvent, on socket: SocketID) -> [GatewayEffect] {
        guard heldEvents.count < Self.maxHeld else {
            return requestRead(on: socket)
        }
        heldEvents.append(event)
        return []
    }

    private mutating func applyResponse(_ response: GatewayResponse, on socket: SocketID) -> [GatewayEffect] {
        if case .reading(let id) = phase, response.id == id {
            switch response {
            case .error:
                heldEvents = []
                phase = .needsRetry
                return []
            case .result(_, let value):
                return applySnapshot(value, on: socket)
            }
        }
        if let promptID = pendingAnswers[response.id] {
            return applyAnswerResponse(response, pendingPromptID: promptID, on: socket)
        }
        return []
    }

    private mutating func applySnapshot(_ value: GatewayJSON, on socket: SocketID) -> [GatewayEffect] {
        guard let snapshot = validateSnapshot(value) else {
            return requestRead(on: socket)
        }
        return applySnapshot(snapshot, on: socket)
    }

    private func validateSnapshot(_ value: GatewayJSON) -> ValidatedSnapshot? {
        guard let object = value.objectValue,
              let returnedID = object["session_id"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(returnedID),
              let epoch = object["replay_epoch"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(epoch),
              let lastSequence = object["last_sequence"]?.strictIntValue,
              lastSequence >= 0,
              let promptValues = object["prompts"]?.arrayValue
        else {
            return nil
        }
        var parsed: [ParsedPrompt] = []
        var seenIDs: Set<String> = []
        for promptValue in promptValues {
            guard let prompt = parsePrompt(promptValue),
                  seenIDs.insert(prompt.promptID).inserted
            else {
                return nil
            }
            parsed.append(prompt)
        }
        return ValidatedSnapshot(
            sessionID: returnedID,
            epoch: epoch,
            lastSequence: lastSequence,
            prompts: parsed
        )
    }

    private mutating func applySnapshot(_ snapshot: ValidatedSnapshot, on socket: SocketID) -> [GatewayEffect] {
        if let previous = chatEpoch, previous != snapshot.epoch {
            closedPromptIDs = []
            answers = []
            pendingAnswers = [:]
        }
        if chatEpoch != snapshot.epoch {
            chatEpoch = snapshot.epoch
            gate.applyGatewayReady(epoch: snapshot.epoch)
        }
        liveID = snapshot.sessionID
        cursor = snapshot.lastSequence
        let snapshotIDs = Set(snapshot.prompts.map(\.promptID))
        closedPromptIDs.formIntersection(snapshotIDs)
        gate.retainClosedPromptIDs(snapshotIDs)
        desktopOnlyRequests = []
        promptContents = [:]
        var openRequests: [ServerRequest] = []
        for prompt in snapshot.prompts where !closedPromptIDs.contains(prompt.promptID) {
            promptContents[prompt.promptID] = prompt.content
            if let offer = prompt.content.offer {
                guard !isAnswerOutstanding(prompt.promptID) else { continue }
                openRequests.append(
                    ServerRequest(
                        id: prompt.promptID,
                        scope: session.scope,
                        conversationID: session.conversationID,
                        payload: .approval(offer)
                    )
                )
            } else {
                desktopOnlyRequests.append(
                    DesktopOnlyRequest(id: prompt.promptID, method: prompt.content.method)
                )
            }
        }
        let recovery = AuthoritativeRecovery(
            session: session,
            epoch: snapshot.epoch,
            latestSeq: snapshot.lastSequence,
            entries: [],
            openRequests: openRequests
        )
        if case .recoveryRejected = gate.applyRecovery(recovery) {
            return requestRead(on: socket)
        }
        let held = heldEvents
        heldEvents = []
        for event in held where event.sessionID == liveID {
            if applyEvent(event) {
                return requestRead(on: socket)
            }
        }
        phase = .live
        return []
    }

    /// Returns true when a new read is required. Applying a numbered live event
    /// in order counts as progress and resets the automatic read budget.
    private mutating func applyEvent(_ event: GatewaySessionEvent) -> Bool {
        guard event.sessionID == liveID else { return false }
        guard let epoch = chatEpoch, event.replayEpoch == epoch else { return true }
        if event.seq <= cursor {
            return false
        }
        guard let next = Self.successor(of: cursor), event.seq == next else {
            return true
        }
        switch event.type {
        case "approval.request", "clarify.request":
            guard let payload = payloadValue(event.payload),
                  let prompt = parsePrompt(payload)
            else {
                return true
            }
            if applyPromptRequest(prompt) {
                return true
            }
        case "approval.settled", "clarify.settled":
            guard let payload = payloadValue(event.payload),
                  let promptID = parseSettledPromptID(payload)
            else {
                return true
            }
            closePrompt(promptID)
        default:
            break
        }
        cursor = event.seq
        consecutiveReads = 0
        return false
    }

    /// Returns true when an open prompt id changed content and needs a read.
    private mutating func applyPromptRequest(_ prompt: ParsedPrompt) -> Bool {
        if closedPromptIDs.contains(prompt.promptID) {
            return false
        }
        if let existing = promptContents[prompt.promptID] {
            return existing != prompt.content
        }
        promptContents[prompt.promptID] = prompt.content
        if isAnswerOutstanding(prompt.promptID) {
            return false
        }
        if let offer = prompt.content.offer {
            _ = gate.offerLive(offer)
        } else {
            let request = DesktopOnlyRequest(id: prompt.promptID, method: prompt.content.method)
            if !desktopOnlyRequests.contains(request) {
                desktopOnlyRequests.append(request)
            }
        }
        return false
    }

    private mutating func closePrompt(_ promptID: String) {
        closedPromptIDs.insert(promptID)
        promptContents.removeValue(forKey: promptID)
        desktopOnlyRequests.removeAll { $0.id == promptID }
        gate.withdrawLive(rpcRequestID: promptID)
    }

    private mutating func applyAnswerResponse(
        _ response: GatewayResponse,
        pendingPromptID: String,
        on socket: SocketID
    ) -> [GatewayEffect] {
        pendingAnswers.removeValue(forKey: response.id)
        switch response {
        case .error(_, let code):
            let outcome: AuthorityAnswerOutcome = code == 4001 ? .notApplied : .unknown
            setAnswerOutcome(pendingPromptID, outcome)
            return requestRead(on: socket)
        case .result(_, let value):
            guard let object = value.objectValue,
                  let status = object["status"]?.stringValue,
                  let promptID = object["prompt_id"]?.stringValue,
                  promptID == pendingPromptID
            else {
                setAnswerOutcome(pendingPromptID, .unknown)
                return requestRead(on: socket)
            }
            switch status {
            case "resolved":
                setAnswerOutcome(pendingPromptID, .confirmed)
                closePrompt(pendingPromptID)
            case "already_resolved":
                setAnswerOutcome(pendingPromptID, .notApplied)
                closePrompt(pendingPromptID)
            default:
                setAnswerOutcome(pendingPromptID, .unknown)
                return requestRead(on: socket)
            }
            return []
        }
    }

    private func parsePrompt(_ value: GatewayJSON) -> ParsedPrompt? {
        guard let object = value.objectValue,
              let kind = object["kind"]?.stringValue,
              let promptID = object["prompt_id"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(promptID),
              let generation = object["execution_generation"]?.strictIntValue,
              generation >= 0
        else {
            return nil
        }
        let offer = (kind == "approval"
            && isAllowedApprovalKind(object["approval_kind"])
            && isAbsentOrNull(object["edit"])
            && isAbsentOrNull(object["jobs"])
            && isAbsentOrNull(object["file_diff"])
            && isAbsentOrNull(object["effect"]))
            ? GatewayApprovalParser.offer(
                id: promptID,
                rpcRequestID: promptID,
                session: session,
                commandValue: nonNull(object["command"]),
                descriptionValue: nonNull(object["description"]),
                choicesValue: nonNull(object["choices"]),
                runsOn: parseRunsOn(object["runs_on"])
            )
            : nil
        let content = PromptContent(
            executionGeneration: generation,
            offer: offer,
            method: kind
        )
        return ParsedPrompt(promptID: promptID, content: content)
    }

    private func parseRunsOn(_ value: GatewayJSON?) -> String? {
        guard let raw = value?.stringValue, GatewayApprovalParser.hasVisibleText(raw) else {
            return nil
        }
        return GatewayApprovalParser.sanitize(raw)
    }

    private func parseSettledPromptID(_ payload: GatewayJSON) -> String? {
        guard let object = payload.objectValue,
              let promptID = object["prompt_id"]?.stringValue,
              GatewayFrameCodec.isValidIdentifier(promptID),
              let generation = object["execution_generation"]?.strictIntValue,
              generation >= 0
        else {
            return nil
        }
        return promptID
    }

    private func payloadValue(_ payload: GatewaySessionEvent.Payload) -> GatewayJSON? {
        if case .other(let value) = payload {
            return value
        }
        return nil
    }

    private func isAbsentOrNull(_ value: GatewayJSON?) -> Bool {
        guard let value else { return true }
        return value == .null
    }

    private func nonNull(_ value: GatewayJSON?) -> GatewayJSON? {
        guard let value, value != .null else { return nil }
        return value
    }

    private func isAllowedApprovalKind(_ value: GatewayJSON?) -> Bool {
        guard let value else { return true }
        switch value {
        case .null:
            return true
        case .string(let kind):
            return kind == "command"
        default:
            return false
        }
    }

    private mutating func requestRead(on socket: SocketID, fromRetry: Bool = false) -> [GatewayEffect] {
        guard socket == currentSocket, configured, phase != .loggedOut else { return [] }
        if case .needsRetry = phase {
            guard fromRetry else { return [] }
            consecutiveReads = 0
        } else if fromRetry {
            return []
        }
        switch phase {
        case .idle, .wrongFormat, .needsNewSocket, .closed, .loggedOut:
            return []
        default:
            break
        }
        gate.prepareNewSocket()
        clearTransient()
        guard consecutiveReads < 3 else {
            phase = .needsRetry
            return []
        }
        consecutiveReads += 1
        let id = allocateRequestID()
        phase = .reading(id: id)
        let frame = GatewayFrameCodec.encodeSessionResume(
            id: id,
            profile: session.scope.profileID,
            sessionID: sessionID
        )
        return [.send(frame, on: socket)]
    }

    private mutating func burnSocket() {
        dropSocket(to: .needsNewSocket)
    }

    private mutating func dropSocket(to next: Phase) {
        currentSocket = nil
        markPendingAnswersUnknown()
        clearTransient()
        cursor = 0
        gate.disconnect()
        phase = next
    }

    private mutating func clearTransient() {
        heldEvents = []
        desktopOnlyRequests = []
        promptContents = [:]
    }

    private mutating func markPendingAnswersUnknown() {
        for promptID in pendingAnswers.values {
            setAnswerOutcome(promptID, .unknown)
        }
        pendingAnswers = [:]
    }

    private mutating func setAnswerOutcome(_ promptID: String, _ outcome: AuthorityAnswerOutcome) {
        if let index = answers.firstIndex(where: { $0.promptID == promptID }) {
            answers[index].outcome = outcome
        }
    }

    private mutating func recordAnswer(_ answer: AuthorityAnswer) {
        if let index = answers.firstIndex(where: { $0.promptID == answer.promptID }) {
            answers[index] = answer
        } else {
            answers.append(answer)
        }
    }

    private func isAnswerOutstanding(_ promptID: String) -> Bool {
        pendingAnswers.values.contains(promptID)
    }

    private mutating func allocateRequestID() -> Int {
        let id = nextRequestID
        nextRequestID += 1
        return id
    }

    private static func successor(of value: Int) -> Int? {
        value == Int.max ? nil : value + 1
    }
}
