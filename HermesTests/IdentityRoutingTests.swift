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

    @Test func purgeNormalizesAccountIDLikeAccountScope() {
        var router = LiveSessionRouter()
        let keyA = SessionKey(scope: scopeA, conversationID: "conv-a")
        let keyB = SessionKey(scope: scopeB, conversationID: "conv-b")
        let aliasA = router.bindLiveAlias(for: keyA)
        let defaultTicket = router.beginDefaultResolution(for: scopeA)
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let botTicket = router.beginBotResolution(for: bot)
        router.select(keyA)
        router.select(keyB)
        router.purge(accountID: "  account-a  ")
        #expect(router.resolve(alias: aliasA) == nil)
        #expect(router.explicitTarget(for: scopeA) == nil)
        #expect(router.explicitTarget(for: scopeB) == keyB)
        #expect(router.resolveDefault(defaultTicket, defaultConversationID: "conv-default") == .cancelled)
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "open-2")
        #expect(router.resolveBot(botTicket, found: chat) == .cancelled)

        let defaultScope = AccountScope(accountID: "   ", origin: "origin-a", profileID: "profile-a", storedSessionID: "s")
        let defaultKey = SessionKey(scope: defaultScope, conversationID: "conv-default")
        router.select(defaultKey)
        router.purge(accountID: "   ")
        #expect(router.explicitTarget(for: defaultScope) == nil)

        var store = SessionTranscriptStore()
        let timestamp = Date(timeIntervalSince1970: 3_000)
        let messageA = ChatMessage(id: "a1", role: .user, text: "a", timestamp: timestamp)
        let messageB = ChatMessage(id: "b1", role: .user, text: "b", timestamp: timestamp)
        store.append(messageA, to: keyA)
        store.append(messageB, to: keyB)
        store.purge(accountID: "  account-a  ")
        #expect(store.messages(in: keyA).isEmpty)
        #expect(store.messages(in: keyB).map(\.id) == ["b1"])

        let defaultMessage = ChatMessage(id: "d1", role: .user, text: "d", timestamp: timestamp)
        store.append(defaultMessage, to: defaultKey)
        store.purge(accountID: "   ")
        #expect(store.messages(in: defaultKey).isEmpty)
    }

    @Test func botScopeNormalizesIdentityAndBuildsScopedAccount() {
        let bot = BotScope(accountID: "  account-a  ", origin: "  HTTPS://Example.COM/  ", profileID: "profile-a")
        #expect(bot.accountID == "account-a")
        #expect(bot.origin == "https://example.com")
        #expect(bot.profileID == "profile-a")
        let scope = bot.accountScope(storedSessionID: "registry-1")
        #expect(scope.accountID == "account-a")
        #expect(scope.origin == "https://example.com")
        #expect(scope.profileID == "profile-a")
        #expect(scope.storedSessionID == "registry-1")
    }

    @Test func botTicketNavigatesAndCompletesAtMostOnce() {
        var router = LiveSessionRouter()
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let ticket = router.beginBotResolution(for: bot)
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "open-2")
        let key = SessionKey(
            scope: bot.accountScope(storedSessionID: "registry-1"),
            conversationID: "open-2"
        )
        #expect(router.resolveBot(ticket, found: chat) == .navigate(key))
        #expect(router.explicitTarget(for: key.scope) == key)
        #expect(router.resolveBot(ticket, found: chat) == .superseded)
        #expect(router.explicitTarget(for: key.scope) == key)
    }

    @Test func botTicketRejectsDifferentBotWithoutUsingUpTicket() {
        var router = LiveSessionRouter()
        let botA = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let botB = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-b")
        let ticket = router.beginBotResolution(for: botA)
        let wrong = BotChat(bot: botB, registryID: "registry-1", openID: "open-2")
        #expect(router.resolveBot(ticket, found: wrong) == .wrongBot)
        #expect(router.explicitTarget(for: botA.accountScope(storedSessionID: "registry-1")) == nil)
        let right = BotChat(bot: botA, registryID: "registry-1", openID: "open-2")
        let key = SessionKey(scope: botA.accountScope(storedSessionID: "registry-1"), conversationID: "open-2")
        #expect(router.resolveBot(ticket, found: right) == .navigate(key))

        var orderRouter = LiveSessionRouter()
        let cancelledTicket = orderRouter.beginBotResolution(for: botA)
        orderRouter.purge(accountID: "account-a")
        #expect(orderRouter.resolveBot(cancelledTicket, found: wrong) == .cancelled)
        let supersededTicket = orderRouter.beginBotResolution(for: botA)
        _ = orderRouter.beginBotResolution(for: botA)
        #expect(orderRouter.resolveBot(supersededTicket, found: wrong) == .superseded)
    }

    @Test func botTicketLosesToLaterIntentsAndIgnoresDuplicateOrUnknownPush() {
        var router = LiveSessionRouter()
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "open-2")
        let other = SessionKey(
            scope: AccountScope(accountID: "account-b", origin: "origin-b", profileID: "profile-b", storedSessionID: "s"),
            conversationID: "conv-other"
        )

        let selectTicket = router.beginBotResolution(for: bot)
        router.select(other)
        #expect(router.resolveBot(selectTicket, found: chat) == .superseded)
        #expect(router.explicitTarget(for: other.scope) == other)

        var newTapRouter = LiveSessionRouter()
        let firstTicket = newTapRouter.beginBotResolution(for: bot)
        let secondTicket = newTapRouter.beginBotResolution(for: bot)
        #expect(newTapRouter.resolveBot(firstTicket, found: chat) == .superseded)
        #expect(newTapRouter.explicitTarget(for: bot.accountScope(storedSessionID: "registry-1")) == nil)
        #expect(newTapRouter.resolveBot(secondTicket, found: chat) == .navigate(SessionKey(scope: bot.accountScope(storedSessionID: "registry-1"), conversationID: "open-2")))

        var switchRouter = LiveSessionRouter()
        let switchTicket = switchRouter.beginBotResolution(for: bot)
        switchRouter.accountSwitched()
        #expect(switchRouter.resolveBot(switchTicket, found: chat) == .superseded)
        #expect(switchRouter.explicitTarget(for: bot.accountScope(storedSessionID: "registry-1")) == nil)

        var pushRouter = LiveSessionRouter()
        let pushKey = SessionKey(
            scope: AccountScope(accountID: "account-b", origin: "origin-b", profileID: "profile-b", storedSessionID: "s"),
            conversationID: "conv-push"
        )
        let alias = pushRouter.bindLiveAlias(for: pushKey)
        let pushTicket = pushRouter.beginBotResolution(for: bot)
        _ = pushRouter.push(routeID: "route-1", alias: alias)
        #expect(pushRouter.resolveBot(pushTicket, found: chat) == .superseded)
        #expect(pushRouter.explicitTarget(for: pushKey.scope) == pushKey)

        var duplicateRouter = LiveSessionRouter()
        let duplicateKey = SessionKey(
            scope: AccountScope(accountID: "account-b", origin: "origin-b", profileID: "profile-b", storedSessionID: "s"),
            conversationID: "conv-first"
        )
        let duplicateAlias = duplicateRouter.bindLiveAlias(for: duplicateKey)
        _ = duplicateRouter.push(routeID: "route-dup", alias: duplicateAlias)
        let duplicateTicket = duplicateRouter.beginBotResolution(for: bot)
        #expect(duplicateRouter.push(routeID: "route-dup", alias: duplicateAlias) == .duplicate(routeID: "route-dup"))
        let unknownAlias = LiveAlias(token: UUID(), key: duplicateKey)
        #expect(duplicateRouter.push(routeID: "route-unknown", alias: unknownAlias) == .unknownAlias)
        let botKey = SessionKey(scope: bot.accountScope(storedSessionID: "registry-1"), conversationID: "open-2")
        #expect(duplicateRouter.resolveBot(duplicateTicket, found: chat) == .navigate(botKey))
        #expect(duplicateRouter.explicitTarget(for: botKey.scope) == botKey)
    }

    @Test func botTicketCancelledOnlyByItsOwnAccountLogout() {
        var router = LiveSessionRouter()
        let botA = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let botB = BotScope(accountID: "account-b", origin: "origin-b", profileID: "profile-b")
        let chatA = BotChat(bot: botA, registryID: "registry-1", openID: "open-2")
        let chatB = BotChat(bot: botB, registryID: "registry-1", openID: "open-2")

        let ticketA = router.beginBotResolution(for: botA)
        router.purge(accountID: "account-b")
        let keyA = SessionKey(scope: botA.accountScope(storedSessionID: "registry-1"), conversationID: "open-2")
        #expect(router.resolveBot(ticketA, found: chatA) == .navigate(keyA))

        let cancelledTicket = router.beginBotResolution(for: botA)
        router.purge(accountID: "account-a")
        #expect(router.resolveBot(cancelledTicket, found: chatA) == .cancelled)
        #expect(router.explicitTarget(for: keyA.scope) == nil)

        let afterLogin = router.beginBotResolution(for: botA)
        #expect(router.resolveBot(cancelledTicket, found: chatA) == .cancelled)
        #expect(router.resolveBot(afterLogin, found: chatA) == .navigate(keyA))
        #expect(router.explicitTarget(for: keyA.scope) == keyA)

        let ticketB = router.beginBotResolution(for: botB)
        router.purge(accountID: "account-a")
        let keyB = SessionKey(scope: botB.accountScope(storedSessionID: "registry-1"), conversationID: "open-2")
        #expect(router.resolveBot(ticketB, found: chatB) == .navigate(keyB))
        #expect(keyA != keyB)
    }

    @Test func botNavigationBehavesLikeExplicitTargetForDefaultResolution() {
        var router = LiveSessionRouter()
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let scope = bot.accountScope(storedSessionID: "registry-1")
        let defaultTicket = router.beginDefaultResolution(for: scope)
        let botTicket = router.beginBotResolution(for: bot)
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "open-2")
        let key = SessionKey(scope: scope, conversationID: "open-2")
        #expect(router.resolveBot(botTicket, found: chat) == .navigate(key))
        #expect(
            router.resolveDefault(defaultTicket, defaultConversationID: "conv-default")
                == .supersededBy(key)
        )
        #expect(router.explicitTarget(for: scope) == key)
    }

    @Test func sameBotChatIDsNeverMixAcrossAccountsOriginsOrProfiles() {
        let botBase = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let others = [
            BotScope(accountID: "account-b", origin: "origin-a", profileID: "profile-a"),
            BotScope(accountID: "account-a", origin: "origin-b", profileID: "profile-a"),
            BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-b")
        ]
        var keys: Set<SessionKey> = []
        var router = LiveSessionRouter()
        for bot in [botBase] + others {
            let ticket = router.beginBotResolution(for: bot)
            let chat = BotChat(bot: bot, registryID: "registry-1", openID: "open-2")
            guard case .navigate(let key) = router.resolveBot(ticket, found: chat) else {
                Issue.record("Expected navigation for \(bot)")
                continue
            }
            keys.insert(key)
            #expect(router.explicitTarget(for: key.scope) == key)
        }
        #expect(keys.count == 4)
    }

    private func readyLookup(
        bot: BotScope
    ) -> (BotChatLookup, SocketID, RecordingGatewayTransport) {
        var lookup = BotChatLookup(bot: bot)
        let transport = RecordingGatewayTransport()
        let socket = lookup.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-a"}}}"#
        #expect(transport.deliver(ready, to: &lookup, on: socket).isEmpty)
        return (lookup, socket, transport)
    }

    @Test func traceUserOpensAnotherChatWhileLookupIsOutstanding() {
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        var (lookup, socket, transport) = readyLookup(bot: bot)
        var router = LiveSessionRouter()
        let ticket = router.beginBotResolution(for: bot)
        let lookupEffects = lookup.open()
        transport.record(lookupEffects)
        #expect(lookup.status == .lookingUp)

        let other = SessionKey(
            scope: AccountScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a", storedSessionID: "other-stored"),
            conversationID: "other-conv"
        )
        router.select(other)
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","resolved_id":"open-2","title":"Bot Chat"}]}}"#
        #expect(transport.deliver(reply, to: &lookup, on: socket).isEmpty)
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "open-2")
        #expect(lookup.status == .found(chat))
        #expect(router.resolveBot(ticket, found: chat) == .superseded)
        #expect(router.explicitTarget(for: other.scope) == other)
    }

    @Test func traceAccountSwitchSupersedesOutstandingBotLookup() {
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        var (lookup, socket, transport) = readyLookup(bot: bot)
        var router = LiveSessionRouter()
        let ticket = router.beginBotResolution(for: bot)
        transport.record(lookup.open())
        #expect(lookup.status == .lookingUp)
        router.accountSwitched()
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#
        _ = transport.deliver(reply, to: &lookup, on: socket)
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "registry-1")
        #expect(lookup.status == .found(chat))
        #expect(router.resolveBot(ticket, found: chat) == .superseded)
        #expect(router.explicitTarget(for: bot.accountScope(storedSessionID: "registry-1")) == nil)
    }

    @Test func traceReconnectIgnoresLateReplyFromOldSocket() {
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        var (lookup, socket, transport) = readyLookup(bot: bot)
        var router = LiveSessionRouter()
        let oldTicket = router.beginBotResolution(for: bot)
        transport.record(lookup.open())
        lookup.socketClosed(socket)
        #expect(lookup.status == .failed(.connectionLost))

        let newSocket = lookup.openSocket()
        let ready = #"{"jsonrpc":"2.0","method":"event","params":{"type":"gateway.ready","payload":{"replay_epoch":"epoch-b"}}}"#
        #expect(transport.deliver(ready, to: &lookup, on: newSocket).isEmpty)
        let lateReply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-old","title":"Bot Chat"}]}}"#
        #expect(lookup.receive(lateReply, on: socket).isEmpty)
        #expect(lookup.status == .failed(.connectionLost))

        let newTicket = router.beginBotResolution(for: bot)
        transport.record(lookup.open())
        let freshReply = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[{"id":"registry-1","title":"Bot Chat"}]}}"#
        _ = transport.deliver(freshReply, to: &lookup, on: newSocket)
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "registry-1")
        let key = SessionKey(scope: bot.accountScope(storedSessionID: "registry-1"), conversationID: "registry-1")
        #expect(lookup.status == .found(chat))
        #expect(router.resolveBot(oldTicket, found: chat) == .superseded)
        #expect(router.resolveBot(newTicket, found: chat) == .navigate(key))
        #expect(router.explicitTarget(for: key.scope) == key)
    }

    @Test func traceLogoutMidCreateSendsNoTitleRequestAndCancelsTicket() {
        let bot = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        var (lookup, socket, transport) = readyLookup(bot: bot)
        transport.record(lookup.open())
        let missing = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[]}}"#
        _ = transport.deliver(missing, to: &lookup, on: socket)
        #expect(lookup.status == .missing)
        var router = LiveSessionRouter()
        let ticket = router.beginBotResolution(for: bot)
        let createLookup = lookup.create()
        transport.record(createLookup)
        let createReply = #"{"jsonrpc":"2.0","id":2,"result":{"sessions":[]}}"#
        let wouldCreate = lookup.receive(createReply, on: socket)
        transport.record(wouldCreate)
        #expect(wouldCreate.count == 1)
        #expect(wouldCreate[0] == .send(#"{"jsonrpc":"2.0","id":3,"method":"session.create","params":{"profile":"profile-a","hidden":true,"follow_profile_config":true}}"#, on: socket))

        lookup.logOut()
        router.purge(accountID: "account-a")
        let lateCreateReply = #"{"jsonrpc":"2.0","id":3,"result":{"session_id":"runtime-7","stored_session_id":"stored-ignored"}}"#
        #expect(lookup.receive(lateCreateReply, on: socket).isEmpty)
        #expect(transport.recorded.allSatisfy { !$0.contains("session.title") && !$0.contains("prompt.submit") })
        #expect(transport.recorded.count == 3)
        let chat = BotChat(bot: bot, registryID: "registry-1", openID: "open-2")
        #expect(router.resolveBot(ticket, found: chat) == .cancelled)
    }

    @Test func traceTwoBotsWithIdenticalChatIDsNavigateToSeparateScopes() {
        let botOne = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-a")
        let botTwo = BotScope(accountID: "account-a", origin: "origin-a", profileID: "profile-b")
        let chatOne = BotChat(bot: botOne, registryID: "registry-shared", openID: "open-shared")
        let chatTwo = BotChat(bot: botTwo, registryID: "registry-shared", openID: "open-shared")
        var router = LiveSessionRouter()

        var (lookupOne, socketOne, transportOne) = readyLookup(bot: botOne)
        let ticketOne = router.beginBotResolution(for: botOne)
        transportOne.record(lookupOne.open())
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-shared","resolved_id":"open-shared","title":"Bot Chat"}]}}"#
        _ = transportOne.deliver(reply, to: &lookupOne, on: socketOne)
        #expect(lookupOne.status == .found(chatOne))
        let keyOne = SessionKey(scope: botOne.accountScope(storedSessionID: "registry-shared"), conversationID: "open-shared")
        #expect(router.resolveBot(ticketOne, found: chatOne) == .navigate(keyOne))

        var (lookupTwo, socketTwo, transportTwo) = readyLookup(bot: botTwo)
        let ticketTwo = router.beginBotResolution(for: botTwo)
        transportTwo.record(lookupTwo.open())
        let replyTwo = #"{"jsonrpc":"2.0","id":1,"result":{"sessions":[{"id":"registry-shared","resolved_id":"open-shared","title":"Bot Chat"}]}}"#
        _ = transportTwo.deliver(replyTwo, to: &lookupTwo, on: socketTwo)
        #expect(lookupTwo.status == .found(chatTwo))
        let keyTwo = SessionKey(scope: botTwo.accountScope(storedSessionID: "registry-shared"), conversationID: "open-shared")
        #expect(router.resolveBot(ticketTwo, found: chatTwo) == .navigate(keyTwo))
        #expect(keyOne != keyTwo)
        #expect(router.explicitTarget(for: keyOne.scope) == keyOne)
        #expect(router.explicitTarget(for: keyTwo.scope) == keyTwo)
    }
}
