import Foundation

/// Live calls are never available in this slice. No PushKit, microphone,
/// enrollment or transport integration exists; the reducer and mock adapter are
/// deterministic models only and must not simulate a successful live call.
enum CallAvailability {
    static let liveCallsAvailable = false
    static let unavailableExplanation = "Live calls aren’t available in this build."
}

enum CallTiming {
    static let answerTimeout = 30
    static let connectionTimeout = 30
}

/// Scoped call identity used in every call action and effect. The mock adapter
/// maps this identity to its own system UUID; raw invite IDs alone never cross
/// scope or conversation boundaries.
struct CallIdentity: Hashable, Sendable {
    let scope: AccountScope
    let conversationID: String
    let inviteID: String

    init(scope: AccountScope, conversationID: String, inviteID: String) {
        self.scope = scope
        self.conversationID = conversationID
        self.inviteID = inviteID
    }

    init(invite: CallInvite) {
        self.scope = invite.scope
        self.conversationID = invite.conversationID
        self.inviteID = invite.id
    }
}

struct CallInvite: Equatable, Sendable, Identifiable {
    let id: String
    let scope: AccountScope
    let conversationID: String
    let callerLabel: String
    let sequence: Int
    /// Logical time at which the invite stops ringing.
    let expiresAt: Int

    var identity: CallIdentity {
        CallIdentity(invite: self)
    }
}

struct CallScopeKey: Hashable, Sendable {
    let scope: AccountScope
    let conversationID: String

    init(_ invite: CallInvite) {
        self.scope = invite.scope
        self.conversationID = invite.conversationID
    }

    init(identity: CallIdentity) {
        self.scope = identity.scope
        self.conversationID = identity.conversationID
    }
}

struct CallHandleKey: Hashable, Sendable {
    let identity: CallIdentity
    let callID: String
}

struct MockCallReference: Equatable, Sendable {
    let identity: CallIdentity
    let callID: String
}

enum CallEndReason: Equatable, Sendable {
    case localHangup
    case canceled
    case remoteHangup
    case failed
    case teardown
}

enum CallPhase: Equatable, Sendable {
    case idle
    case ringing(CallIdentity)
    case answering(CallIdentity)
    case connecting(CallIdentity, callID: String)
    case active(CallIdentity, callID: String)
    case declined(CallIdentity)
    case canceled(CallIdentity)
    case missed(CallIdentity)
    case ended(CallIdentity, callID: String, reason: CallEndReason)
}

enum CallRejection: Equatable, Sendable {
    case notAuthenticated
    case notRinging
    case expired
    case duplicateInvite
    case staleInvite
    case alreadyActive
    case notActive
    case staleEvent
}

enum CallEffect: Equatable, Sendable {
    /// Completes a push delivery. Always emitted once per unique completionID
    /// and always last in the effect array for that delivery.
    case completePush(pushID: String, completionID: String)
    /// Reports the incoming call to the system. Independent of authentication.
    case reportIncoming(identity: CallIdentity)
    /// Ends a just-reported call immediately (expired/stale/busy distinct
    /// deliveries that must not remain ringing).
    case endReportedCall(identity: CallIdentity)
    /// Ends the system call for missed, declined, cancelled, timed-out or
    /// remotely ended calls.
    case endSystemCall(identity: CallIdentity)
    case requestAnswer(identity: CallIdentity)
    /// Resolves an answer action successfully exactly once.
    case answerSucceeded(identity: CallIdentity, actionID: String)
    /// Resolves an answer action as failed exactly once.
    case failAnswer(identity: CallIdentity, actionID: String)
    case declineRemote(identity: CallIdentity)
    case hangupPending(identity: CallIdentity)
    case hangupRemote(identity: CallIdentity, callID: String)
    case activateAudio(identity: CallIdentity, callID: String, activationID: String)
    case cancelOutstandingActivation(identity: CallIdentity, callID: String, activationID: String)
    case deactivateAudio(identity: CallIdentity, callID: String)
    case setMuted(identity: CallIdentity, callID: String, muted: Bool)
    case cancelLocalSpeech(identity: CallIdentity, callID: String)
    case markMissed(identity: CallIdentity)
}

enum CallAction: Equatable, Sendable {
    case setAuthenticated(Bool)
    case receivePush(pushID: String, completionID: String, invite: CallInvite)
    case tick(now: Int)
    case answer(identity: CallIdentity, actionID: String)
    case cancel(identity: CallIdentity)
    case remoteCanceled(identity: CallIdentity)
    case decline(identity: CallIdentity)
    case answerAccepted(identity: CallIdentity, callID: String)
    case answerRejected(identity: CallIdentity)
    case audioActivated(identity: CallIdentity, callID: String, activationID: String)
    case audioInterruptionBegan(identity: CallIdentity, callID: String)
    case audioInterruptionEnded(identity: CallIdentity, callID: String)
    case setMuted(identity: CallIdentity, callID: String, muted: Bool)
    case setSpeaking(identity: CallIdentity, callID: String, speaking: Bool)
    case stopSpeaking(identity: CallIdentity, callID: String)
    case remoteEnded(identity: CallIdentity, callID: String)
    case teardown
    case reset
}

struct CallState: Equatable, Sendable {
    private(set) var phase: CallPhase = .idle
    private(set) var isAuthenticated: Bool = false
    private(set) var currentInvite: CallInvite?
    private(set) var completedCompletionIDs: Set<String> = []
    private(set) var seenInviteIdentities: Set<CallIdentity> = []
    private(set) var inviteSequences: [CallScopeKey: Int] = [:]
    private(set) var abandonedIdentities: Set<CallIdentity> = []
    private(set) var hungUpCallHandles: Set<CallHandleKey> = []
    private(set) var lateDeactivatedHandles: Set<CallHandleKey> = []
    private(set) var muted: Bool = false
    private(set) var audioActive: Bool = false
    private(set) var audioInterrupted: Bool = false
    private(set) var isSpeaking: Bool = false
    private(set) var pendingActivationID: String?
    private(set) var pendingAnswerActionID: String?
    private(set) var resolvedAnswerActionIDs: Set<String> = []
    private(set) var phaseDeadline: Int?
    private(set) var activationCounter: Int = 0
    private(set) var lastRejection: CallRejection?

    init() {}

    var activeCallID: String? {
        switch phase {
        case .connecting(_, let callID), .active(_, let callID):
            return callID
        default:
            return nil
        }
    }

    private var currentCallHandle: CallHandleKey? {
        switch phase {
        case .connecting(let identity, let callID), .active(let identity, let callID):
            return CallHandleKey(identity: identity, callID: callID)
        default:
            return nil
        }
    }

    private var currentIdentity: CallIdentity? {
        switch phase {
        case .ringing(let identity),
             .answering(let identity),
             .connecting(let identity, _),
             .active(let identity, _):
            return identity
        default:
            return nil
        }
    }

    private var isBusy: Bool {
        switch phase {
        case .ringing, .answering, .connecting, .active:
            return true
        case .idle, .declined, .canceled, .missed, .ended:
            return false
        }
    }

    private mutating func remember(_ invite: CallInvite) {
        seenInviteIdentities.insert(invite.identity)
        let key = CallScopeKey(invite)
        inviteSequences[key] = max(inviteSequences[key] ?? Int.min, invite.sequence)
    }

    private mutating func resetMedia() {
        muted = false
        audioActive = false
        audioInterrupted = false
        isSpeaking = false
        pendingActivationID = nil
    }

    private mutating func appendPendingAnswerFailure(
        identity: CallIdentity,
        to effects: inout [CallEffect]
    ) {
        guard let actionID = pendingAnswerActionID else { return }
        resolvedAnswerActionIDs.insert(actionID)
        pendingAnswerActionID = nil
        effects.append(.failAnswer(identity: identity, actionID: actionID))
    }

    mutating func reduce(_ action: CallAction, now: Int) -> [CallEffect] {
        switch action {
        case .setAuthenticated(let authenticated):
            isAuthenticated = authenticated
            return []

        case .receivePush(let pushID, let completionID, let invite):
            guard !completedCompletionIDs.contains(completionID) else { return [] }
            completedCompletionIDs.insert(completionID)
            let completion = CallEffect.completePush(pushID: pushID, completionID: completionID)
            let identity = invite.identity

            // A duplicate delivery for the still-active scoped identity is
            // reported again without ending or replacing the existing call.
            if currentIdentity == identity, isBusy {
                lastRejection = .duplicateInvite
                return [.reportIncoming(identity: identity), completion]
            }

            let key = CallScopeKey(invite)
            let highest = inviteSequences[key]
            let isKnownInvite = seenInviteIdentities.contains(identity)
            let isStaleSequence = highest.map { invite.sequence <= $0 } ?? false

            if isKnownInvite || isStaleSequence {
                remember(invite)
                lastRejection = isKnownInvite ? .duplicateInvite : .staleInvite
                return [
                    .reportIncoming(identity: identity),
                    .endReportedCall(identity: identity),
                    completion
                ]
            }

            if isBusy {
                remember(invite)
                lastRejection = .alreadyActive
                return [
                    .reportIncoming(identity: identity),
                    .endReportedCall(identity: identity),
                    completion
                ]
            }

            remember(invite)

            if now >= invite.expiresAt {
                currentInvite = invite
                phase = .missed(identity)
                phaseDeadline = nil
                resetMedia()
                return [
                    .reportIncoming(identity: identity),
                    .endReportedCall(identity: identity),
                    .markMissed(identity: identity),
                    completion
                ]
            }

            currentInvite = invite
            phase = .ringing(identity)
            phaseDeadline = invite.expiresAt
            return [.reportIncoming(identity: identity), completion]

        case .tick(let now):
            switch phase {
            case .ringing(let identity):
                guard let invite = currentInvite,
                      invite.identity == identity,
                      let deadline = phaseDeadline,
                      now >= deadline
                else { return [] }
                phase = .missed(identity)
                phaseDeadline = nil
                resetMedia()
                return [.markMissed(identity: identity), .endSystemCall(identity: identity)]

            case .answering(let identity):
                guard let deadline = phaseDeadline, now >= deadline else { return [] }
                abandonedIdentities.insert(identity)
                phase = .ended(identity, callID: "unanswered-\(identity.inviteID)", reason: .failed)
                currentInvite = nil
                phaseDeadline = nil
                resetMedia()
                var effects: [CallEffect] = [
                    .hangupPending(identity: identity),
                    .endSystemCall(identity: identity)
                ]
                appendPendingAnswerFailure(identity: identity, to: &effects)
                return effects

            case .connecting(let identity, let callID):
                guard let deadline = phaseDeadline, now >= deadline else { return [] }
                var effects: [CallEffect] = []
                let pending = pendingActivationID
                if let pending {
                    effects.append(
                        .cancelOutstandingActivation(
                            identity: identity,
                            callID: callID,
                            activationID: pending
                        )
                    )
                }
                if audioActive || audioInterrupted || pending != nil {
                    effects.append(.deactivateAudio(identity: identity, callID: callID))
                }
                let handle = CallHandleKey(identity: identity, callID: callID)
                if hungUpCallHandles.insert(handle).inserted {
                    effects.append(.hangupRemote(identity: identity, callID: callID))
                }
                effects.append(.endSystemCall(identity: identity))
                phase = .ended(identity, callID: callID, reason: .failed)
                currentInvite = nil
                phaseDeadline = nil
                resetMedia()
                return effects

            default:
                return []
            }

        case .answer(let identity, let actionID):
            if resolvedAnswerActionIDs.contains(actionID) {
                return []
            }
            if pendingAnswerActionID == actionID {
                // Same in-flight action delivered twice; resolve once.
                return []
            }
            guard case .ringing(let ringingIdentity) = phase,
                  ringingIdentity == identity,
                  let invite = currentInvite,
                  invite.identity == identity
            else {
                lastRejection = .notRinging
                resolvedAnswerActionIDs.insert(actionID)
                return [.failAnswer(identity: identity, actionID: actionID)]
            }
            if now >= invite.expiresAt {
                phase = .missed(identity)
                phaseDeadline = nil
                resetMedia()
                lastRejection = .expired
                resolvedAnswerActionIDs.insert(actionID)
                return [
                    .markMissed(identity: identity),
                    .endSystemCall(identity: identity),
                    .failAnswer(identity: identity, actionID: actionID)
                ]
            }
            guard isAuthenticated else {
                lastRejection = .notAuthenticated
                resolvedAnswerActionIDs.insert(actionID)
                return [.failAnswer(identity: identity, actionID: actionID)]
            }
            phase = .answering(identity)
            phaseDeadline = now + CallTiming.answerTimeout
            pendingAnswerActionID = actionID
            return [.requestAnswer(identity: identity)]

        case .cancel(let identity):
            switch phase {
            case .ringing(let current) where current == identity:
                phase = .canceled(identity)
                abandonedIdentities.insert(identity)
                phaseDeadline = nil
                resetMedia()
                return [
                    .declineRemote(identity: identity),
                    .endSystemCall(identity: identity)
                ]
            case .answering(let current) where current == identity:
                phase = .canceled(identity)
                abandonedIdentities.insert(identity)
                phaseDeadline = nil
                resetMedia()
                var effects: [CallEffect] = [
                    .hangupPending(identity: identity),
                    .endSystemCall(identity: identity)
                ]
                appendPendingAnswerFailure(identity: identity, to: &effects)
                return effects
            default:
                lastRejection = .notRinging
                return []
            }

        case .remoteCanceled(let identity):
            guard case .ringing(let current) = phase, current == identity else {
                lastRejection = .staleEvent
                return []
            }
            phase = .canceled(identity)
            abandonedIdentities.insert(identity)
            phaseDeadline = nil
            resetMedia()
            return [.endSystemCall(identity: identity)]

        case .decline(let identity):
            guard case .ringing(let ringingIdentity) = phase,
                  ringingIdentity == identity
            else {
                lastRejection = .notRinging
                return []
            }
            phase = .declined(identity)
            abandonedIdentities.insert(identity)
            phaseDeadline = nil
            resetMedia()
            return [
                .declineRemote(identity: identity),
                .endSystemCall(identity: identity)
            ]

        case .answerAccepted(let identity, let callID):
            if case .answering(let current) = phase, current == identity {
                phase = .connecting(identity, callID: callID)
                activationCounter += 1
                let activationID = "activation-\(identity.inviteID)-\(activationCounter)"
                pendingActivationID = activationID
                phaseDeadline = now + CallTiming.connectionTimeout
                var effects: [CallEffect] = []
                if let actionID = pendingAnswerActionID {
                    pendingAnswerActionID = nil
                    resolvedAnswerActionIDs.insert(actionID)
                    effects.append(.answerSucceeded(identity: identity, actionID: actionID))
                }
                effects.append(
                    .activateAudio(
                        identity: identity,
                        callID: callID,
                        activationID: activationID
                    )
                )
                return effects
            }
            if abandonedIdentities.contains(identity) {
                abandonedIdentities.remove(identity)
                let handle = CallHandleKey(identity: identity, callID: callID)
                if hungUpCallHandles.insert(handle).inserted {
                    return [.hangupRemote(identity: identity, callID: callID)]
                }
                return []
            }
            lastRejection = .staleEvent
            return []

        case .answerRejected(let identity):
            if case .answering(let current) = phase, current == identity {
                phase = .ended(identity, callID: "unanswered-\(identity.inviteID)", reason: .failed)
                currentInvite = nil
                phaseDeadline = nil
                resetMedia()
                var effects: [CallEffect] = [.endSystemCall(identity: identity)]
                appendPendingAnswerFailure(identity: identity, to: &effects)
                return effects
            }
            return []

        case .audioActivated(let identity, let callID, let activationID):
            let handle = CallHandleKey(identity: identity, callID: callID)
            guard pendingActivationID == activationID,
                  currentCallHandle == handle
            else {
                lastRejection = .staleEvent
                // A late activation from another call must never deactivate
                // audio owned by a different active/connecting call.
                let anotherCallOwnsAudio = currentCallHandle != nil
                if !anotherCallOwnsAudio, lateDeactivatedHandles.insert(handle).inserted {
                    return [.deactivateAudio(identity: identity, callID: callID)]
                }
                return []
            }
            switch phase {
            case .connecting(let currentIdentity, let currentCallID)
                where currentIdentity == identity && currentCallID == callID:
                phase = .active(identity, callID: callID)
                audioActive = true
                audioInterrupted = false
                pendingActivationID = nil
                phaseDeadline = nil
                return []
            case .active(let currentIdentity, let currentCallID)
                where currentIdentity == identity && currentCallID == callID:
                audioActive = true
                audioInterrupted = false
                pendingActivationID = nil
                return []
            default:
                pendingActivationID = nil
                if lateDeactivatedHandles.insert(handle).inserted {
                    return [.deactivateAudio(identity: identity, callID: callID)]
                }
                return []
            }

        case .audioInterruptionBegan(let identity, let callID):
            guard case .active(let currentIdentity, let currentCallID) = phase,
                  currentIdentity == identity,
                  currentCallID == callID
            else {
                lastRejection = .staleEvent
                return []
            }
            var effects: [CallEffect] = []
            if let pending = pendingActivationID {
                effects.append(
                    .cancelOutstandingActivation(
                        identity: identity,
                        callID: callID,
                        activationID: pending
                    )
                )
                pendingActivationID = nil
            }
            audioActive = false
            audioInterrupted = true
            if isSpeaking {
                isSpeaking = false
                effects.append(.cancelLocalSpeech(identity: identity, callID: callID))
            }
            return effects

        case .audioInterruptionEnded(let identity, let callID):
            guard case .active(let currentIdentity, let currentCallID) = phase,
                  currentIdentity == identity,
                  currentCallID == callID,
                  audioInterrupted,
                  pendingActivationID == nil
            else { return [] }
            audioInterrupted = false
            activationCounter += 1
            let activationID = "activation-\(identity.inviteID)-\(activationCounter)"
            pendingActivationID = activationID
            return [
                .activateAudio(
                    identity: identity,
                    callID: callID,
                    activationID: activationID
                )
            ]

        case .setMuted(let identity, let callID, let muted):
            guard case .active(let currentIdentity, let currentCallID) = phase,
                  currentIdentity == identity,
                  currentCallID == callID
            else {
                lastRejection = .notActive
                return []
            }
            guard self.muted != muted else { return [] }
            self.muted = muted
            return [.setMuted(identity: identity, callID: callID, muted: muted)]

        case .setSpeaking(let identity, let callID, let speaking):
            guard case .active(let currentIdentity, let currentCallID) = phase,
                  currentIdentity == identity,
                  currentCallID == callID
            else {
                lastRejection = .notActive
                return []
            }
            isSpeaking = speaking
            return []

        case .stopSpeaking(let identity, let callID):
            guard case .active(let currentIdentity, let currentCallID) = phase,
                  currentIdentity == identity,
                  currentCallID == callID
            else {
                lastRejection = .notActive
                return []
            }
            guard isSpeaking else { return [] }
            isSpeaking = false
            // Local speech stops; the remote call and remote work continue.
            return [.cancelLocalSpeech(identity: identity, callID: callID)]

        case .remoteEnded(let identity, let callID):
            let handle = CallHandleKey(identity: identity, callID: callID)
            guard currentCallHandle == handle else {
                lastRejection = .staleEvent
                return []
            }
            var effects: [CallEffect] = []
            let pending = pendingActivationID
            if let pending {
                effects.append(
                    .cancelOutstandingActivation(
                        identity: identity,
                        callID: callID,
                        activationID: pending
                    )
                )
                pendingActivationID = nil
            }
            if audioActive || audioInterrupted || pending != nil {
                effects.append(.deactivateAudio(identity: identity, callID: callID))
            }
            if isSpeaking {
                effects.append(.cancelLocalSpeech(identity: identity, callID: callID))
            }
            effects.append(.endSystemCall(identity: identity))
            phase = .ended(identity, callID: callID, reason: .remoteHangup)
            currentInvite = nil
            phaseDeadline = nil
            resetMedia()
            return effects

        case .teardown:
            return finish(clearDedupeState: false)

        case .reset:
            let effects = finish(clearDedupeState: true)
            isAuthenticated = false
            return effects
        }
    }

    private mutating func finish(clearDedupeState: Bool) -> [CallEffect] {
        var effects: [CallEffect] = []
        switch phase {
        case .connecting(let identity, let callID), .active(let identity, let callID):
            let pending = pendingActivationID
            if let pending {
                effects.append(
                    .cancelOutstandingActivation(
                        identity: identity,
                        callID: callID,
                        activationID: pending
                    )
                )
                pendingActivationID = nil
            }
            if audioActive || audioInterrupted || pending != nil {
                effects.append(.deactivateAudio(identity: identity, callID: callID))
            }
            let handle = CallHandleKey(identity: identity, callID: callID)
            if hungUpCallHandles.insert(handle).inserted {
                effects.append(.hangupRemote(identity: identity, callID: callID))
            }
            effects.append(.endSystemCall(identity: identity))
        case .ringing(let identity):
            effects.append(.declineRemote(identity: identity))
            effects.append(.endSystemCall(identity: identity))
        case .answering(let identity):
            effects.append(.hangupPending(identity: identity))
            effects.append(.endSystemCall(identity: identity))
            abandonedIdentities.insert(identity)
            appendPendingAnswerFailure(identity: identity, to: &effects)
        default:
            break
        }
        phase = .idle
        currentInvite = nil
        phaseDeadline = nil
        resetMedia()
        // Abandoned scoped identities stay recorded through teardown/reset until
        // a late answerAccepted settles them with a single scoped hangup.
        if clearDedupeState {
            completedCompletionIDs.removeAll()
            seenInviteIdentities.removeAll()
            inviteSequences.removeAll()
            lateDeactivatedHandles.removeAll()
            activationCounter = 0
            pendingAnswerActionID = nil
            resolvedAnswerActionIDs.removeAll()
        }
        return effects
    }
}

/// Deterministic mock adapter that maps scoped call identities to its own
/// system UUID and executes reducer effects. Completions are tracked by ID.
/// Remote work is independent of local audio activation and speech. No system
/// call frameworks are involved and no live call can succeed.
struct MockCallAdapter: Sendable {
    private(set) var executedEffects: [CallEffect] = []
    private(set) var executedCompletionIDs: Set<String> = []
    private(set) var completedPushIDs: [String] = []
    private(set) var reportedIdentities: [CallIdentity] = []
    private(set) var endedReportedIdentities: [CallIdentity] = []
    private(set) var endedSystemCallIdentities: [CallIdentity] = []
    private(set) var declinedIdentities: [CallIdentity] = []
    private(set) var hangupPendingIdentities: [CallIdentity] = []
    private(set) var remoteHangupCalls: [MockCallReference] = []
    private(set) var failedAnswerActionIDs: [String] = []
    private(set) var succeededAnswerActionIDs: [String] = []
    private(set) var answerResolutionByActionID: [String: Bool] = [:]
    private(set) var systemCallIDs: [CallIdentity: UUID] = [:]
    private(set) var activeRemoteIdentities: Set<CallIdentity> = []

    var remoteWorkContinues: Bool {
        !activeRemoteIdentities.isEmpty
    }

    mutating func execute(_ effects: [CallEffect]) {
        for effect in effects {
            execute(effect)
        }
    }

    mutating func execute(_ effect: CallEffect) {
        switch effect {
        case .completePush(let pushID, let completionID):
            guard executedCompletionIDs.insert(completionID).inserted else { return }
            completedPushIDs.append(pushID)
        case .reportIncoming(let identity):
            if systemCallIDs[identity] == nil {
                systemCallIDs[identity] = UUID()
            }
            reportedIdentities.append(identity)
        case .endReportedCall(let identity):
            endedReportedIdentities.append(identity)
            systemCallIDs.removeValue(forKey: identity)
        case .endSystemCall(let identity):
            endedSystemCallIdentities.append(identity)
            systemCallIDs.removeValue(forKey: identity)
            activeRemoteIdentities.remove(identity)
        case .requestAnswer(let identity):
            activeRemoteIdentities.insert(identity)
        case .answerSucceeded(let identity, let actionID):
            guard answerResolutionByActionID[actionID] == nil else { return }
            answerResolutionByActionID[actionID] = true
            succeededAnswerActionIDs.append(actionID)
            activeRemoteIdentities.insert(identity)
        case .failAnswer(let identity, let actionID):
            guard answerResolutionByActionID[actionID] == nil else { return }
            answerResolutionByActionID[actionID] = false
            failedAnswerActionIDs.append(actionID)
            // A failed second answer tap must not drop remote work that the
            // first in-flight or connected answer still owns; lifecycle-ending
            // effects (endSystemCall/hangup/decline) remove the identity.
            _ = identity
        case .declineRemote(let identity):
            declinedIdentities.append(identity)
            systemCallIDs.removeValue(forKey: identity)
            activeRemoteIdentities.remove(identity)
        case .hangupPending(let identity):
            hangupPendingIdentities.append(identity)
            systemCallIDs.removeValue(forKey: identity)
            activeRemoteIdentities.remove(identity)
        case .hangupRemote(let identity, let callID):
            remoteHangupCalls.append(MockCallReference(identity: identity, callID: callID))
            systemCallIDs.removeValue(forKey: identity)
            activeRemoteIdentities.remove(identity)
        case .activateAudio, .deactivateAudio, .cancelOutstandingActivation,
             .cancelLocalSpeech, .setMuted, .markMissed:
            // Local media effects do not change remote work ownership.
            break
        }
        executedEffects.append(effect)
    }
}
