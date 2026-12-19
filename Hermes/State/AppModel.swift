import Foundation
import Observation

/// User-facing copy for actions that are intentionally unavailable in this slice.
enum UnavailableCopy {
    static let disconnectedSend = "Not connected. Nothing was sent."
    static let attachments = "Attachments aren’t available in this build."
    static let liveAudio = "Live audio isn’t available in this build."
    static let liveCalls = CallAvailability.unavailableExplanation
    static let disconnectedSubtitle = "Live sessions are unavailable in this build."
    #if DEBUG
    static let debugBadge = "DEBUG · OFFLINE FIXTURE"
    static let debugDrawerLabel = "Debug fixtures · offline"
    #endif
}

/// MainActor navigation and chat orchestration. Transport work is isolated behind
/// `ChatTransport`; state reducers stay pure and testable.
@MainActor
@Observable
final class AppModel {
    let configuration: LaunchConfiguration
    private(set) var agents: [AgentProfile] = []
    private(set) var activeAgentID: String?
    private(set) var chat: ChatState
    var isDrawerOpen = false
    var notice: String?
    private(set) var initialFocusComposer = false

    private var transport: (any ChatTransport)?
    private var sessions: [String: ChatState] = [:]
    private var pendingSendTasks: [Task<Void, Never>] = []

    init(configuration: LaunchConfiguration = .current) {
        self.configuration = configuration
        self.chat = ChatState()
        switch configuration.mode {
        case .productionDisconnected:
            configureDisconnected()
        case .debugFixtures(let options):
            #if DEBUG
            configureFixtures(options: options)
            #else
            configureDisconnected()
            #endif
        }
    }

    var activeAgent: AgentProfile? {
        guard let activeAgentID else { return nil }
        return agents.first { $0.id == activeAgentID }
    }

    /// The main/default and disconnected identity is pink/plum Hermes.
    var activeTone: AgentTone {
        activeAgent?.tone ?? .plum
    }

    var isFixtureMode: Bool {
        if case .debugFixtures = configuration.mode { return true }
        return false
    }

    var headerTitle: String {
        if let activeAgent {
            return activeAgent.displayName
        }
        return "Not connected"
    }

    var drawerSubtitle: String {
        #if DEBUG
        if isFixtureMode {
            return UnavailableCopy.debugDrawerLabel
        }
        #endif
        return UnavailableCopy.disconnectedSubtitle
    }

    // MARK: - Navigation

    func openDrawer() {
        isDrawerOpen = true
    }

    func closeDrawer() {
        isDrawerOpen = false
    }

    func selectAgent(_ agentID: String) {
        guard agents.contains(where: { $0.id == agentID }), activeAgentID != agentID else { return }
        if let currentID = activeAgentID {
            sessions[currentID] = chat
        }
        activeAgentID = agentID
        if let saved = sessions[agentID] {
            chat = saved
        }
        // Preserve a pending/failed notice that belongs to the selected session.
        notice = chat.inlineNotice
    }

    // MARK: - Composer and chat actions

    func updateDraft(_ text: String) {
        chat.updateDraft(text)
    }

    func dismissNotice() {
        notice = nil
        chat.setNotice(nil)
        if let currentID = activeAgentID {
            sessions[currentID] = chat
        }
    }

    func sendDraft() {
        guard chat.connection == .fixtureOffline else {
            chat.setNotice(UnavailableCopy.disconnectedSend)
            notice = UnavailableCopy.disconnectedSend
            return
        }
        #if DEBUG
        sendFixtureDraft()
        #endif
    }

    /// Manual retry is offered only for a confirmed-busy (definitely unsent)
    /// message. Unconfirmed/unknown deliveries never retry.
    func retry(messageID: String) {
        #if DEBUG
        guard chat.connection == .fixtureOffline else { return }
        let newClientID = UUID().uuidString
        guard let outgoing = chat.beginRetry(
            of: messageID,
            clientMessageID: newClientID,
            now: Date()
        ) else {
            if let inlineNotice = chat.inlineNotice {
                notice = inlineNotice
            }
            return
        }
        notice = nil
        if let currentID = activeAgentID {
            sessions[currentID] = chat
        }
        enqueueFixtureSend(outgoing, clientMessageID: newClientID)
        #endif
    }

    func explainUnavailable(_ message: String) {
        notice = message
        chat.setNotice(message)
        if let currentID = activeAgentID {
            sessions[currentID] = chat
        }
    }

    func attachmentTapped() {
        explainUnavailable(UnavailableCopy.attachments)
    }

    func microphoneTapped() {
        explainUnavailable(UnavailableCopy.liveAudio)
    }

    func phoneTapped() {
        explainUnavailable(UnavailableCopy.liveCalls)
    }

    /// Deterministic test hook: awaits all in-flight fixture sends without fixed
    /// sleeps so slow runners cannot race the assertions.
    func awaitPendingWork() async {
        while !pendingSendTasks.isEmpty {
            let tasks = pendingSendTasks
            pendingSendTasks.removeAll()
            for task in tasks {
                await task.value
            }
        }
    }

    // MARK: - Production configuration

    private func configureDisconnected() {
        agents = []
        activeAgentID = nil
        transport = nil
        sessions = [:]
        initialFocusComposer = false
        chat = ChatState(sessionKey: nil, agent: nil, connection: .disconnected)
    }

    // MARK: - DEBUG fixtures only

    #if DEBUG
    private func configureFixtures(options: FixtureLaunchOptions) {
        agents = FixtureContent.agents
        transport = FixtureChatTransport(scenario: options.scenario)
        sessions = [:]
        for agent in agents {
            let key = FixtureContent.sessionKey(for: agent)
            var state = ChatState(sessionKey: key, agent: agent, connection: .fixtureOffline)
            let history = options.longHistory
                ? FixtureContent.longHistory(for: agent)
                : FixtureContent.initialMessages(for: agent)
            for message in history {
                state.appendUnique(message)
            }
            sessions[agent.id] = state
        }
        let selectedAgent = FixtureContent.agent(for: options.agentAlias)
        activeAgentID = selectedAgent.id
        chat = sessions[selectedAgent.id] ?? ChatState()
        isDrawerOpen = options.openDrawer
        initialFocusComposer = options.focusComposer
        if let fixtureNotice = options.notice {
            let message = noticeMessage(for: fixtureNotice)
            notice = message
            chat.setNotice(message)
            sessions[selectedAgent.id] = chat
        }
        if options.autoSend {
            chat.updateDraft(FixtureContent.autoSendText)
            sendFixtureDraft()
        }
    }

    private func noticeMessage(for notice: FixtureNotice) -> String {
        switch notice {
        case .attachments:
            return UnavailableCopy.attachments
        case .audio:
            return UnavailableCopy.liveAudio
        case .calls:
            return UnavailableCopy.liveCalls
        }
    }

    private func sendFixtureDraft() {
        let clientMessageID = UUID().uuidString
        guard let outgoing = chat.beginSend(clientMessageID: clientMessageID, now: Date()) else {
            if let inlineNotice = chat.inlineNotice {
                notice = inlineNotice
            }
            return
        }
        notice = nil
        if let currentID = activeAgentID {
            sessions[currentID] = chat
        }
        enqueueFixtureSend(outgoing, clientMessageID: clientMessageID)
    }

    private func enqueueFixtureSend(_ outgoing: OutgoingMessage, clientMessageID: String) {
        guard let transport else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            let response = await transport.send(outgoing)
            self.applyFixtureResponse(
                response,
                clientMessageID: clientMessageID,
                sessionKey: outgoing.session
            )
        }
        pendingSendTasks.append(task)
    }

    private func applyFixtureResponse(
        _ response: TransportSendResponse,
        clientMessageID: String,
        sessionKey: SessionKey
    ) {
        guard let agent = agents.first(where: { FixtureContent.sessionKey(for: $0) == sessionKey }) else {
            return
        }
        if agent.id == activeAgentID {
            chat.applySendResponse(response, clientMessageID: clientMessageID)
            sessions[agent.id] = chat
            notice = chat.inlineNotice
        } else if var stored = sessions[agent.id] {
            stored.applySendResponse(response, clientMessageID: clientMessageID)
            sessions[agent.id] = stored
        }
    }
    #endif
}
