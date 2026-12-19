import Foundation
import Testing
@testable import Hermes

struct IdentityRoutingTests {
    private let scopeA = AccountScope(
        accountID: "account-a",
        origin: "origin-a",
        profileID: "profile-a",
        storedSessionID: "stored-a"
    )
    private let scopeB = AccountScope(
        accountID: "account-b",
        origin: "origin-b",
        profileID: "profile-a",
        storedSessionID: "stored-a"
    )

    @Test func scopedSessionKeysSeparateEveryIdentityComponent() {
        let base = SessionKey(scope: scopeA, conversationID: "conv-1")
        let otherAccount = SessionKey(
            scope: AccountScope(
                accountID: "account-c",
                origin: "origin-a",
                profileID: "profile-a",
                storedSessionID: "stored-a"
            ),
            conversationID: "conv-1"
        )
        let otherOrigin = SessionKey(
            scope: AccountScope(
                accountID: "account-a",
                origin: "origin-b",
                profileID: "profile-a",
                storedSessionID: "stored-a"
            ),
            conversationID: "conv-1"
        )
        let otherProfile = SessionKey(
            scope: AccountScope(
                accountID: "account-a",
                origin: "origin-a",
                profileID: "profile-b",
                storedSessionID: "stored-a"
            ),
            conversationID: "conv-1"
        )
        let otherStored = SessionKey(
            scope: AccountScope(
                accountID: "account-a",
                origin: "origin-a",
                profileID: "profile-a",
                storedSessionID: "stored-b"
            ),
            conversationID: "conv-1"
        )
        let otherConversation = SessionKey(scope: scopeA, conversationID: "conv-2")

        let all = [base, otherAccount, otherOrigin, otherProfile, otherStored, otherConversation]
        #expect(Set(all).count == all.count)
    }

    @Test func originIsNormalizedAndAccountIdentityIsPartOfScope() {
        let upper = AccountScope(
            accountID: "acct-1",
            origin: "  HTTPS://Example.COM/  ",
            profileID: "p",
            storedSessionID: "s"
        )
        let lower = AccountScope(
            accountID: "acct-1",
            origin: "https://example.com",
            profileID: "p",
            storedSessionID: "s"
        )
        #expect(upper.origin == "https://example.com")
        #expect(upper == lower)

        let withPort = AccountScope(
            accountID: "acct-1",
            origin: "https://Example.com:8443/ignored/path",
            profileID: "p",
            storedSessionID: "s"
        )
        #expect(withPort.origin == "https://example.com:8443")

        let fixtureToken = AccountScope(
            accountID: "  ",
            origin: "  Fixture.Origin.Offline/ ",
            profileID: "p",
            storedSessionID: "s"
        )
        #expect(fixtureToken.origin == "fixture.origin.offline")
        #expect(fixtureToken.accountID == "account-default")
    }

    @Test func liveAliasIsEphemeralAndResolvesOnlyWhileBound() {
        var router = LiveSessionRouter()
        let key = SessionKey(scope: scopeA, conversationID: "conv-1")
        let alias = router.bindLiveAlias(for: key)
        #expect(alias.key == key)
        #expect(router.resolve(alias: alias) == key)

        let secondAlias = router.bindLiveAlias(for: key)
        #expect(secondAlias.token != alias.token)
        #expect(router.resolve(alias: secondAlias) == key)

        let unbound = LiveAlias(token: UUID(), key: key)
        #expect(router.resolve(alias: unbound) == nil)
        let unknownPush = router.push(routeID: "route-unknown", alias: unbound)
        #expect(unknownPush == .unknownAlias)
    }

    @Test func lateDefaultLosesToPushTarget() {
        var router = LiveSessionRouter()
        let pushKey = SessionKey(scope: scopeA, conversationID: "conv-push")
        let alias = router.bindLiveAlias(for: pushKey)
        let ticket = router.beginDefaultResolution(for: scopeA)

        let acceptance = router.push(routeID: "route-1", alias: alias)
        #expect(acceptance == .accepted(pushKey))
        #expect(
            router.resolveDefault(ticket, defaultConversationID: "conv-default")
                == .supersededBy(pushKey)
        )
        #expect(router.explicitTarget(for: scopeA) == pushKey)
    }

    @Test func latestExplicitActionWinsBetweenPushAndSelection() {
        var router = LiveSessionRouter()
        let pushKey = SessionKey(scope: scopeA, conversationID: "conv-push")
        let selectedKey = SessionKey(scope: scopeA, conversationID: "conv-selected")
        let alias = router.bindLiveAlias(for: pushKey)
        let ticket = router.beginDefaultResolution(for: scopeA)

        let acceptance = router.push(routeID: "route-push", alias: alias)
        #expect(acceptance == .accepted(pushKey))
        #expect(router.explicitTarget(for: scopeA) == pushKey)

        // A later explicit selection must replace the older push target.
        router.select(selectedKey)
        #expect(router.explicitTarget(for: scopeA) == selectedKey)
        #expect(
            router.resolveDefault(ticket, defaultConversationID: "conv-default")
                == .supersededBy(selectedKey)
        )

        // A later push replaces the older selection again.
        let newerPushKey = SessionKey(scope: scopeA, conversationID: "conv-newer")
        let newerAlias = router.bindLiveAlias(for: newerPushKey)
        let newerAcceptance = router.push(routeID: "route-newer", alias: newerAlias)
        #expect(newerAcceptance == .accepted(newerPushKey))
        #expect(router.explicitTarget(for: scopeA) == newerPushKey)
    }

    @Test func lateDefaultLosesToUserSelection() {
        var router = LiveSessionRouter()
        let selectedKey = SessionKey(scope: scopeA, conversationID: "conv-selected")
        let ticket = router.beginDefaultResolution(for: scopeA)

        router.select(selectedKey)
        #expect(
            router.resolveDefault(ticket, defaultConversationID: "conv-default")
                == .supersededBy(selectedKey)
        )
        #expect(router.explicitTarget(for: scopeA) == selectedKey)
    }

    @Test func defaultResolvesWhenNoExplicitTargetArrives() {
        let router = LiveSessionRouter()
        let ticket = router.beginDefaultResolution(for: scopeA)
        #expect(
            router.resolveDefault(ticket, defaultConversationID: "conv-default")
                == .resolved(SessionKey(scope: scopeA, conversationID: "conv-default"))
        )
    }

    @Test func duplicatePushRouteIDIsIgnoredWithinScope() {
        var router = LiveSessionRouter()
        let firstKey = SessionKey(scope: scopeA, conversationID: "conv-first")
        let secondKey = SessionKey(scope: scopeA, conversationID: "conv-second")
        let firstAlias = router.bindLiveAlias(for: firstKey)
        let secondAlias = router.bindLiveAlias(for: secondKey)

        let firstPush = router.push(routeID: "route-dup", alias: firstAlias)
        #expect(firstPush == .accepted(firstKey))
        let secondPush = router.push(routeID: "route-dup", alias: secondAlias)
        #expect(secondPush == .duplicate(routeID: "route-dup"))
        #expect(router.explicitTarget(for: scopeA) == firstKey)
    }

    @Test func sameRouteIDIsAcceptedIndependentlyInTwoScopes() {
        var router = LiveSessionRouter()
        let keyA = SessionKey(scope: scopeA, conversationID: "conv-a")
        let keyB = SessionKey(scope: scopeB, conversationID: "conv-b")
        let aliasA = router.bindLiveAlias(for: keyA)
        let aliasB = router.bindLiveAlias(for: keyB)

        let pushA = router.push(routeID: "route-shared", alias: aliasA)
        #expect(pushA == .accepted(keyA))
        let pushB = router.push(routeID: "route-shared", alias: aliasB)
        #expect(pushB == .accepted(keyB))
        #expect(router.explicitTarget(for: scopeA) == keyA)
        #expect(router.explicitTarget(for: scopeB) == keyB)
    }

    @Test func explicitIndependentSessionsAreIsolatedByScopeAndConversation() {
        var router = LiveSessionRouter()
        let keyA = SessionKey(scope: scopeA, conversationID: "conv-a")
        let keyB = SessionKey(scope: scopeA, conversationID: "conv-b")
        router.select(keyA)
        #expect(router.explicitTarget(for: scopeA) == keyA)
        #expect(router.explicitTarget(for: scopeB) == nil)

        let ticketB = router.beginDefaultResolution(for: scopeB)
        #expect(
            router.resolveDefault(ticketB, defaultConversationID: "conv-b")
                == .resolved(SessionKey(scope: scopeB, conversationID: "conv-b"))
        )

        router.select(keyB)
        #expect(router.explicitTarget(for: scopeA) == keyB)
        #expect(router.explicitTarget(for: scopeB) == nil)

        let ticketA = router.beginDefaultResolution(for: scopeA)
        #expect(
            router.resolveDefault(ticketA, defaultConversationID: "conv-default")
                == .resolved(keyB)
        )
    }

    @Test func transcriptStoreIsolatesExplicitSessionsAndDeduplicates() {
        var store = SessionTranscriptStore()
        let timestamp = Date(timeIntervalSince1970: 1_000)
        let message = ChatMessage(
            id: "msg-1",
            role: .user,
            text: "hello",
            timestamp: timestamp,
            delivery: .delivered
        )

        let base = SessionKey(scope: scopeA, conversationID: "conv-1")
        let otherScope = SessionKey(scope: scopeB, conversationID: "conv-1")
        let otherConversation = SessionKey(scope: scopeA, conversationID: "conv-2")

        let appendedBase = store.append(message, to: base)
        #expect(appendedBase)
        let appendedDuplicate = store.append(message, to: base)
        #expect(!appendedDuplicate)
        let appendedOtherScope = store.append(message, to: otherScope)
        #expect(appendedOtherScope)
        let appendedOtherConversation = store.append(message, to: otherConversation)
        #expect(appendedOtherConversation)

        #expect(store.messages(in: base).count == 1)
        #expect(store.messages(in: otherScope).count == 1)
        #expect(store.messages(in: otherConversation).count == 1)
        #expect(store.messages(in: SessionKey(scope: scopeA, conversationID: "conv-none")).isEmpty)
    }

    @Test func logoutPurgeClearsOnlyOneAccountAliasesTargetsAndTranscripts() {
        var router = LiveSessionRouter()
        let keyA = SessionKey(scope: scopeA, conversationID: "conv-a")
        let keyB = SessionKey(scope: scopeB, conversationID: "conv-b")
        let aliasA = router.bindLiveAlias(for: keyA)
        let aliasB = router.bindLiveAlias(for: keyB)
        router.select(keyA)
        _ = router.push(routeID: "route-a", alias: aliasA)
        router.select(keyB)
        _ = router.push(routeID: "route-b", alias: aliasB)

        var store = SessionTranscriptStore()
        let timestamp = Date(timeIntervalSince1970: 2_000)
        let messageA = ChatMessage(id: "a1", role: .user, text: "a", timestamp: timestamp)
        let messageB = ChatMessage(id: "b1", role: .user, text: "b", timestamp: timestamp)
        store.append(messageA, to: keyA)
        store.append(messageB, to: keyB)

        router.purge(accountID: "account-a")
        store.purge(accountID: "account-a")

        #expect(router.resolve(alias: aliasA) == nil)
        #expect(router.explicitTarget(for: scopeA) == nil)
        #expect(store.messages(in: keyA).isEmpty)
        // The other account is untouched.
        #expect(router.resolve(alias: aliasB) == keyB)
        #expect(router.explicitTarget(for: scopeB) == keyB)
        #expect(store.messages(in: keyB).map(\.id) == ["b1"])
    }

    @Test func defaultTicketUsesLogoutGenerationAndRecoversAfterLogin() {
        var router = LiveSessionRouter()
        let beforeLogout = router.beginDefaultResolution(for: scopeA)
        router.purge(accountID: "account-a")
        #expect(
            router.resolveDefault(beforeLogout, defaultConversationID: "conv-default")
                == .cancelled
        )

        // A new ticket after logging back in resolves normally.
        let afterLogin = router.beginDefaultResolution(for: scopeA)
        #expect(
            router.resolveDefault(afterLogin, defaultConversationID: "conv-default")
                == .resolved(SessionKey(scope: scopeA, conversationID: "conv-default"))
        )
        // A second logout cancels that ticket while a later ticket resolves again.
        router.purge(accountID: "account-a")
        #expect(
            router.resolveDefault(afterLogin, defaultConversationID: "conv-default")
                == .cancelled
        )
        let afterSecondLogin = router.beginDefaultResolution(for: scopeA)
        #expect(
            router.resolveDefault(afterSecondLogin, defaultConversationID: "conv-default")
                == .resolved(SessionKey(scope: scopeA, conversationID: "conv-default"))
        )

        // Another account's ticket is unaffected.
        let ticketB = router.beginDefaultResolution(for: scopeB)
        #expect(
            router.resolveDefault(ticketB, defaultConversationID: "conv-default")
                == .resolved(SessionKey(scope: scopeB, conversationID: "conv-default"))
        )
    }
}
