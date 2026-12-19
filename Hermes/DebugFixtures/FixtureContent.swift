#if DEBUG
import Foundation

/// Synthetic content compiled only into DEBUG builds. Nothing here is shipped
/// in Release and nothing resembles a real account, host or conversation.
enum FixtureContent {
    /// CI asserts this marker is present in Debug and absent from Release.
    static let exclusionMarker = "HERMES_FIXTURE_EXCLUSION_MARKER"

    static let scope = AccountScope(
        accountID: "fixture-account",
        origin: "fixture.origin.offline",
        profileID: "fixture-profile",
        storedSessionID: "fixture-stored-session"
    )

    static let agents: [AgentProfile] = [
        AgentProfile(
            id: "agent-hermes",
            displayName: "Hermes",
            tone: .plum,
            tagline: "Main offline agent"
        ),
        AgentProfile(
            id: "agent-mint",
            displayName: "Mint Keeper",
            tone: .mintTeal,
            tagline: "Offline specialist agent"
        ),
        AgentProfile(
            id: "agent-citrus",
            displayName: "Citrus Keeper",
            tone: .citrusOrange,
            tagline: "Offline specialist agent"
        )
    ]

    static var mainAgent: AgentProfile {
        agents[0]
    }

    static func agent(for alias: String?) -> AgentProfile {
        guard let alias = alias?.lowercased() else { return mainAgent }
        switch alias {
        case "mint", "mintteal", "agent-mint":
            return agents[1]
        case "citrus", "citrusorange", "agent-citrus":
            return agents[2]
        case "hermes", "plum", "agent-hermes":
            return agents[0]
        default:
            return mainAgent
        }
    }

    static func sessionKey(for agent: AgentProfile) -> SessionKey {
        SessionKey(scope: scope, conversationID: "fixture-conversation-\(agent.id)")
    }

    static func initialMessages(for agent: AgentProfile) -> [ChatMessage] {
        let base = Date(timeIntervalSince1970: 1_768_000_000)
        switch agent.tone {
        case .plum:
            return [
                ChatMessage(
                    id: "history-hermes-1",
                    role: .assistant,
                    text: "Offline fixture is ready. This conversation never leaves the device.",
                    timestamp: base
                ),
                ChatMessage(
                    id: "history-hermes-2",
                    role: .user,
                    text: "What works in this slice?",
                    timestamp: base.addingTimeInterval(40)
                ),
                ChatMessage(
                    id: "history-hermes-3",
                    role: .assistant,
                    text: "Type a message and the local fixture transport will answer deterministically.",
                    timestamp: base.addingTimeInterval(75)
                )
            ]
        case .mintTeal:
            return [
                ChatMessage(
                    id: "history-mint-1",
                    role: .assistant,
                    text: "Mint specialist fixture is ready for a short offline check.",
                    timestamp: base.addingTimeInterval(10)
                ),
                ChatMessage(
                    id: "history-mint-2",
                    role: .user,
                    text: "Is this session separate from Hermes?",
                    timestamp: base.addingTimeInterval(50)
                ),
                ChatMessage(
                    id: "history-mint-3",
                    role: .assistant,
                    text: "Yes. Mint Keeper keeps its own scoped fixture conversation.",
                    timestamp: base.addingTimeInterval(85)
                )
            ]
        case .citrusOrange:
            return [
                ChatMessage(
                    id: "history-citrus-1",
                    role: .user,
                    text: "Is this conversation separate from Hermes?",
                    timestamp: base.addingTimeInterval(20)
                ),
                ChatMessage(
                    id: "history-citrus-2",
                    role: .assistant,
                    text: "Yes. Citrus Keeper keeps its own explicit scoped session.",
                    timestamp: base.addingTimeInterval(55)
                )
            ]
        }
    }

    /// Deterministic long history for compact-header and reading-position checks.
    static func longHistory(for agent: AgentProfile) -> [ChatMessage] {
        let base = Date(timeIntervalSince1970: 1_768_100_000)
        var messages: [ChatMessage] = []
        let total = 28
        for index in 0..<total {
            let isUser = index % 2 == 1
            let role: MessageRole = isUser ? .user : .assistant
            let text: String
            if isUser {
                text = "Fixture question \(index / 2 + 1): can you summarize the offline check?"
            } else {
                text = "Fixture answer \(index / 2 + 1): this deterministic offline reply keeps every message local and makes no live request."
            }
            messages.append(
                ChatMessage(
                    id: "long-\(agent.tone.rawValue)-\(index)",
                    role: role,
                    text: text,
                    timestamp: base.addingTimeInterval(Double(index) * 45),
                    delivery: .delivered
                )
            )
        }
        return messages
    }

    static let autoSendText = "Fixture launch check message"

    static func replyText(for session: SessionKey, text: String) -> String {
        let agentName = agents.first { sessionKey(for: $0) == session }?.displayName ?? "Fixture agent"
        let shortText = text.count > 40 ? String(text.prefix(40)) + "…" : text
        return "Offline fixture reply from \(agentName) for “\(shortText)”. Recorded locally; no live delivery was attempted."
    }
}
#endif
