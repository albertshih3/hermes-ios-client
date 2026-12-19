import Foundation
import Testing
@testable import Hermes

struct ChatStateTests {
    private let scope = AccountScope(
        accountID: "account-a",
        origin: "origin-a",
        profileID: "profile-a",
        storedSessionID: "stored-a"
    )
    private let date = Date(timeIntervalSince1970: 1_000)

    @Test func productionDisconnectedNeverSendsOrFabricatesMessages() {
        var state = ChatState(connection: .disconnected)
        state.updateDraft("hello")
        #expect(state.composerShowsSend)
        #expect(!state.canSend)

        let outgoing = state.beginSend(clientMessageID: "m1", now: date)
        #expect(outgoing == nil)
        #expect(state.messages.isEmpty)
        #expect(state.inlineNotice == "Not connected. Nothing was sent.")
        #expect(state.draft == "hello")
        #expect(state.pendingClientIDs.isEmpty)
    }

    @Test func whitespaceDraftShowsMicAndCannotSend() {
        var state = ChatState(
            sessionKey: SessionKey(scope: scope, conversationID: "conv-1"),
            connection: .fixtureOffline
        )
        state.updateDraft("   \n ")
        #expect(state.trimmedDraft.isEmpty)
        #expect(!state.composerShowsSend)
        #expect(!state.canSend)
        let noSend = state.beginSend(clientMessageID: "m1", now: date)
        #expect(noSend == nil)
        #expect(state.messages.isEmpty)
    }

    @Test func fixtureSendClearsDraftAndDeduplicatesReplies() {
        let key = SessionKey(scope: scope, conversationID: "conv-1")
        var state = ChatState(sessionKey: key, connection: .fixtureOffline)
        state.updateDraft("  hello fixture  ")
        #expect(state.canSend)
        #expect(state.composerShowsSend)

        let outgoing = state.beginSend(clientMessageID: "m1", now: date)
        #expect(outgoing == OutgoingMessage(clientMessageID: "m1", session: key, text: "hello fixture", timestamp: date))
        #expect(state.draft.isEmpty)
        #expect(state.messages.count == 1)
        #expect(state.messages[0].delivery == .pending)
        #expect(state.messages[0].role == .user)
        #expect(state.pendingClientIDs == ["m1"])

        // Same client ID cannot be sent twice.
        state.updateDraft("again")
        let duplicateSend = state.beginSend(clientMessageID: "m1", now: date)
        #expect(duplicateSend == nil)
        #expect(state.messages.count == 1)

        let reply = ChatMessage(
            id: "reply-m1",
            role: .assistant,
            text: "Deterministic reply",
            timestamp: date.addingTimeInterval(1),
            delivery: .delivered
        )
        state.applySendResponse(
            TransportSendResponse(result: .delivered(seq: 1), reply: reply),
            clientMessageID: "m1"
        )
        #expect(state.messages.map(\.id) == ["m1", "reply-m1"])
        #expect(state.messages[0].delivery == .delivered)
        #expect(state.pendingClientIDs.isEmpty)

        let appendedAgain = state.appendUnique(reply)
        #expect(!appendedAgain)
        #expect(state.messages.count == 2)
    }

    @Test func busyResponseMarksUnsentRestoresDraftAndAllowsManualRetry() {
        let key = SessionKey(scope: scope, conversationID: "conv-1")
        var state = ChatState(sessionKey: key, connection: .fixtureOffline)
        state.updateDraft("hello")
        _ = state.beginSend(clientMessageID: "m1", now: date)
        state.applySendResponse(
            TransportSendResponse(result: .rejected(.sessionOwnerBusy)),
            clientMessageID: "m1"
        )
        #expect(state.messages.count == 1)
        #expect(state.messages[0].delivery == .busyUnsent)
        #expect(state.pendingClientIDs.isEmpty)
        #expect(state.inlineNotice?.contains("Not sent") == true)
        #expect(state.draft == "hello")

        // Manual retry is allowed only for the confirmed-busy message.
        let retry = state.beginRetry(of: "m1", clientMessageID: "m2", now: date.addingTimeInterval(5))
        #expect(retry?.clientMessageID == "m2")
        #expect(retry?.text == "hello")
        #expect(retry?.session == key)
        #expect(state.messages.map(\.id) == ["m1", "m2"])
        #expect(state.messages[0].delivery == .failed)
        #expect(state.messages[1].delivery == .pending)
        #expect(state.draft.isEmpty)
        #expect(state.pendingClientIDs == ["m2"])

        // Retrying a non-busy message is rejected.
        let secondRetry = state.beginRetry(of: "m1", clientMessageID: "m3", now: date)
        #expect(secondRetry == nil)
    }

    @Test func busyResponseKeepsNewerDraftText() {
        let key = SessionKey(scope: scope, conversationID: "conv-1")
        var state = ChatState(sessionKey: key, connection: .fixtureOffline)
        state.updateDraft("first")
        _ = state.beginSend(clientMessageID: "m1", now: date)
        state.updateDraft("second draft")
        state.applySendResponse(
            TransportSendResponse(result: .rejected(.sessionOwnerBusy)),
            clientMessageID: "m1"
        )
        #expect(state.messages[0].delivery == .busyUnsent)
        #expect(state.draft == "second draft")
    }

    @Test func unconfirmedAndUnknownResponsesNeverRestoreDraftOrRetry() {
        let key = SessionKey(scope: scope, conversationID: "conv-1")
        var state = ChatState(sessionKey: key, connection: .fixtureOffline)
        state.updateDraft("hello")
        _ = state.beginSend(clientMessageID: "m1", now: date)
        state.applySendResponse(
            TransportSendResponse(result: .rejected(.sessionOwnerUnconfirmed)),
            clientMessageID: "m1"
        )
        #expect(state.messages[0].delivery == .unconfirmed)
        #expect(state.inlineNotice?.contains("unconfirmed") == true)
        #expect(state.pendingClientIDs.isEmpty)
        #expect(state.draft.isEmpty)
        let retry = state.beginRetry(of: "m1", clientMessageID: "m2", now: date)
        #expect(retry == nil)

        var unknownState = ChatState(sessionKey: key, connection: .fixtureOffline)
        unknownState.updateDraft("hello")
        _ = unknownState.beginSend(clientMessageID: "m3", now: date)
        unknownState.applySendResponse(
            TransportSendResponse(result: .rejected(.unknown(rpcCode: 502, code: nil))),
            clientMessageID: "m3"
        )
        #expect(unknownState.messages[0].delivery == .unconfirmed)
        #expect(unknownState.pendingClientIDs.isEmpty)
        #expect(unknownState.draft.isEmpty)
        let unknownRetry = unknownState.beginRetry(of: "m3", clientMessageID: "m4", now: date)
        #expect(unknownRetry == nil)
    }

    @Test func deduplicateConversationRepliesAcrossApplication() {
        let key = SessionKey(scope: scope, conversationID: "conv-1")
        var state = ChatState(sessionKey: key, connection: .fixtureOffline)
        state.updateDraft("hello")
        _ = state.beginSend(clientMessageID: "m1", now: date)
        let reply = ChatMessage(id: "reply-m1", role: .assistant, text: "one", timestamp: date)
        let response = TransportSendResponse(result: .delivered(seq: 1), reply: reply)
        state.applySendResponse(response, clientMessageID: "m1")
        state.applySendResponse(response, clientMessageID: "m1")
        #expect(state.messages.map(\.id) == ["m1", "reply-m1"])
    }

    @Test func manualSendOfRestoredBusyTextSupersedesOldRetryableMessage() {
        let key = SessionKey(scope: scope, conversationID: "conv-1")
        var state = ChatState(sessionKey: key, connection: .fixtureOffline)
        state.updateDraft("hello")
        _ = state.beginSend(clientMessageID: "m1", now: date)
        state.applySendResponse(
            TransportSendResponse(result: .rejected(.sessionOwnerBusy)),
            clientMessageID: "m1"
        )
        #expect(state.messages.map(\.delivery) == [.busyUnsent])
        #expect(state.draft == "hello")

        // Pressing Send with the restored text supersedes the old busy bubble,
        // removing its Retry so the same text cannot be sent twice by hand.
        let outgoing = state.beginSend(clientMessageID: "m2", now: date.addingTimeInterval(1))
        #expect(outgoing?.text == "hello")
        #expect(state.messages.map(\.id) == ["m1", "m2"])
        #expect(state.messages.map(\.delivery) == [.failed, .pending])
        #expect(state.draft.isEmpty)
        #expect(state.messages[0].availableAccessibilityActions.isEmpty)
        #expect(state.messages[1].availableAccessibilityActions.isEmpty)

        // The new send can become busy and receive its own Retry.
        state.applySendResponse(
            TransportSendResponse(result: .rejected(.sessionOwnerBusy)),
            clientMessageID: "m2"
        )
        #expect(state.messages.map(\.delivery) == [.failed, .busyUnsent])
        #expect(state.messages[1].availableAccessibilityActions == [.retrySend])
        #expect(state.draft == "hello")
    }

    @Test func accessibilityRetryActionOnlyExistsForConfirmedBusyMessages() {
        let timestamp = Date(timeIntervalSince1970: 1_000)
        let cases: [(MessageDelivery, [MessageAccessibilityAction])] = [
            (.delivered, []),
            (.pending, []),
            (.busyUnsent, [.retrySend]),
            (.unconfirmed, []),
            (.failed, [])
        ]
        for (delivery, expectedActions) in cases {
            let message = ChatMessage(
                id: "m-\(delivery)",
                role: .user,
                text: "hello",
                timestamp: timestamp,
                delivery: delivery
            )
            #expect(message.availableAccessibilityActions == expectedActions)
        }
    }

    @Test func composerPlaceholderKeepsDisconnectedCopyAtAccessibilitySizes() {
        #expect(
            ComposerPlaceholder.text(agentName: nil, isAccessibilitySize: false)
                == "Not connected"
        )
        #expect(
            ComposerPlaceholder.text(agentName: nil, isAccessibilitySize: true)
                == "Not connected"
        )
        #expect(
            ComposerPlaceholder.text(agentName: "Hermes", isAccessibilitySize: false)
                == "Message Hermes"
        )
        #expect(
            ComposerPlaceholder.text(agentName: "Hermes", isAccessibilitySize: true)
                == "Message"
        )
    }
}
