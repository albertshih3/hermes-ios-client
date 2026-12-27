import Foundation
import Observation

/// User-facing copy for actions that are intentionally unavailable in this slice.
enum UnavailableCopy {
    static let disconnectedSend = "Not connected. Nothing was sent."
    static let readOnlySend = "Sending isn't available yet. This is read-only."
    static let readOnlyBadge = "Read-only"
    static let connectCard = "Connect to load the main chat’s recent history. Sending stays off."
    static let attachments = "Attachments aren’t available in this build."
    static let liveAudio = "Live audio isn’t available in this build."
    static let liveCalls = CallAvailability.unavailableExplanation
    static let disconnectedSubtitle = "Not connected"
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

    let live: LiveSession
    var isConnectSheetPresented = false
    private(set) var signInFailure: LiveFailure?

    private var transport: (any ChatTransport)?
    private var sessions: [String: ChatState] = [:]
    private var pendingSendTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var lastShownSaveWarning: String?

    init(
        configuration: LaunchConfiguration = .current,
        credentialStore: any CredentialStore = InMemoryCredentialStore(),
        http: (any HTTPTransport)? = nil,
        sockets: (any SocketProvider)? = nil,
        lookupTimeout: Duration = .seconds(20),
        now: @escaping () -> Date = Date.init
    ) {
        self.configuration = configuration
        self.chat = ChatState()
        let isFixtureConfiguration: Bool
        if case .debugFixtures = configuration.mode {
            isFixtureConfiguration = true
        } else {
            isFixtureConfiguration = false
        }
        if isFixtureConfiguration {
            self.live = LiveSession(
                credentialStore: InMemoryCredentialStore(),
                lookupTimeout: lookupTimeout,
                now: now
            )
        } else {
            self.live = LiveSession(
                credentialStore: credentialStore,
                http: http,
                sockets: sockets,
                lookupTimeout: lookupTimeout,
                now: now
            )
        }
        switch configuration.mode {
        case .productionDisconnected:
            configureDisconnected()
            if !isFixtureConfiguration {
                live.onChange = { [weak self] in self?.syncLiveState() }
                syncLiveState()
            }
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

    var liveState: LiveState {
        live.state
    }

    var isSignedIn: Bool {
        live.isSignedIn
    }

    var liveFailure: LiveFailure? {
        live.failure
    }

    var isSigningIn: Bool {
        live.state == .signingIn
    }

    var isOpeningLiveChat: Bool {
        live.state == .opening
    }

    var isShowingLiveHistory: Bool {
        live.isShowingHistory
    }

    var canLoadEarlier: Bool {
        !isFixtureMode && live.isShowingHistory && live.hasMoreEarlier
    }

    var signedInOrigin: String? {
        live.credentials?.origin
    }

    var liveLastLoadedText: String? {
        guard let loaded = live.lastLoadedAt else { return nil }
        return loaded.formatted(date: .omitted, time: .shortened)
    }

    var hasLoadedLiveHistory: Bool {
        live.lastLoadedAt != nil
    }

    var headerTitle: String {
        if let activeAgent {
            return activeAgent.displayName
        }
        if isSignedIn || isShowingLiveHistory || isOpeningLiveChat {
            return "Hermes"
        }
        return "Not connected"
    }

    var headerShowsReadOnly: Bool {
        guard !isFixtureMode else { return false }
        return isSignedIn || isShowingLiveHistory || isOpeningLiveChat
    }

    var drawerSubtitle: String {
        #if DEBUG
        if isFixtureMode {
            return UnavailableCopy.debugDrawerLabel
        }
        #endif
        if isSignedIn {
            return "Signed in"
        }
        return UnavailableCopy.disconnectedSubtitle
    }

    var drawerFooterText: String {
        #if DEBUG
        if isFixtureMode {
            return "Fixture runs stay on this device. Nothing connects to a live service."
        }
        #endif
        if isSignedIn {
            return "Read-only. Messages are not sent."
        }
        if live.hasAttemptedNetwork {
            return "Signed out. Nothing is connected."
        }
        return "No connection was attempted."
    }

    var composerPlaceholder: String {
        ComposerPlaceholder.text(
            agentName: activeAgent?.displayName,
            isReadOnly: chat.connection == .liveReadOnly,
            isAccessibilitySize: false
        )
    }

    func composerPlaceholder(isAccessibilitySize: Bool) -> String {
        ComposerPlaceholder.text(
            agentName: activeAgent?.displayName,
            isReadOnly: chat.connection == .liveReadOnly,
            isAccessibilitySize: isAccessibilitySize
        )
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
        if chat.connection == .liveReadOnly {
            chat.setNotice(UnavailableCopy.readOnlySend)
            notice = UnavailableCopy.readOnlySend
            return
        }
        guard chat.connection == .fixtureOffline else {
            chat.setNotice(UnavailableCopy.disconnectedSend)
            notice = UnavailableCopy.disconnectedSend
            return
        }
        #if DEBUG
        sendFixtureDraft()
        #endif
    }

    // MARK: - Live connection actions

    func openConnectSheet() {
        guard !isFixtureMode else { return }
        signInFailure = nil
        isConnectSheetPresented = true
    }

    func closeConnectSheet() {
        isConnectSheetPresented = false
        signInFailure = nil
        live.cancelSignIn()
    }

    func connect(
        address: String,
        username: String,
        password: String,
        cloudflareID: String,
        cloudflareSecret: String
    ) async {
        guard !isFixtureMode else { return }
        signInFailure = nil
        await live.signIn(
            addressText: address,
            username: username,
            password: password,
            cloudflareID: cloudflareID,
            cloudflareSecret: cloudflareSecret
        )
        if live.credentials != nil {
            signInFailure = nil
            isConnectSheetPresented = false
        } else if case .failed(let failure) = live.state {
            signInFailure = failure
        }
    }

    func openLiveChat() async {
        guard !isFixtureMode else { return }
        isDrawerOpen = false
        await live.openChat()
        if let failure = live.failure {
            notice = failure.message
            chat.setNotice(failure.message)
        } else if live.isShowingHistory, notice != live.saveWarning {
            notice = nil
            chat.setNotice(nil)
        }
        syncLiveState()
    }

    func refreshLiveChat() async {
        await openLiveChat()
    }

    func loadEarlierMessages() async {
        guard !isFixtureMode else { return }
        await live.loadEarlierMessages()
        if let failure = live.earlierFailure {
            notice = failure.message
            chat.setNotice(failure.message)
        } else if live.isShowingHistory, notice != live.saveWarning {
            notice = nil
            chat.setNotice(nil)
        }
        syncLiveState()
    }

    func cancelOpen() async {
        guard !isFixtureMode else { return }
        await live.cancelOpen()
    }

    func signOut() async {
        guard !isFixtureMode else { return }
        isConnectSheetPresented = false
        signInFailure = nil
        await live.signOut()
        syncLiveState()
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

    private func syncLiveState() {
        guard !isFixtureMode else { return }
        if live.credentials != nil {
            chat.connection = .liveReadOnly
            chat.agent = nil
            chat.messages = live.messages
            if let warning = live.saveWarning {
                if warning != lastShownSaveWarning {
                    lastShownSaveWarning = warning
                    notice = warning
                    chat.setNotice(warning)
                }
            } else if let shown = lastShownSaveWarning {
                if notice == shown {
                    notice = nil
                    chat.setNotice(nil)
                }
                lastShownSaveWarning = nil
            }
        } else {
            chat.connection = .disconnected
            chat.agent = nil
            chat.messages = []
            chat.draft = ""
            lastShownSaveWarning = nil
            if case .failed(.signInEnded) = live.state {
                let message = LiveFailure.signInEnded.message
                notice = message
                chat.setNotice(message)
            } else {
                notice = nil
                chat.setNotice(nil)
            }
        }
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
