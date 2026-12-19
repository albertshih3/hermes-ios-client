import Foundation
import Testing
@testable import Hermes

struct FixtureTransportTests {
    private let allFixtureFlags: [String] = [
        "--hermes-fixtures",
        "--hermes-scenario", "busy",
        "--hermes-agent", "citrus",
        "--hermes-open-drawer",
        "--hermes-long-history",
        "--hermes-autosend",
        "--hermes-notice", "audio",
        "--hermes-focus-composer"
    ]

    @Test func launchConfigurationRequiresDebugAndExplicitFlag() {
        #expect(
            LaunchConfiguration.resolve(arguments: [], debugBuild: true).mode
                == .productionDisconnected
        )
        #expect(
            LaunchConfiguration.resolve(arguments: allFixtureFlags, debugBuild: false).mode
                == .productionDisconnected
        )
        #if DEBUG
        #expect(
            LaunchConfiguration.resolve(arguments: ["--hermes-fixtures"], debugBuild: true).mode
                == .debugFixtures(FixtureLaunchOptions())
        )
        #expect(
            LaunchConfiguration.resolve(
                arguments: ["--hermes-fixtures", "--hermes-scenario", "busy"],
                debugBuild: true
            ).mode == .debugFixtures(FixtureLaunchOptions(scenario: .busy))
        )
        #expect(
            LaunchConfiguration.resolve(
                arguments: ["--hermes-fixtures", "--hermes-scenario", "unconfirmed"],
                debugBuild: true
            ).mode == .debugFixtures(FixtureLaunchOptions(scenario: .unconfirmed))
        )
        #expect(
            LaunchConfiguration.resolve(
                arguments: ["--hermes-fixtures", "--hermes-scenario", "unknown"],
                debugBuild: true
            ).mode == .debugFixtures(FixtureLaunchOptions(scenario: .standard))
        )
        #expect(
            LaunchConfiguration.resolve(
                arguments: ["--hermes-scenario", "busy", "--hermes-open-drawer"],
                debugBuild: true
            ).mode == .productionDisconnected
        )
        #endif
    }

    #if DEBUG
    private var scope: AccountScope { FixtureContent.scope }

    private func outgoing(
        id: String = "m1",
        session: SessionKey? = nil,
        text: String = "hello",
        timestamp: TimeInterval = 100
    ) -> OutgoingMessage {
        let sessionKey = session ?? SessionKey(scope: scope, conversationID: "conv-1")
        return OutgoingMessage(
            clientMessageID: id,
            session: sessionKey,
            text: text,
            timestamp: Date(timeIntervalSince1970: timestamp)
        )
    }

    @Test func debugLaunchScenariosParseExplicitFlags() {
        #expect(
            LaunchConfiguration.resolve(
                arguments: [
                    "--hermes-fixtures",
                    "--hermes-agent", "mint",
                    "--hermes-open-switcher",
                    "--hermes-long-history",
                    "--hermes-autosend",
                    "--hermes-notice", "attachments",
                    "--hermes-focus-composer"
                ],
                debugBuild: true
            ).mode == .debugFixtures(
                FixtureLaunchOptions(
                    scenario: .standard,
                    agentAlias: "mint",
                    openDrawer: true,
                    longHistory: true,
                    autoSend: true,
                    notice: .attachments,
                    focusComposer: true
                )
            )
        )
        #expect(
            LaunchConfiguration.resolve(
                arguments: ["--hermes-fixtures", "--hermes-agent", "citrus"],
                debugBuild: true
            ).mode == .debugFixtures(FixtureLaunchOptions(agentAlias: "citrus"))
        )
        #expect(
            LaunchConfiguration.resolve(
                arguments: ["--hermes-fixtures", "--hermes-notice", "calls"],
                debugBuild: true
            ).mode == .debugFixtures(FixtureLaunchOptions(notice: .calls))
        )
        #expect(
            LaunchConfiguration.resolve(
                arguments: ["--hermes-fixtures", "--hermes-notice", "unknown"],
                debugBuild: true
            ).mode == .debugFixtures(FixtureLaunchOptions(notice: nil))
        )
    }

    @Test func standardTransportIsDeterministicAndIdempotent() async {
        let transport = FixtureChatTransport(scenario: .standard)
        let firstOutgoing = outgoing(id: "m1")
        let first = await transport.send(firstOutgoing)
        #expect(first.result == .delivered(seq: 1))
        #expect(first.reply?.id == "fixture-reply-m1")
        #expect(first.reply?.role == .assistant)
        #expect(first.reply?.text.contains("Offline fixture reply") == true)

        let duplicate = await transport.send(firstOutgoing)
        #expect(duplicate == first)

        let second = await transport.send(outgoing(id: "m2", text: "second", timestamp: 101))
        #expect(second.result == .delivered(seq: 2))
        #expect(second.reply?.id == "fixture-reply-m2")

        // Sequence is tracked per explicit independent session.
        let otherSession = SessionKey(scope: scope, conversationID: "conv-other")
        let other = await transport.send(outgoing(id: "m3", session: otherSession))
        #expect(other.result == .delivered(seq: 1))
    }

    @Test func busyAndUnconfirmedScenariosRejectWithoutReplies() async {
        let busy = FixtureChatTransport(scenario: .busy)
        let busyResponse = await busy.send(outgoing(id: "m1"))
        #expect(busyResponse.result == .rejected(.sessionOwnerBusy))
        #expect(busyResponse.reply == nil)
        let busyDuplicate = await busy.send(outgoing(id: "m1"))
        #expect(busyDuplicate == busyResponse)

        let unconfirmed = FixtureChatTransport(scenario: .unconfirmed)
        let unconfirmedResponse = await unconfirmed.send(outgoing(id: "m1"))
        #expect(unconfirmedResponse.result == .rejected(.sessionOwnerUnconfirmed))
        #expect(unconfirmedResponse.reply == nil)
    }

    @Test func fixtureAgentsStartWithPlumHermesMainAndSpecialists() {
        #expect(FixtureContent.agents.map(\.id) == ["agent-hermes", "agent-mint", "agent-citrus"])
        #expect(FixtureContent.agents.count == 3)
        let main = FixtureContent.agents[0]
        #expect(main.displayName == "Hermes")
        #expect(main.tone == .plum)
        #expect(FixtureContent.mainAgent == main)
        #expect(FixtureContent.agent(for: nil) == main)
        #expect(FixtureContent.agent(for: "hermes") == main)
        #expect(FixtureContent.agent(for: "mint").tone == .mintTeal)
        #expect(FixtureContent.agent(for: "citrus").tone == .citrusOrange)

        #expect(FixtureContent.initialMessages(for: main).count == 3)
        #expect(FixtureContent.initialMessages(for: FixtureContent.agent(for: "mint")).count == 3)
        #expect(FixtureContent.initialMessages(for: FixtureContent.agent(for: "citrus")).count == 2)
        #expect(FixtureContent.longHistory(for: main).count == 28)

        let mint = FixtureContent.agent(for: "mint")
        let citrus = FixtureContent.agent(for: "citrus")
        #expect(FixtureContent.sessionKey(for: main) != FixtureContent.sessionKey(for: mint))
        #expect(FixtureContent.sessionKey(for: mint) != FixtureContent.sessionKey(for: citrus))
        #expect(FixtureContent.exclusionMarker == "HERMES_FIXTURE_EXCLUSION_MARKER")
    }

    @MainActor
    @Test func productionAppModelStartsDisconnectedWithPlumIdentity() {
        let model = AppModel(configuration: LaunchConfiguration(mode: .productionDisconnected))
        #expect(model.chat.connection == .disconnected)
        #expect(!model.isFixtureMode)
        #expect(model.agents.isEmpty)
        #expect(model.chat.messages.isEmpty)
        #expect(model.activeTone == .plum)
        #expect(!model.initialFocusComposer)

        model.updateDraft("hello")
        model.sendDraft()
        #expect(model.notice == UnavailableCopy.disconnectedSend)
        #expect(model.chat.messages.isEmpty)
        #expect(model.chat.draft == "hello")

        model.phoneTapped()
        #expect(model.notice == UnavailableCopy.liveCalls)
        model.attachmentTapped()
        #expect(model.notice == UnavailableCopy.attachments)
        model.microphoneTapped()
        #expect(model.notice == UnavailableCopy.liveAudio)
    }

    @MainActor
    @Test func fixtureAppModelSendsOfflineAndKeepsAgentsIsolated() async {
        let model = AppModel(configuration: LaunchConfiguration(mode: .debugFixtures(FixtureLaunchOptions())))
        #expect(model.isFixtureMode)
        #expect(model.chat.connection == .fixtureOffline)
        #expect(model.agents.map(\.id) == ["agent-hermes", "agent-mint", "agent-citrus"])
        #expect(model.activeAgentID == "agent-hermes")
        #expect(model.activeTone == .plum)
        let hermesInitialCount = model.chat.messages.count
        #expect(hermesInitialCount == 3)

        model.updateDraft("hello fixture")
        model.sendDraft()
        #expect(model.chat.messages.count == hermesInitialCount + 1)
        await model.awaitPendingWork()
        #expect(model.chat.messages.count == hermesInitialCount + 2)
        #expect(model.chat.messages.last?.role == .assistant)
        #expect(model.chat.messages.last?.delivery == .delivered)
        #expect(model.notice == nil)

        model.selectAgent("agent-citrus")
        #expect(model.activeAgentID == "agent-citrus")
        #expect(model.activeTone == .citrusOrange)
        #expect(model.chat.messages.map(\.id) == ["history-citrus-1", "history-citrus-2"])

        model.selectAgent("agent-mint")
        #expect(model.activeTone == .mintTeal)
        #expect(model.chat.messages.map(\.id).prefix(3) == [
            "history-mint-1", "history-mint-2", "history-mint-3"
        ])

        model.selectAgent("agent-hermes")
        #expect(model.activeTone == .plum)
        #expect(model.chat.messages.count == hermesInitialCount + 2)
        #expect(model.chat.messages.last?.role == .assistant)
    }

    @MainActor
    @Test func busyFixtureMarksUnsentRestoresDraftAndUnconfirmedNeverRetries() async {
        let busy = AppModel(configuration: LaunchConfiguration(mode: .debugFixtures(FixtureLaunchOptions(scenario: .busy))))
        busy.updateDraft("hello")
        busy.sendDraft()
        await busy.awaitPendingWork()
        #expect(busy.chat.messages.last?.role == .user)
        #expect(busy.chat.messages.last?.delivery == .busyUnsent)
        #expect(busy.notice?.contains("Not sent") == true)
        #expect(busy.chat.draft == "hello")

        let unconfirmed = AppModel(
            configuration: LaunchConfiguration(mode: .debugFixtures(FixtureLaunchOptions(scenario: .unconfirmed)))
        )
        unconfirmed.updateDraft("hello")
        unconfirmed.sendDraft()
        await unconfirmed.awaitPendingWork()
        #expect(unconfirmed.chat.messages.last?.delivery == .unconfirmed)
        #expect(unconfirmed.notice?.contains("unconfirmed") == true)
        #expect(unconfirmed.chat.draft.isEmpty)
    }

    @MainActor
    @Test func launchScenariosReproduceDrawerHistoryNoticeAndAutoSend() async {
        let drawerModel = AppModel(
            configuration: LaunchConfiguration(
                mode: .debugFixtures(FixtureLaunchOptions(openDrawer: true))
            )
        )
        #expect(drawerModel.isDrawerOpen)

        let mintModel = AppModel(
            configuration: LaunchConfiguration(
                mode: .debugFixtures(FixtureLaunchOptions(agentAlias: "mint", longHistory: true))
            )
        )
        #expect(mintModel.activeAgentID == "agent-mint")
        #expect(mintModel.activeTone == .mintTeal)
        #expect(mintModel.chat.messages.count == 28)

        let noticeModel = AppModel(
            configuration: LaunchConfiguration(
                mode: .debugFixtures(FixtureLaunchOptions(notice: .attachments, focusComposer: true))
            )
        )
        #expect(noticeModel.notice == UnavailableCopy.attachments)
        #expect(noticeModel.initialFocusComposer)

        let standardAuto = AppModel(
            configuration: LaunchConfiguration(
                mode: .debugFixtures(FixtureLaunchOptions(scenario: .standard, autoSend: true))
            )
        )
        await standardAuto.awaitPendingWork()
        #expect(standardAuto.chat.messages.last?.role == .assistant)
        #expect(standardAuto.chat.messages.last?.delivery == .delivered)

        let busyAuto = AppModel(
            configuration: LaunchConfiguration(
                mode: .debugFixtures(FixtureLaunchOptions(scenario: .busy, autoSend: true))
            )
        )
        await busyAuto.awaitPendingWork()
        #expect(busyAuto.chat.messages.last?.delivery == .busyUnsent)
        #expect(busyAuto.notice?.contains("Not sent") == true)

        let unconfirmedAuto = AppModel(
            configuration: LaunchConfiguration(
                mode: .debugFixtures(FixtureLaunchOptions(scenario: .unconfirmed, autoSend: true))
            )
        )
        await unconfirmedAuto.awaitPendingWork()
        #expect(unconfirmedAuto.chat.messages.last?.delivery == .unconfirmed)
        #expect(unconfirmedAuto.notice?.contains("unconfirmed") == true)
    }

    @MainActor
    @Test func backgroundFailureNoticeSurvivesAgentSwitchAndRetryWorks() async {
        let model = AppModel(
            configuration: LaunchConfiguration(
                mode: .debugFixtures(FixtureLaunchOptions(scenario: .busy))
            )
        )
        model.updateDraft("hello background")
        model.sendDraft()
        // Switch before the background response lands.
        model.selectAgent("agent-citrus")
        await model.awaitPendingWork()
        #expect(model.activeAgentID == "agent-citrus")
        model.selectAgent("agent-hermes")
        #expect(model.chat.messages.last?.delivery == .busyUnsent)
        #expect(model.notice?.contains("Not sent") == true)
        #expect(model.chat.draft == "hello background")

        let busyMessageID = try! #require(model.chat.messages.last?.id)
        let countBeforeRetry = model.chat.messages.count
        model.retry(messageID: busyMessageID)
        #expect(model.chat.messages.count == countBeforeRetry + 1)
        await model.awaitPendingWork()
        #expect(model.chat.messages.count == countBeforeRetry + 1)
        #expect(model.chat.messages[countBeforeRetry - 1].delivery == .failed)
        #expect(model.chat.messages.last?.delivery == .busyUnsent)
    }
    #endif
}
