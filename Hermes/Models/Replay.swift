import Foundation

/// A server-initiated request surfaced to the client. `id` is the outer
/// JSON-RPC request ID used for live frames, open_requests, request.cancel and
/// responses. For approvals, `ApprovalOffer.id` is the distinct nested
/// business request_id and `ApprovalOffer.rpcRequestID` must equal `id`.
struct ServerRequest: Equatable, Sendable, Identifiable {
    enum Payload: Equatable, Sendable {
        case approval(ApprovalOffer)
    }

    let id: String
    let scope: AccountScope
    let conversationID: String
    let payload: Payload

    func hasValidEnvelope(for session: SessionKey) -> Bool {
        guard !id.isEmpty,
              scope == session.scope,
              conversationID == session.conversationID
        else { return false }
        switch payload {
        case .approval(let offer):
            return offer.scope == scope
                && offer.conversationID == conversationID
                && !offer.id.isEmpty
                && !offer.rpcRequestID.isEmpty
                && offer.rpcRequestID == id
        }
    }
}

/// Events carried on the session stream. Events are never rendered as replies.
enum SessionEvent: Equatable, Sendable {
    case requestResolved(requestID: String)
    case agentActivity(String)
}

/// Typed stream payloads: replies, events and server requests stay distinct.
enum StreamPayload: Equatable, Sendable {
    case reply(ChatMessage)
    case event(SessionEvent)
    case serverRequest(ServerRequest)
}

/// Epochs are opaque strings from the gateway; they are compared only for
/// equality, never ordered by size.
struct StreamEntry: Equatable, Sendable, Identifiable {
    let id: String
    let epoch: String
    let seq: Int
    let payload: StreamPayload
}

struct StreamCursor: Equatable, Sendable {
    let epoch: String?
    let lastSeq: Int
}

/// A replay response batch. Truncated responses require an explicit refetch;
/// gaps never advance the cursor. `gateway.ready` is modeled separately because
/// it only announces an opaque epoch and carries no sequence or snapshot.
struct ReplayBatch: Equatable, Sendable {
    let epoch: String
    let latestSeq: Int
    let truncated: Bool
    let entries: [StreamEntry]

    init(
        epoch: String,
        latestSeq: Int,
        truncated: Bool = false,
        entries: [StreamEntry]
    ) {
        self.epoch = epoch
        self.latestSeq = latestSeq
        self.truncated = truncated
        self.entries = entries
    }
}

/// Explicit fixture recovery input carrying authoritative history and a
/// non-optional authoritative open-request snapshot. This is a fixture model,
/// not a claim about a network endpoint.
struct AuthoritativeRecovery: Equatable, Sendable {
    let session: SessionKey
    let epoch: String
    let latestSeq: Int
    let entries: [StreamEntry]
    let openRequests: [ServerRequest]

    init(
        session: SessionKey,
        epoch: String,
        latestSeq: Int,
        entries: [StreamEntry] = [],
        openRequests: [ServerRequest]
    ) {
        self.session = session
        self.epoch = epoch
        self.latestSeq = latestSeq
        self.entries = entries
        self.openRequests = openRequests
    }
}

enum GatewayReadyOutcome: Equatable, Sendable {
    case sameEpoch(needsReconciliation: Bool)
    case newEpoch(previous: String?, epoch: String)
}

enum RecoveryRejection: Equatable, Sendable {
    case wrongSession(expected: SessionKey, received: SessionKey)
    case staleGeneration(currentEpoch: String, receivedEpoch: String)
    case incompleteCoverage(requiredSeq: Int, receivedSeq: Int)
    case invalidEntries
    case invalidEnvelope
    case invalidSnapshot
    case historySnapshotConflict
}

struct ReplayApplied: Equatable, Sendable {
    var acceptedEntries: [StreamEntry] = []
    var messages: [ChatMessage] = []
    var events: [SessionEvent] = []
    var openedRequests: [ServerRequest] = []
    var closedRequestIDs: [String] = []
    var openRequests: [ServerRequest] = []
    var duplicateCount: Int = 0
    var rejectedEnvelopeCount: Int = 0
    var startedNewEpoch: Bool = false
    var openRequestsActionable: Bool = true
}

enum RefetchReason: Equatable, Sendable {
    case truncated
}

enum BatchRejection: Equatable, Sendable {
    case negativeLatestSeq
    case invalidEntrySequence
    case entryPastLatestSeq
    case duplicateEntryID
    case conflictingSequence
    case conflictingRequest
    case sequenceOverflow
}

enum ReplayResult: Equatable, Sendable {
    case applied(ReplayApplied)
    case refetchRequired(reason: RefetchReason, epoch: String)
    case gap(expectedSeq: Int, receivedSeq: Int)
    case staleGeneration(currentEpoch: String?, receivedEpoch: String)
    case staleCursor(current: Int, receivedLatest: Int)
    case recoveryRejected(RecoveryRejection)
    case malformedBatch(BatchRejection)
}

/// Per-session pure replay tracker. Bound to one explicit session (scope +
/// conversation), uses opaque epochs by equality, suppresses approvals after
/// truncation/gap/epoch mismatch/disconnect, and clears suppression only when a
/// covering authoritative recovery snapshot is applied.
struct ReplayState: Equatable, Sendable {
    let session: SessionKey
    private(set) var epoch: String?
    private(set) var lastSeq: Int = 0
    private(set) var openRequests: [String: ServerRequest] = [:]
    private(set) var needsReconciliation: Bool = false
    /// Highest sequence observed per opaque epoch for this bound session.
    private(set) var recoveryHighWaterByEpoch: [String: Int] = [:]
    private var knownRequestIDs: Set<String> = []
    private var resolvedRequestIDs: Set<String> = []
    private var appliedEntryIDs: Set<String> = []

    init(session: SessionKey, needsReconciliation: Bool = false) {
        self.session = session
        self.needsReconciliation = needsReconciliation
    }

    var cursor: StreamCursor {
        StreamCursor(epoch: epoch, lastSeq: lastSeq)
    }

    var openRequestsActionable: Bool {
        !needsReconciliation
    }

    var openRequestIDs: Set<String> {
        Set(openRequests.keys)
    }

    /// Open requests that may be acted on. Empty while reconciliation is
    /// required or while approvals are suspended.
    var actionableOpenRequests: [ServerRequest] {
        guard openRequestsActionable else { return [] }
        return openRequests.values.sorted { $0.id < $1.id }
    }

    /// `gateway.ready` only announces an opaque epoch; it never carries a
    /// sequence or snapshot and never clears reconciliation by itself.
    @discardableResult
    mutating func applyGatewayReady(epoch: String) -> GatewayReadyOutcome {
        if self.epoch == epoch {
            return .sameEpoch(needsReconciliation: needsReconciliation)
        }
        let previous = self.epoch
        self.epoch = epoch
        lastSeq = 0
        openRequests = [:]
        knownRequestIDs = []
        resolvedRequestIDs = []
        appliedEntryIDs = []
        needsReconciliation = true
        recoveryHighWaterByEpoch[epoch] = max(recoveryHighWaterByEpoch[epoch] ?? 0, 0)
        return .newEpoch(previous: previous, epoch: epoch)
    }

    /// Disconnect suppresses approvals and drops live open requests; a later
    /// recovery must still cover the highest sequence previously observed.
    mutating func disconnect() {
        needsReconciliation = true
        openRequests = [:]
        knownRequestIDs = []
    }

    private mutating func recordHighWater(epoch: String, seq: Int) {
        recoveryHighWaterByEpoch[epoch] = max(recoveryHighWaterByEpoch[epoch] ?? 0, seq)
    }

    private mutating func restoreAfterGap(
        from before: ReplayState,
        epoch: String,
        observedHighWater: Int
    ) {
        self = before
        needsReconciliation = true
        recordHighWater(epoch: epoch, seq: observedHighWater)
    }

    private mutating func restoreAfterInvalidBatch(from before: ReplayState) {
        self = before
        needsReconciliation = true
    }

    private static func successor(of value: Int) -> Int? {
        value == Int.max ? nil : value + 1
    }

    private func batchRejection(for batch: ReplayBatch) -> BatchRejection? {
        guard batch.latestSeq >= 0 else { return .negativeLatestSeq }
        var seenEntryIDs: Set<String> = []
        var seenCurrentEpochSequences: Set<Int> = []
        for entry in batch.entries {
            guard entry.seq > 0 else { return .invalidEntrySequence }
            guard entry.seq <= batch.latestSeq else { return .entryPastLatestSeq }
            guard seenEntryIDs.insert(entry.id).inserted else { return .duplicateEntryID }
            if entry.epoch == batch.epoch {
                guard seenCurrentEpochSequences.insert(entry.seq).inserted else {
                    return .conflictingSequence
                }
            }
        }
        return nil
    }

    mutating func apply(_ batch: ReplayBatch) -> ReplayResult {
        let before = self

        if let rejection = batchRejection(for: batch) {
            restoreAfterInvalidBatch(from: before)
            return .malformedBatch(rejection)
        }

        if let current = epoch {
            if batch.epoch != current {
                // Could be an old response or an unprocessed restart; suspend
                // approvals until the epoch is confirmed, but remember the
                // highest sequence observed for the unconfirmed epoch.
                let observed = max(
                    recoveryHighWaterByEpoch[batch.epoch] ?? 0,
                    batch.latestSeq,
                    batch.entries.map(\.seq).max() ?? 0
                )
                recordHighWater(epoch: batch.epoch, seq: observed)
                needsReconciliation = true
                return .staleGeneration(currentEpoch: current, receivedEpoch: batch.epoch)
            }
        }

        if epoch != nil, batch.latestSeq < lastSeq {
            return .staleCursor(current: lastSeq, receivedLatest: batch.latestSeq)
        }

        let observedEntriesMax = batch.entries.map(\.seq).max() ?? 0

        if batch.truncated {
            let observed = max(
                recoveryHighWaterByEpoch[batch.epoch] ?? 0,
                epoch == batch.epoch ? lastSeq : 0,
                batch.latestSeq,
                observedEntriesMax
            )
            recordHighWater(epoch: batch.epoch, seq: observed)
            needsReconciliation = true
            return .refetchRequired(reason: .truncated, epoch: batch.epoch)
        }

        var result = ReplayApplied()
        if epoch == nil {
            epoch = batch.epoch
            lastSeq = 0
            openRequests = [:]
            knownRequestIDs = []
            resolvedRequestIDs = []
            appliedEntryIDs = []
            result.startedNewEpoch = true
        }

        let previousOpen = openRequests
        var duplicateCount = 0
        var rejectedEnvelopeCount = 0
        var candidates: [StreamEntry] = []
        var seenSequencesThisBatch: Set<Int> = []

        for entry in batch.entries.sorted(by: { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.id < rhs.id
        }) {
            if entry.epoch != batch.epoch {
                duplicateCount += 1
                continue
            }
            if entry.seq <= lastSeq {
                duplicateCount += 1
                continue
            }
            if appliedEntryIDs.contains(entry.id) {
                duplicateCount += 1
                continue
            }
            if !seenSequencesThisBatch.insert(entry.seq).inserted {
                duplicateCount += 1
                continue
            }
            candidates.append(entry)
        }

        let observedHighWater = max(
            recoveryHighWaterByEpoch[batch.epoch] ?? 0,
            lastSeq,
            batch.latestSeq,
            observedEntriesMax
        )

        if let first = candidates.first {
            guard let expectedNext = Self.successor(of: lastSeq) else {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .malformedBatch(.sequenceOverflow)
            }
            if first.seq > expectedNext {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .gap(expectedSeq: expectedNext, receivedSeq: first.seq)
            }
        }
        if candidates.isEmpty && batch.latestSeq > lastSeq {
            guard let expectedNext = Self.successor(of: lastSeq) else {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .malformedBatch(.sequenceOverflow)
            }
            guard let receivedNext = Self.successor(of: batch.latestSeq) else {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .malformedBatch(.sequenceOverflow)
            }
            restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
            return .gap(expectedSeq: expectedNext, receivedSeq: receivedNext)
        }
        var previousSeq = lastSeq
        for entry in candidates {
            guard let expectedNext = Self.successor(of: previousSeq) else {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .malformedBatch(.sequenceOverflow)
            }
            if entry.seq != expectedNext {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .gap(expectedSeq: expectedNext, receivedSeq: entry.seq)
            }
            previousSeq = entry.seq
        }
        if previousSeq < batch.latestSeq {
            guard let expectedNext = Self.successor(of: previousSeq) else {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .malformedBatch(.sequenceOverflow)
            }
            guard let receivedNext = Self.successor(of: batch.latestSeq) else {
                restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                return .malformedBatch(.sequenceOverflow)
            }
            restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
            return .gap(expectedSeq: expectedNext, receivedSeq: receivedNext)
        }

        // Apply accepted entries in sequence order.
        for entry in candidates {
            switch entry.payload {
            case .reply(let message):
                result.messages.append(message)
                result.acceptedEntries.append(entry)
                appliedEntryIDs.insert(entry.id)
            case .event(let event):
                result.events.append(event)
                result.acceptedEntries.append(entry)
                appliedEntryIDs.insert(entry.id)
                if case .requestResolved(let requestID) = event {
                    resolvedRequestIDs.insert(requestID)
                    knownRequestIDs.insert(requestID)
                    openRequests.removeValue(forKey: requestID)
                }
            case .serverRequest(let request):
                appliedEntryIDs.insert(entry.id)
                guard request.hasValidEnvelope(for: session) else {
                    rejectedEnvelopeCount += 1
                    continue
                }
                if let existing = openRequests[request.id] {
                    if existing == request {
                        result.acceptedEntries.append(entry)
                        duplicateCount += 1
                    } else {
                        // Changed content under an open RPC ID is a conflict:
                        // fail closed without advancing the cursor or swapping
                        // in the new payload silently; recovery must cover the
                        // sequence observed in this batch.
                        restoreAfterGap(from: before, epoch: batch.epoch, observedHighWater: observedHighWater)
                        return .malformedBatch(.conflictingRequest)
                    }
                } else if knownRequestIDs.contains(request.id) || resolvedRequestIDs.contains(request.id) {
                    result.acceptedEntries.append(entry)
                    duplicateCount += 1
                } else {
                    result.acceptedEntries.append(entry)
                    knownRequestIDs.insert(request.id)
                    openRequests[request.id] = request
                }
            }
        }

        let finalOpenIDs = Set(openRequests.keys)
        let sortedOpen = openRequests.values.sorted { $0.id < $1.id }
        let opened = sortedOpen.filter { previousOpen[$0.id] == nil }
        let closed = previousOpen.keys.filter { !finalOpenIDs.contains($0) }.sorted()

        result.openedRequests = opened
        result.closedRequestIDs = closed
        result.openRequests = sortedOpen
        result.duplicateCount = duplicateCount
        result.rejectedEnvelopeCount = rejectedEnvelopeCount
        result.openRequestsActionable = openRequestsActionable
        lastSeq = max(batch.latestSeq, candidates.map(\.seq).max() ?? 0)
        recordHighWater(epoch: batch.epoch, seq: lastSeq)
        return .applied(result)
    }

    /// Applies an explicit authoritative history-and-open-request snapshot.
    /// Only this can clear reconciliation, and only when the epoch matches the
    /// confirmed epoch, the coverage reaches the observed high-water mark, all
    /// entries/envelopes are valid for this session, and the snapshot is
    /// authoritative (non-optional by type).
    mutating func applyRecovery(_ recovery: AuthoritativeRecovery) -> ReplayResult {
        guard recovery.session == session else {
            needsReconciliation = true
            return .recoveryRejected(
                .wrongSession(expected: session, received: recovery.session)
            )
        }
        if let current = epoch, recovery.epoch != current {
            needsReconciliation = true
            return .recoveryRejected(
                .staleGeneration(currentEpoch: current, receivedEpoch: recovery.epoch)
            )
        }

        guard recovery.latestSeq >= 0 else {
            needsReconciliation = true
            return .recoveryRejected(.invalidEntries)
        }
        let required = max(
            recoveryHighWaterByEpoch[recovery.epoch] ?? 0,
            epoch == recovery.epoch ? lastSeq : 0
        )
        guard recovery.latestSeq >= required else {
            needsReconciliation = true
            return .recoveryRejected(
                .incompleteCoverage(requiredSeq: required, receivedSeq: recovery.latestSeq)
            )
        }

        let sortedEntries = recovery.entries.sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.id < rhs.id
        }
        if sortedEntries.contains(where: { $0.epoch != recovery.epoch }) {
            needsReconciliation = true
            return .recoveryRejected(.invalidEntries)
        }
        var seenEntryIDs: Set<String> = []
        for entry in sortedEntries {
            guard entry.seq > 0, entry.seq <= recovery.latestSeq else {
                needsReconciliation = true
                return .recoveryRejected(.invalidEntries)
            }
            guard seenEntryIDs.insert(entry.id).inserted else {
                needsReconciliation = true
                return .recoveryRejected(.invalidEntries)
            }
        }
        if !sortedEntries.isEmpty {
            // Validate count first so malformed tiny histories with huge or zero
            // latestSeq fail closed without constructing a huge range.
            guard recovery.latestSeq == sortedEntries.count else {
                needsReconciliation = true
                return .recoveryRejected(.invalidEntries)
            }
            for (index, entry) in sortedEntries.enumerated() {
                guard entry.seq == index + 1 else {
                    needsReconciliation = true
                    return .recoveryRejected(.invalidEntries)
                }
            }
        }
        for entry in sortedEntries {
            if case .serverRequest(let request) = entry.payload,
               !request.hasValidEnvelope(for: session) {
                needsReconciliation = true
                return .recoveryRejected(.invalidEnvelope)
            }
        }

        var snapshotByID: [String: ServerRequest] = [:]
        for request in recovery.openRequests.sorted(by: { $0.id < $1.id }) {
            guard request.hasValidEnvelope(for: session) else {
                needsReconciliation = true
                return .recoveryRejected(.invalidEnvelope)
            }
            if snapshotByID[request.id] != nil || resolvedRequestIDs.contains(request.id) {
                needsReconciliation = true
                return .recoveryRejected(.invalidSnapshot)
            }
            snapshotByID[request.id] = request
        }

        if !sortedEntries.isEmpty {
            var historyRequests: [String: ServerRequest] = [:]
            var historyOpenIDs: Set<String> = []
            var resolvedInHistory: Set<String> = []
            for entry in sortedEntries {
                switch entry.payload {
                case .serverRequest(let request):
                    if resolvedInHistory.contains(request.id) {
                        needsReconciliation = true
                        return .recoveryRejected(.invalidEntries)
                    }
                    if let existing = historyRequests[request.id], existing != request {
                        needsReconciliation = true
                        return .recoveryRejected(.invalidEntries)
                    }
                    historyRequests[request.id] = request
                    historyOpenIDs.insert(request.id)
                case .event(.requestResolved(let requestID)):
                    historyOpenIDs.remove(requestID)
                    resolvedInHistory.insert(requestID)
                default:
                    break
                }
            }
            for (id, snapshotRequest) in snapshotByID {
                guard let historyRequest = historyRequests[id],
                      historyRequest == snapshotRequest,
                      historyOpenIDs.contains(id)
                else {
                    needsReconciliation = true
                    return .recoveryRejected(.historySnapshotConflict)
                }
            }
            for id in historyOpenIDs where snapshotByID[id] == nil {
                needsReconciliation = true
                return .recoveryRejected(.historySnapshotConflict)
            }
        }

        let previousOpen = openRequests
        let previousEpoch = epoch
        var nextResolved = resolvedRequestIDs
        for entry in sortedEntries {
            if case .event(.requestResolved(let requestID)) = entry.payload {
                nextResolved.insert(requestID)
            }
        }

        epoch = recovery.epoch
        lastSeq = recovery.latestSeq
        openRequests = snapshotByID
        knownRequestIDs = Set(snapshotByID.keys)
        resolvedRequestIDs = nextResolved
        appliedEntryIDs = Set(sortedEntries.map(\.id))
        recordHighWater(epoch: recovery.epoch, seq: recovery.latestSeq)
        needsReconciliation = false

        var result = ReplayApplied()
        result.acceptedEntries = sortedEntries
        for entry in sortedEntries {
            switch entry.payload {
            case .reply(let message):
                result.messages.append(message)
            case .event(let event):
                result.events.append(event)
            case .serverRequest:
                break
            }
        }
        let finalOpen = snapshotByID.values.sorted { $0.id < $1.id }
        let finalOpenIDs = Set(snapshotByID.keys)
        if let previousEpoch, previousEpoch != recovery.epoch {
            // New epoch: every old key is withdrawn and every new open request
            // is offered, even when the raw RPC string is reused.
            result.startedNewEpoch = true
            result.closedRequestIDs = previousOpen.keys.sorted()
            result.openedRequests = finalOpen
        } else {
            result.startedNewEpoch = previousEpoch == nil
            result.openedRequests = finalOpen.filter { previousOpen[$0.id] == nil }
            result.closedRequestIDs = previousOpen.keys
                .filter { !finalOpenIDs.contains($0) }
                .sorted()
        }
        result.openRequests = finalOpen
        result.openRequestsActionable = true
        return .applied(result)
    }
}
