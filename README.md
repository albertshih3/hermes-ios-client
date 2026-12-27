# Hermes iOS slice

A small, runnable native iPhone SwiftUI slice for the Hermes client: original SwiftUI mascot artwork, a minimal identity drawer, deterministic DEBUG-only fixtures, and a first read-only live connection that loads the main Hermes chat's recent history after the user connects. Nothing is sent, created, or approved; production starts disconnected unless a saved sign-in is restored.

- Shared Xcode scheme: `Hermes` (app + `HermesTests`).
- Swift 6 language mode with complete concurrency checking.
- Minimum deployment target: iOS 26.0. iPhone only (`TARGETED_DEVICE_FAMILY = 1`).
- Apple frameworks only (SwiftUI, Foundation, Observation, CoreGraphics, CryptoKit, Security). No UIKit, no PushKit, no microphone, no third-party packages.
- Live mode is read-only history for the default profile's main chat. Sending, chat creation, approvals, live updates, calls, media, enrollment and device registration remain deferred, and nothing simulates a successful live send.

## Build, test, and run

Requirements: Xcode with an iOS 26+ SDK (verified locally with Xcode 27.2 / iOS 27.2 simulators).

### Exact commands

```sh
# Debug build
xcodebuild build \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17e' \
  -derivedDataPath /tmp/hermes-dd \
  CODE_SIGNING_ALLOWED=NO

# Real tests on iPhone 17e
xcodebuild test \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -destination 'platform=iOS Simulator,name=iPhone 17e' \
  -derivedDataPath /tmp/hermes-dd \
  -resultBundlePath /tmp/hermes-tests-17e.xcresult \
  CODE_SIGNING_ALLOWED=NO

# Real tests on iPhone 18 Pro Max
xcodebuild test \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro Max' \
  -derivedDataPath /tmp/hermes-dd-18promax \
  -resultBundlePath /tmp/hermes-tests-18promax.xcresult \
  CODE_SIGNING_ALLOWED=NO

# Unsigned Release simulator build
xcodebuild build \
  -project Hermes.xcodeproj \
  -scheme Hermes \
  -configuration Release \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro Max' \
  -derivedDataPath /tmp/hermes-release-dd \
  CODE_SIGNING_ALLOWED=NO

# Release fixture exclusion check
scripts/check-release-fixtures.sh \
  /tmp/hermes-release-dd/Build/Products/Release-iphonesimulator/Hermes.app

# Release network guard
scripts/check-release-network.sh \
  /tmp/hermes-release-dd/Build/Products/Release-iphonesimulator/Hermes.app
```

Reusable local pre-PR command:

```sh
scripts/pre-pr.sh
```

- Requires both target simulators (`iPhone 17e` and `iPhone 18 Pro Max`); a missing target fails the run.
- Creates a fresh isolated temporary output directory for every run (DerivedData/result bundles/captures never live in the repository).
- Certification runs require a clean worktree before testing, capture `HEAD`, recheck both `HEAD` and the worktree after testing, then write the tested SHA to `$(git rev-parse --git-dir)/hermes-tested-sha` for the `pre-push` hook. Any stale marker is removed at the start; dirty, failed, or commit-during-run cases never leave a valid marker.
- `HERMES_SKIP_TESTED_MARKER=1 scripts/pre-pr.sh` runs the same verification on a dirty tree (for local verification) but never records a tested SHA.

Reusable CI entry point: `scripts/ci.sh` (dynamically selects a compatible available iPhone simulator).

Hook/guard regression harness (scratch repositories only; never touches this repository's refs, index or marker):

```sh
scripts/verify-hook-guards.sh
```

Local verification on this machine:

- Xcode 27.2 (27B52), iOS 27.2 simulators.
- All Swift Testing suites passed on iPhone 17e and on iPhone 18 Pro Max.
- Unsigned Release simulator build succeeded.
- Release fixture exclusion check passed; the DEBUG positive control confirmed the checked fixture strings are present in Debug and absent in Release.

### Simulator and launch arguments

Production behavior (no arguments):

```sh
xcrun simctl boot '<IPHONE-17E-UDID>'
xcrun simctl install '<IPHONE-17E-UDID>' \
  /tmp/hermes-dd/Build/Products/Debug-iphonesimulator/Hermes.app
xcrun simctl launch '<IPHONE-17E-UDID>' com.example.hermes
```

DEBUG-only deterministic fixtures and reproducible QA/screenshot scenarios:

All fixture flags require `--hermes-fixtures` and are parsed only in DEBUG builds. Release ignores every fixture flag and compiles fixture parsing/content/transport/indicator code out.

| Flag | Effect |
| --- | --- |
| `--hermes-fixtures` | Enables synthetic offline chat, fixture agents, and visible `DEBUG · OFFLINE FIXTURE` badge. Without it, even a Debug build starts disconnected. |
| `--hermes-scenario standard\|busy\|unconfirmed` | Selects deterministic fixture transport behavior (default `standard`; unknown values fall back to `standard`). |
| `--hermes-agent hermes\|mint\|citrus` | Launches with the plum main Hermes agent (default) or a specialist (mint/teal or citrus/burnt-orange). |
| `--hermes-open-drawer` (alias `--hermes-open-switcher`) | Opens the drawer on launch to show the active identity and the expanded three-agent checked switcher. |
| `--hermes-long-history` | Seeds 28 deterministic messages per agent for compact long-history header and reading-position checks. |
| `--hermes-autosend` | Sends one deterministic fixture message on launch; combine with `--hermes-scenario busy` or `unconfirmed` for post-send failure states. |
| `--hermes-notice attachments\|audio\|calls` | Shows the corresponding unavailable-action notice banner on launch. |
| `--hermes-focus-composer` | Focuses the composer on launch to reproduce keyboard screenshots. |

Exact example commands:

```sh
# Standard plum Hermes home
xcrun simctl launch '<UDID>' com.example.hermes --hermes-fixtures

# Drawer + expanded three-agent switcher
xcrun simctl launch '<UDID>' com.example.hermes --hermes-fixtures --hermes-open-drawer

# Specialist identities
xcrun simctl launch '<UDID>' com.example.hermes --hermes-fixtures --hermes-agent mint
xcrun simctl launch '<UDID>' com.example.hermes --hermes-fixtures --hermes-agent citrus

# Long history (compact header / reading position)
xcrun simctl launch '<UDID>' com.example.hermes --hermes-fixtures --hermes-long-history

# Busy / unconfirmed post-send states
xcrun simctl launch '<UDID>' com.example.hermes \
  --hermes-fixtures --hermes-scenario busy --hermes-autosend
xcrun simctl launch '<UDID>' com.example.hermes \
  --hermes-fixtures --hermes-scenario unconfirmed --hermes-autosend

# Notice banner
xcrun simctl launch '<UDID>' com.example.hermes \
  --hermes-fixtures --hermes-notice attachments

# Keyboard-focused composer
xcrun simctl launch '<UDID>' com.example.hermes \
  --hermes-fixtures --hermes-focus-composer
```

## What is in this slice

### Identity, routing, and transport

- `AccountScope` carries account ID, normalized origin (lowercase scheme/host, explicit port, no trailing slash/path), profile and stored session; `SessionKey` adds the conversation ID. Changing any component produces a distinct key. Logout purge clears aliases, targets, transcripts and route dedupe state for one account only and increments a per-account logout generation; any default lookup ticket issued before logout resolves as `.cancelled`, while tickets taken after logging back in resolve normally.
- `BotScope` carries account ID, normalized origin and profile for one bot, reusing `AccountScope` normalization and producing the scoped `AccountScope` once a stored session id is known.
- `LiveAlias` is an ephemeral in-memory alias bound to a scoped key and never persisted.
- `LiveSessionRouter` resolves push/selection/default targets per scope. The latest explicit action wins: a later selection replaces an older push target and a later push replaces an older selection. A late default ticket returns `.supersededBy(...)` when any explicit target landed first. Route IDs are deduplicated per scope, so the same route ID is accepted independently in two scopes. A bot ticket taken on a bot tap completes with the found main chat as `.navigate(SessionKey)` (registry id as stored session, open id as conversation) or `.superseded`/`.cancelled`/`.wrongBot`; resolution order is cancelled, superseded, wrongBot, navigate, and a wrong-bot chat changes no target and does not use up the ticket. Any later selection, accepted push, newer bot tap or explicit `accountSwitched()` supersedes it across the app, duplicate or unknown pushes do not, logout of the ticket's account cancels it even after logging back in while logout of another account does not, a ticket completes at most once, a completed navigation becomes the explicit target, and superseded or cancelled never changes the current target.
- `ChatTransport` is a protocol boundary; `ChatState` is a pure value reducer for draft, send, delivery states, manual busy retry and deduplicated transcripts. The only concrete transport is the DEBUG-only `FixtureChatTransport` actor (typed, deterministic, idempotent per client message ID, no clock/randomness/network).
- Ownership policy: only RPC code `4090` with reason `SESSION_OWNER_BUSY` is definitively unsent (manual retry allowed, automatic retry forbidden). Every other failure — including `4090` with `SESSION_OWNER_UNCONFIRMED`, a missing reason, or an unknown reason, and non-4090 codes — is unconfirmed and never retried.
- Confirmed-busy sends restore the draft only when the composer is empty; a visible Retry action is offered only for confirmed-busy messages. Manually pressing Send with that restored busy text supersedes the old busy bubble (removing its Retry) so the same text cannot be sent twice by hand. Unconfirmed/unknown messages never restore draft text and never retry. Message text supports native selection/copy (`.textSelection(.enabled)`).

### Replay, approvals, and calls

- `ReplayState` is bound to one explicit session (scope + conversation), uses an opaque `String` epoch checked only for equality, and scopes recovery high-water marks by epoch and session. `gateway.ready` is modeled separately as an epoch announcement only (no sequence or snapshot) and never acts as a complete refetch or clear of reconciliation. A valid replay response for an unconfirmed epoch is discarded as `.staleGeneration`, records that epoch's observed high-water sequence for later recovery coverage, and suspends approvals.
- Explicit fixture recovery uses `AuthoritativeRecovery` (authoritative history + a non-optional open-request snapshot; a fixture model, not an invented network endpoint). Reconciliation is required after truncation, gaps, epoch mismatch, malformed/conflicting batches and disconnect; it clears only when the recovery matches the session and confirmed epoch, covers the observed high-water sequence, validates entries/envelopes, is consistent with its snapshot (a history that resolves a request while the snapshot still lists it, omits an open history request, or changes content for one ID is rejected), and supplies the snapshot. Truncated batches return `.refetchRequired` and gaps keep the cursor unchanged; neither advances the cursor or re-enables approvals. A normal contiguous batch without an authoritative snapshot never re-enables suspended approvals. Malformed sequence data (negative/zero sequences, entries past declared latest, duplicate entry IDs/history IDs, conflicting entries at one sequence, impossible overflow cases) fails closed with suspension and an unchanged cursor, without constructing ranges or allocating by declared sequence size. A structurally malformed batch is not evidence of coverage, so it does not raise the high-water mark. In the ordinary replay path, a known open RPC ID with identical content is a harmless duplicate, but changed content under that open ID fails closed as `.malformedBatch(.conflictingRequest)` with unchanged cursor, suspension and high-water recording; it is never silently swapped in. Same-key offer replacement is limited to authoritative recovery/ApprovalCenter reconciliation, not the ordinary path. Snapshot-only fixture recovery remains supported. Replies, events and server requests stay distinct; duplicates are deduplicated.
- Request identity has one RPC source: `ServerRequest.id` is the outer JSON-RPC ID used in live frames, open requests, cancellation and responses; `ApprovalOffer.id` is the distinct nested business `request_id`, and `ApprovalOffer.rpcRequestID` must equal the outer RPC ID. Envelopes must match the bound session scope/conversation and the nested offer; invalid envelopes/snapshots are rejected. On an epoch change, old approval keys are withdrawn and new-epoch open requests are offered even when the raw RPC string is reused.
- `ApprovalCenter` keys approvals by scope + conversation + connection epoch + RPC request ID (so a shared center cannot replace or withdraw another conversation's offer) and supports per-channel suspension. Suspension invalidates offers awaiting decisions and rejects decisions with `.suspended`; `reconcileAuthoritative` withdraws old-epoch/missing offers, offers snapshot approvals, and unsuspends; during authoritative recovery/reconciliation, duplicate same-key offers with changed business identity/content replace the prior offer rather than retaining a stale actionable one (ordinary replay conflicts fail closed as above); `withdraw`, `reconcile(openRequestIDs:)` and `disconnect` remain available. `SessionApprovalGate` is the actual combined decision path connecting replay suppression, recovery, offers and decisions. It presents immutable `ApprovalDecisionToken`s containing session, epoch, RPC ID, presentation generation and the exact offer snapshot; stale tokens (delayed old-epoch taps, same-epoch disconnect/recovery, cross-session taps or changed offers) are rejected as `.staleDecisionToken` without consuming a current offer, and decisions require tokens with no bare-ID shortcut.
- `CallState` is a pure call reducer with `MockCallAdapter` (maps scoped call identities to its own system UUIDs, executes effects, tracks push completion IDs instead of closures; remote work is independent of local audio activation and speech, and a failed second answer tap never clears remote work owned by an in-flight first answer). Every call action/effect carries `CallIdentity` (scope, conversation, invite ID), including late callbacks, so same-ID invites in another scope or conversation are isolated. Effects always report (or report-then-end) before completing a push, and each callback completionID completes exactly once, last:
  - new invitation: `reportIncoming`, then `completePush`;
  - duplicate delivery for the still-active scoped identity: re-`reportIncoming` without ending the active call, then `completePush`;
  - duplicate inactive, stale, busy-distinct or expired delivery: `reportIncoming`, `endReportedCall`, then `completePush`; busy invites are remembered, and expired deliveries also emit `markMissed`; completion remains last;
  - missed, declined, cancelled, timed-out, remote-cancelled or remotely ended calls emit `endSystemCall`; answer actions carry an `actionID` and resolve exactly once via `answerSucceeded` (remote acceptance) or `failAnswer` (immediate rejection, remote rejection, timeout, cancel, teardown/reset while answering).
- Call lifecycle covers authentication-off reporting, exact-once push completions, answer plus activation gating with activation IDs, cancellation (including cancelling outstanding activation), answering/connection timeouts, mute, interruption, teardown/reset preserving abandoned scoped identities through late `answerAccepted` hangup, late activation deactivation only when no other call owns audio, and stopping speech without interrupting remote work. Live calls are never available.

### Synthetic gateway protocol

- `GatewayFrame` is a pure strict JSON-RPC frame decoder and encoder for this offline slice: 2.0 envelopes, integer client RPC IDs, string server request IDs, `gateway.ready`, sequenced session events, `request.cancel` events needing only a non-empty id, and exactly one of `result`/`error` in responses. Session events also carry an optional chat `replay_epoch` (`nil` when absent or non-string; fingerprints ignore it). Wire identifiers (request id, session id, replay epoch, read epoch, cancel id) must be 1 to 256 printable ASCII bytes (0x21 to 0x7E); other values reject the frame/read, while a business `request_id` outside that range makes the request desktop-only. Booleans, fractional numbers, exponents (such as `1e3`), out-of-range integers and `1.0` are never accepted as integers; input is bounded at 8 MiB; rejection values carry reason codes only. The encoders are `session.events.since`, approval answers (which map the internal `allowOnce` action to the wire value `once` explicitly and can only send `once` or `deny`), authority-format `session.resume` and `approval.respond`, and the bot-chat `session.list`, `session.create` and `session.title` requests.
- Actionable legacy approvals are method `approval`, kind absent/null or `command`, a valid business `request_id`, a command with any non-whitespace scalar or a visible description, and offered choices intersecting `{once, deny}`. The shared parser also classifies authority-format prompts: only kind `approval`, `approval_kind` absent/null/`command`, and absent/null `edit`, `jobs`, `file_diff` and `effect` are answerable; a visible `runs_on` is escaped like the title into `ApprovalOffer.runsOn`. `session`, `always`, `all`, never appear in offers or answers. Other kinds and methods (access, network, schedule, schedule_edit, file diff, effect, unknown kind, clarify, sudo, secret, vault, or bad params with a valid id/method) stay desktop-only: only id and method are kept, payload is dropped and never retained in conversation state, and no answer is ever sent. Displayed approval text escapes backslash, control, format, private-use, unassigned, line/paragraph separator, bidi, zero-width, variation, default-ignorable scalars and U+2800 (except newline and tab) visibly, without silent truncation; a non-whitespace command is always shown escaped even when entirely invisible, while description-only requests carry `hasCommand == false`.
- `GatewayConversation` is a pure value reducer bound to one `SessionKey` and live session id (an invalid session id stays idle); one socket belongs to one conversation because read results carry no session id, so sharing a socket needs a shared client RPC id allocator first. It drives the existing `SessionApprovalGate` and uses a single private phase enum plus one optional cursor. It requires a legacy `gateway.ready` first (a malformed first frame goes to `needsNewSocket`; `session_authority:true` goes to `wrongFormat` with the socket dropped and nothing sent, and `openSocket()` works again afterwards), uses a baseline (`session.events.since(0)`, `latest_seq`, transcript, then `since(N)`) unless the confirmed epoch has a cursor, validates baseline reads only for epoch/latest/structure of the lists and covering reads strictly, never traps on sequence arithmetic including `Int.max`, treats `latest_seq` ahead of the last event as a temporary prefix, holds compact live frame records during reads (bounded at 1024, overflow falls back to baseline), keeps only a bounded 512-event SHA-256 fingerprint window and bounded open/resolved sets (1,024 open ids; 65,536 resolved ids per epoch, then terminal `needsNewConversation` that only a new conversation can leave; open-bound overflow may require a new socket), clears held events and moves held requests to the open set whenever a read is sent (events arriving after it are held), merges contiguous held events after the read, drops a conflicting or out-of-order held event and issues one follow-up read, forces one more read when a held request differs from the same id in the read snapshot (the follow-up snapshot is authoritative; desktop-only entries compare by method only), withdraws approvals immediately on `request.cancel`, compares request content exactly via SHA-256 over UTF-8 bytes, keeps resolved ids terminal per epoch (clearing per-epoch state only when the epoch string changes), and stops after three consecutive automatic reads or a read error at `needsRetry` until `retry()` or a new socket. Every re-read routes through one suspended-approval read scheduler, no token is accepted outside live, nothing is sent automatically in `needsRetry`, and events arriving in `needsRetry` are discarded while `request.cancel` still withdraws and marks resolved. Events never become message text and never authorize approvals; logout and stale sockets change nothing.
- `AuthorityConversation` is a pure reducer for the newer session-authority format bound to one `SessionKey`, original session id and socket, driving the same `SessionApprovalGate` with the chat snapshot's `replay_epoch`. It sends nothing before an authority `gateway.ready`, then one `session.resume {profile, session_id, omit_messages:true}`; a missing authority flag becomes `wrongFormat`, other early frames or a second ready become `needsNewSocket`, and invalid session ids or profiles `BotChatLookup` would refuse stay idle. Reads suspend approvals, ignore server requests, and hold session events (1,024; overflow restarts the read). A valid snapshot needs a valid returned `session_id`/`replay_epoch`, integer `last_sequence >= 0`, and structurally valid unique prompts; it adopts the returned live id, seeds epoch/cursor, offers prompts and replays held events checking `replay_epoch` before sequence, restarting a read on gaps, epoch mismatch or malformed approval/clarify payloads. The three-read automatic budget resets only on proof of progress (a numbered event of the live id applied in order, an accepted decision, a new socket, or `retry()`), never merely on a snapshot reply, so repeated resume/reject loops stop at `needsRetry` until `retry()`; any read error goes straight to `needsRetry`. Only command approvals with absent/null excluded fields are offered (`session`/`always` never offered or sent); `runs_on` is escaped into the offer; everything else is desktop-only until settled. Live duplicate requests compare only the resulting offer, its execution generation and answerability (volatile snapshot fields and unknown keys are ignored); changed content starts a read, settled closes immediately with a snapshot-pruned closed set, and `approval.respond` sends the live id and prompt's own generation with request ids never reused across reads and answers. Answer outcomes are sending/confirmed/notApplied/unknown: only a matching `resolved` reply confirms, `already_resolved` closes, error code 4001 is notApplied while any other error code is unknown and both start a read, unreadable replies are unknown and also start a read, socket loss is unknown, and a pending answer is not re-presented on the same socket; a prompt still listed after a failed or unreadable answer is presented again with a fresh token and the answer is never resent automatically. Socket replacement re-offers open prompts with fresh tokens, a changed chat epoch clears open prompts/closed ids/answers, and logout is terminal.
- `BotChatLookup` is a pure value reducer bound to one `BotScope` and one socket: text frames in, recorded effects out. `gateway.ready` carries `session_authority` (absent, `null` or `false` is the legacy format; `true` selects the authority session format; a non-boolean `session_authority` value other than `null` rejects the ready frame like other bad ready fields). A bot's main chat is the session titled exactly `Bot Chat` on that bot's profile, looked up only on a user's tap after `gateway.ready` with `session.list {profile, title:"Bot Chat", limit:200, include_hidden:true}` (main chats are hidden, so `include_hidden` is required, and the lookup is not a pure read because it can restore an accidentally archived Bot Chat; adding a scope param next to title is refused). Legacy rows have `id` (durable registry id), optional `resolved_id` (newest continuation to open) and `title`; authority rows have `id` = the chat's root session, `resolved_id` = the segment to open, `title` = the opened segment's title and `root_title` = the root's title. A non-empty `root_title` alone must be byte-for-byte `Bot Chat`; otherwise `title` must be. `title`, `root_title` and `resolved_id` may be absent or `null` (treated as absent); any other non-string is `unreadableReply`. Empty or whitespace/control-affected profiles fail as `invalidBot` without sending. Replies classify zero rows as `missing`, exactly one match as `found` (`BotChat` carries the bot, `registryID = id`, `openID = resolved_id ?? id`), rows with no match as `unsupportedServer` (never missing, so a server that ignores the title filter is refused only when its rows contain no match), more than one match as `ambiguous`, malformed lists or invalid matching ids as `unreadableReply`, and errors as `serverError`. `create()` works only from `missing` and only on an explicit Start chat tap: fresh lookup (found stops there), then on an empty lookup legacy sends `session.create {profile, hidden:true, follow_profile_config:true}` followed by `session.title {session_id:<runtime id>, title:"Bot Chat"}`, while authority sends one locked `session.create {profile, title:"Bot Chat", source:"gui", hidden:true, follow_profile_config:true}` and never sends `session.title` (any object success goes straight to the confirming lookup; an error is `serverError`). Zero rows after a successful create or title is `unconfirmed`; legacy title error `4022` runs the same confirming lookup (found wins; zero rows is `titleUnavailable`, older format only), and any other title error, non-false `pending`, or non-`Bot Chat` title is `unconfirmed` with nothing further sent. The confirming lookup's row is the only source of the returned ids (`stored_session_id` is never used). Nothing runs in the background, on reconnect, or as an automatic retry; after failure only another user tap starts a new lookup. `prompt.submit` or any message is never sent. Socket closure during a step fails as `connectionLost`; older-socket replies, unknown ids and post-logout replies are ignored; server requests and events are ignored and never answered; on a new socket `lookingUp`/`creating` become `failed(connectionLost)`, `missing` goes back to `idle` (stale), and `found` and `failed` stay; logout is terminal.
- The test target has `RecordingGatewayTransport` to feed scripted synthetic JSON into `GatewayConversation`, `AuthorityConversation` or `BotChatLookup` and record outgoing JSON; it is never compiled into the app target. `scripts/check-release-network.sh` scans every Mach-O in the Release app (including Frameworks) and Info.plist, fails closed if the binary is missing/unreadable, not Mach-O with symbols, if `file`/`nm`/`strings`/`otool`/`find`/`grep`/`plutil` fails, rejects raw sockets (`socket`/`connect`, `getaddrinfo`, `CFSocket`, `CFStream`), Network.framework, `nw_`/`NWConnection`, the recording transport name, an `NSAppTransportSecurity` key, and any `http://`/`https://`/`ws://`/`wss://` literal with a host of at least 4 characters other than `http://127.0.0.1/callback` (scanned in binary strings; compiler-inlined literals of 15 bytes or less are not covered). `URLSession` and `CFNetwork` are allowed.

### Live read-only connection

- The user connects from the drawer with a server address, username, password and optional Cloudflare Access service token. Connect stays disabled until address, username and password are filled; address and Cloudflare values are trimmed (never the password), and entering only one Cloudflare value is refused before any network with `Enter both the Cloudflare Client ID and Cloudflare Client Secret.`. Addresses accept only https (a bare host gets https), optional port (explicit `:443` is the default port); `http`, other schemes, user info and whitespace are refused; path/query/fragment are dropped.
- Sign-in uses the native four-step password flow (`/api/auth/providers`, `/auth/native/authorize`, `/auth/password-login`, `/auth/native/token`) with PKCE S256, at most one same-origin public-host hop, and no cookie flow. The password is never stored or retried automatically; Cancel or dismissing the sheet drops a running sign-in without sending further steps or saving. Refresh rotates tokens through `/auth/native/refresh`; one shared refresh runs for concurrent 401s, belongs to the sign-in rather than a tap, saves/adopts rotated tokens even after cancel/timeout/a newer tap, saves new tokens before one retry, deletes tokens on a refused refresh or second 401 (`Your sign-in ended. Sign in again.`), and keeps tokens on an uncertain refresh. Sign out clears the Keychain item and in-memory secrets, messages and draft immediately, then sends a best-effort `/auth/native/logout`.
- Secrets live in one Keychain generic-password item (`kSecClassGenericPassword`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, not synchronizable): origin, Cloudflare id/secret, provider, access/refresh tokens and login id. If saving fails the session still works until the app closes and the user is warned as the notice after sign-in or a refresh. Secret-holding types redact descriptions, debug descriptions and mirrors. The in-memory `URLSession` (and its cookies) is dropped on sign out and on cancelled or ended sign-in; logout uses and invalidates only the old session first, so a new sign-in is not cancelled by a slow logout.
- One small origin-bound client owns the ephemeral `URLSession` (no disk cache, 20 s timeouts, redirects never followed, bodies over 8 MiB refused). Cloudflare headers and bearer tokens are added only for the configured origin. Redirects are never followed to another origin.
- Open chat and Refresh run the same flow and close the drawer so the chat is visible; only Open chat shows before history is loaded and only Refresh after, and Cancel is available while opening. The flow mints one `ws`-ticket over authenticated HTTP, opens the socket with Cloudflare headers, feeds frames to `BotChatLookup` for profile `default`, calls `open()` after `gateway.ready`, closes the socket on found/missing/failed/timeout/cancel/sign-out, then loads the latest history page with the found open ID. The only frame sent is the lookup's `session.list`; `create()` and every other frame are never used. A 20 s lookup timeout closes the socket (`The server took too long to answer.`). Late results after sign-out or a newer tap are dropped.
- History is shown as plain text in server order with delivered messages (`hermes-<id>`), filtered by role/display-kind rules, with deduplication across pages and `Load earlier messages` prepending while `has_more` is true while keeping the reading position. Bubbles show time only for today's messages and add the date for older messages. Text is never rendered as Markdown and no link detection is used. The header shows Hermes and Read-only; the composer cannot send (`Sending isn't available yet. This is read-only.`). Nothing in live mode creates a chat, sends a message, answers an approval or attaches to the live session.
- Open live items: resuming a found bot main chat (deferred or full history, and automatic continuation of an interrupted turn) is not modelled; a late default-ticket result can still follow a bot navigation, so wiring must use one mechanism; on authority servers Start chat can move aside an existing Bot Chat that cannot be opened, and a Bot Chat owned by another user shows as `serverError`; the working folder of a phone-created chat is left to the server; `titleUnavailable` can persist when a hidden internal session holds the title; approvals on `session_authority` servers are modeled by `AuthorityConversation` (with `GatewayConversation` reporting `wrongFormat`), but attaching with `session.resume` on a real server is not live-verified (it also cancels a pending close, refreshes policy, and counts as opening the chat for plugins, also on reconnect); the transcript is not loaded here (`omit_messages`), `timeout_s` is not shown, password/secret requests are not surfaced, and boundary, why and deadline details from newer servers are not shown yet; whether a live client should advertise `client.capabilities {server_requests: true}`; how transcript hydration is made durable relative to a concurrently advancing `latest_seq`; whether resume hydration should use `session.resume`/`session.activate` in addition to the modeled `session.events.since` flow; an approval answered on another device sends no cancel, so it can stay visible until the next read, so re-read on foreground and around answering; and a request missing from one read is treated as closed for that server run, while servers relaying requests from a separate compute process may omit one temporarily, so cancelled and absent need to be told apart before live use.

### UI and design

- Near-white `#F3F5F4` light background with a soft pink halo centered on the mascot and extending continuously through the status bar (expanded header is transparent; compact header bar extends through the top safe area with no hard edge). Drawer uses a stronger pink glow.
- Centered original glossy dimensional organic mascot (~18% of screen width, 82pt high at 412pt) with a small white name pill below, menu on the left, and a distinct slashed unavailable phone control on the right.
- Pink/plum Hermes is the main and default agent identity (also used by the disconnected header). Specialists keep distinct silhouettes and faces: mint/teal leaf silhouette with a wink, citrus/burnt-orange citrus silhouette with leaf lobes.
- One per-tone accent palette drives user bubbles (~73% max width, saturated fill with white text), the filled composer send button, drawer selection marks and row coloring. All three accents meet white-on-accent contrast and selection-mark contrast in light and dark appearances; dark appearance uses lighter per-tone accent-text tints for Retry and notice glyphs so text contrast stays at or above 4.5:1 on background and surfaces.
- Assistant bubbles are ~86% max width, left aligned; soft asymmetric corners, subdued timestamps, generous spacing, sparse history bottom-aligned.
- Floating 60pt rounded composer with paperclip, mic when empty, and send while typing. Attachments, live audio, live calls, and production sends explain unavailability instead of pretending.
- Minimal functional drawer: active identity, rounded checked list of fixture agents with small mascot markers and 52pt minimum rows, explicit session isolation when switching agents, and no unsupported destinations.
- Accessibility and adaptation: semantic light/dark palettes with unit-tested WCAG contrast (including accent-on-background/surface text), Dynamic Type, VoiceOver labels/values, 44pt hit targets, Reduce Motion-aware animations, safe areas, measured expanded header height, wrapping identity names, moved/compact debug badge at accessibility sizes, immediate header collapse as soon as content moves under the clear expanded header at every text size so content never slips under it, scrollable drawer at large text, composer placeholder that always shows "Not connected" when disconnected (shortened to "Message" only for fixture agents at accessibility sizes), VoiceOver notice announcements, focus moved into the drawer and back to the menu on close, and reading-position preservation (scrolling up cancels pending reply-follow so a delayed reply cannot pull the reader back).
- The Retry button is a separate accessible control (not swallowed by a combined message element): only confirmed-busy messages expose the Retry action/button; pending, unconfirmed, failed and delivered messages do not.
- Per-session notices survive agent switching, including background send failures.
- Visual checks and captures are kept outside the repository (not committed).

### Tests

Suites in `HermesTests` (Swift Testing):

- `IdentityRoutingTests` — scoped keys, origin normalization, account identity, ephemeral aliases, latest explicit action vs late default, per-scope route dedupe, session isolation, logout purge and per-account logout-generation default tickets, plus bot scope/account scoping, bot ticket navigation/superseding/account switch/cancel-at-most-once semantics, and end-to-end lookup+router traces (another chat selected mid-lookup, account switch, reconnect with a late old-socket reply, logout mid-create sending no title request, two bots with identical chat ids).
- `BotChatLookupTests` — nonzero-boolean `session_authority` rejection, ready-gated lookup and exact outgoing JSON, invalid profiles, exact-title/`root_title` nullable-field classification (resolved/bare id/missing/unsupported/ambiguous), malformed/invalid-id/server-error handling, ignored server requests/events/unknown ids, create gating and double-tap, legacy create/title/confirm and authority titled-create/confirm flows with exact JSON and confirming-row ids, legacy title failure/`pending`/title checks and title 4022 conflict, pre-lookup and confirming lookup failures, create-session failures sending no title request, repeated ready while outstanding, malformed frames during create, socket close during create/title/confirm steps, socket transition rules, no automatic retries, create/open before ready, and terminal logout.
- `SessionOwnershipTests` — 4090+BUSY unsent vs 4090+UNCONFIRMED/nil/unknown and other failures unconfirmed with no retry.
- `ReplayTests` — opaque epoch equality, gatewayReady epoch-only behavior, explicit authoritative recovery coverage/high-water/session scoping, unconfirmed-epoch high-water memory, truncation and every gap shape keeping cursor and disabling approvals, ordinary open-request content conflicts (existing open and within one batch), identical redelivery duplicates, conflicting-sequence rejection, history/snapshot contradiction rejection, same-epoch recovery preserving resolved request IDs and rejecting a snapshot that lists one or a history that reopens one, malformed zero/negative/Int.max/inconsistent/duplicate-history rejection without overflow or allocation, snapshot-only recovery preservation, final-state opened/closed reconciliation, RPC/envelope/scope validation, stale generation and late recovery discard.
- `ApprovalTests` — explicit once/deny, scope/conversation/epoch/RPC keys, shared-center conversation isolation, withdraw, reconcile snapshot, per-channel suspend/reconcileAuthoritative/disconnect, changed same-key offer replacement, expiry (including server-managed `nil` expiry), double taps, no text authorization, restart/new epoch independence.
- `SessionApprovalGateTests` — actual combined replay+approval decision path with immutable presentation tokens: delayed epoch-A token rejected without consuming epoch-B replacement, changed same-key offer replacement on recovery, same-epoch disconnect/recovery token invalidation, cross-session delayed taps, ordinary changed-content conflict requiring high-water-covering recovery and invalidating old tokens, conflicting sequence and within-batch conflicts, rejected duplicate-sequence recovery at 1 followed by resolution at 2 closing a fresh token, identical redelivery keeping tokens valid, truncation, all gap shapes, malformed batch suspension, same-epoch gatewayReady, incomplete/late/wrong-session recovery, resolved-snapshot rejection on same-epoch recovery, covering snapshot re-enable, epoch change withdrawing old keys/offering reused RPC IDs, replay closes/opens approvals, scope/conversation isolation.
- `GatewayFrameTests` — strict frame envelope/id/version/type rejects, printable-ASCII identifier rules, inexact integer rejects, 8 MiB bound, ready/session/global/`request.cancel`/server-request/error decoding, optional session-event `replay_epoch` decoding without fingerprint change, explicit `once`/`deny` wire mapping and exact encoders including `session.resume` and `approval.respond`.
- `GatewayConversationTests` — synthetic JSON in/effects out traces for ready/baseline/transcript/approval answer, authority `session_authority:true` rejected as `wrongFormat` with `openSocket()` recovery, single-phase recovery including transcript conflicts, socket generations and invalid-socket burns, malformed first frame handling, invalid session id idle state, epoch reconnect held-cursor vs fresh baseline and same-epoch pre-baseline retained state, resolved/open bounds including `needsNewConversation` and reconnect recovery, transcript replacement and failures, structural read contradictions and fresh reads, identifier validation in reads, `Int.max` sequence handling, temporary `latest_seq` prefix, held live frames/requests overflow baseline, held-event gap follow-up without re-holding, held-request content conflicts forcing an authoritative follow-up read, far-ahead held event coverage, malformed-frame recovery, request-cancel immediate withdrawal in gaps/reads, absence closure vs post-read absence, answered-by-us vs resolved, malformed reuse of known/resolved ids, byte-exact command comparison, desktop-only payload/observation non-retention, `needsRetry` silence and event discard with cancel resolution, isolated conversations and ignored old sockets/logout, invisible command display/`hasCommand`, null kind, backslash/braille/U+2800 escaping, and hostile approval text escaping.
- `AuthorityConversationTests` — authority ready/resume/wrong-format/early-frame rules, invalid session/profile idle state, read suspension and held events including 1,024 overflow, snapshot validation and returned-session adoption, held/live epoch-before-sequence ordering including new-epoch low seq, live sequencing/gap/malformed payload and malformed frames, three-read budget and progress resets (applied event, accepted decision, retry) plus endless resume/reject stopping at `needsRetry`, read error, legacy shared text rules plus newer `approval_kind`/`edit`/`jobs`/`file_diff`/`effect` allowlist, `runs_on` escaping, volatile snapshot fields, desktop-only prompts until settled, immediate settle and closed-set pruning, live duplicate/changed content, exact `approval.respond` JSON and double taps, unique request ids, non-mutating `presentedApprovals()`, stale-token decision, answer outcomes (4001 notApplied, other errors and unreadable replies unknown with new reads), error reopen, pending-answer snapshot suppression, socket close/new tokens, epoch change and terminal logout, ignored server requests/unknown replies, and end-to-end traces (BotChatLookup to allow once/settled/resolved, lost answer reconnect, answered on another device, held request settled before reply, differing returned session id, two profiles with identical ids).
- `CallReducerTests` — report-before-auth, completion ordering/exact-once per callbackID, duplicate/stale/busy/expired delivery effects (including markMissed), scoped identity isolation across scopes/conversations and late callbacks, answer action IDs resolved success/failure exactly once across all paths, answer/audio activation IDs, interruption/outstanding activation cancellation, timeouts, remote cancel, teardown/reset late acceptance, remote end deactivation once, late activation from another call not deactivating active audio, speech vs remote work, adapter UUID mapping, failed second answer tap preserving remote work.
- `ChatStateTests` — disconnected never sends, draft rules, delivery states, busy draft restore + manual retry + manual send superseding busy bubble, no retry for unconfirmed/unknown, reply dedupe, accessibility Retry action matrix, composer placeholder rules.
- `ServerAddressTests` — https/host/port acceptance, lowercasing, dropped path/query/fragment, user-info and scheme refusals, whitespace and invalid ports.
- `SignInTests` — exact four-step requests/headers/bodies, PKCE S256 link, provider selection, password status mapping, loopback `next` validation, token parsing, same-origin public-host hop, cross-origin/Cloudflare redirects, 403 non-JSON Cloudflare refusal, address refusal without network, Cloudflare trimming/partial-token refusal, cancel while step 1 or step 4 is held, transport error mapping, save-failure warning, double tap, and secret redaction in descriptions/reflection/dump.
- `LiveSessionTests` — saved launch makes no request, full ticket/socket/lookup/history flow with exactly one sent frame, close-before-history ordering, missing chat and lookup failures, socket-close/open errors, timeout, cancel, sign-out clears before logout, late results after sign-out and newer taps, shared refresh save-before-retry and refresh surviving cancel/new tap/timeout with exactly one refresh, refresh-401 ending sign-in, stale refresh not clearing a newer refresh, refused/uncertain refresh token handling, 8 MiB refusal, redirect secret isolation, earlier-page prepend/dedupe/empty-page/failure behavior and stale earlier-load flag isolation, and Refresh reload.
- `ChatHistoryTests` — literal row decoding and role/display-kind filtering, exact plain-text preservation, wrong-typed id/role/timestamp rejecting the page, malformed pagination/envelope, and missing content fallback rules.
- `LiveAppModelTests` — default init and fixture mode touch no network or Keychain, saved sign-in shows signed in without connecting, Connect sheet success/inline failures and cancellation while held, save-warning notices after sign-in and refresh, read-only header/composer copy, drawer closing on open/refresh, earlier-message notice behavior, Refresh replacement, immediate sign-out clearing, and sign-in-ended clearing.
- `MessageTimestampTests` — time-only same-day formatting and date addition for older messages with explicit calendar and locale.
- `FixtureTransportTests` — DEBUG-only launch flags and screenshot scenarios, Release flag ignoring, deterministic/idempotent transport, plum main agent and specialists, AppModel isolation, background notice persistence, retry.
- `ThemeAndMetricsTests` — light/dark contrast, per-tone white-on-accent and accent-text-on-background/surface contrast, stable tone colors, 412pt/18 Pro Max metrics, header/auto-scroll/follow-reply rules, immediate header collapse at all text sizes.

## Repository hygiene

- `.gitignore` excludes DerivedData/build products, result bundles, Xcode user state, local captures/screenshots, and private/credential files.
- Local hooks live in `.githooks/` (install with `git config core.hooksPath .githooks`):
  - `pre-commit` blocks direct commits on `main`/`master`.
  - `pre-push` blocks pushes to `main`/`master` (including explicit refspecs), blocks all deletions (including `--delete` refspecs), and verifies the pushed commit matches the SHA recorded by `scripts/pre-pr.sh` in `$(git rev-parse --git-dir)/hermes-tested-sha`.
- `scripts/pre-pr.sh` is the reusable pre-PR command; `scripts/sha-guard.sh` holds shared clean-tree/HEAD/marker checks (including an explicit dirty-tree refusal when recording the tested SHA); `scripts/verify-hook-guards.sh` verifies staged/unstaged/untracked/commit-during-run/failed-run cases, dirty-tree marker refusal, pre-push refusals, Release network-guard rejection/accept/fail-closed cases and the full pre-pr.sh certification/refusal flow in scratch repositories with stubbed build tools only.
- `.github/pull_request_template.md` includes independent review (Claude review) and test evidence fields.
- `.github/workflows/ios-ci.yml` runs on every `pull_request` to any branch with a single required job display name, **iOS build and tests**:
  - standard free `macos-latest` runner, read-only `contents`, no secrets, no skip gates, no `pull_request_target`;
  - pinned GitHub-owned action `actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803` (v6, full SHA) with `persist-credentials: false`;
  - dynamically selects a compatible available iPhone simulator, runs the real tests, builds unsigned Release for simulator, and verifies fixture exclusion (marker, launch flags, fixture agent name and reply phrase) with a Debug positive control plus the Release network guard.

## Files

```text
Hermes.xcodeproj/                      Xcode project + shared Hermes scheme
Hermes/
  HermesApp.swift                      App entry point
  LaunchConfiguration.swift            DEBUG-gated fixture launch options/scenarios
  Models/
    Identity.swift                     AccountScope, SessionKey, LiveAlias, LiveSessionRouter, transcript store, purge
    SessionOwnership.swift             4090+BUSY unsent vs unconfirmed/unknown policy
    ChatModels.swift                   Fixture-only chat models, delivery states, agent tones
    Replay.swift                       Session-bound opaque-epoch replay, gatewayReady, AuthoritativeRecovery, high-water reconciliation
    Approval.swift                     Scoped/epoch/RPC approval state machine with suspend/reconcileAuthoritative/disconnect
    SessionApprovalGate.swift          Combined replay + approval decision path (actual suspended-decision gate)
    Call.swift                         Scoped-identity call reducer, answer action IDs, mock adapter, live-call availability
  Gateway/
    GatewayFrame.swift                 Strict JSON-RPC frame decoder, session event decoding, exact encoders
    GatewayApproval.swift              Approval offer classification, visible-text checks and hostile-scalar escaping
    GatewayConversation.swift          Pure legacy gateway conversation reducer driving SessionApprovalGate (no UI wiring)
    AuthorityConversation.swift        Pure session-authority approval reducer driving SessionApprovalGate (no UI wiring)
    BotChatLookup.swift                Pure bot main-chat lookup/create reducer and value types (no UI wiring)
  Networking/
    ServerAddress.swift                https host/port parsing and refusals
    HTTPClient.swift                   HTTP/socket seams, origin-bound request builder, thin URLSession clients
    Credentials.swift                  Redacted credential values, credential store seam, tiny Keychain wrapper
    LiveSession.swift                  Native sign-in, shared refresh, read-only open flow, history pages, logout
    LiveTypes.swift                    Live state and failure enum with one message per failure
    ChatHistory.swift                  Strict plain-value history page decoder and message id mapping
  State/
    ChatState.swift                    Pure chat state reducer, busy retry, read-only connection state
    AppModel.swift                     MainActor navigation + live/fixture/disconnected orchestration + scenario launch
  Transport/
    ChatTransport.swift                Transport protocol (no network implementation)
  Theme/
    Theme.swift                        Light/dark palettes, contrast helpers, per-tone accents and mascot gradients
    LayoutMetrics.swift                Pure layout, scroll and follow-reply rules
  Views/
    RootView.swift                     Screen + drawer overlay + accessibility focus handoff
    ChatScreen.swift                   Transcript, earlier-page loading, measured header scroll, notice announcements, empty state
    ChatHeaderView.swift               Expanded/compact accessible header, Read-only badge, menu, unavailable phone
    MascotView.swift                   Original glossy SwiftUI mascot artwork (plum main + specialist silhouettes)
    MessageBubbleView.swift            Per-tone bubbles, timestamps, delivery states, selection/copy, retry
    ComposerBar.swift                  60pt floating composer, attach/mic/send, accessibility placeholder, focus scenario
    DrawerView.swift                   Scrollable identity drawer, Connect/Signed-in card, sign-out confirmation, agent list
    ConnectSheet.swift                 Server address, username, password, Cloudflare Access disclosure, inline errors
    DebugModeBadge.swift               Visible DEBUG fixture indicator (#if DEBUG only)
  DebugFixtures/                       #if DEBUG only: synthetic content, long history, deterministic transport
HermesTests/                           19 Swift Testing suites + recording/network test fakes
scripts/                               Simulator selection, CI, pre-PR, SHA guards, hook guard checks, fixture/network Release guards
.githooks/                             pre-commit and pre-push guards
.github/workflows/ios-ci.yml           Pull-request CI (all PRs, exact required job name)
.github/pull_request_template.md       PR template with independent review and test evidence
```

## Limitations

- Live mode is read-only history only: only the default profile's main chat, no sending/creating/approving, no live updates, no push, device registration, enrollment, microphone, real-time calls or media capture. Server-side tokens may stay valid until they expire after sign out on servers without native revocation. The session-list lookup can restore an archived chat, so it only follows a user tap.
- The Keychain wrapper is intentionally tiny and verified by hand in a signed build; unsigned simulator builds cannot use the Keychain. Tests use synthetic fakes and invented `.example`/`.invalid` hosts only and never contact a real server.
- Fixture chat is synthetic, DEBUG-only, local, and deterministic; it never simulates a successful live call or live server delivery.
- Call/approval/replay/gateway logic is modeled and unit-tested with pure reducers, a combined approval gate and mock adapters; no system call UI or PushKit integration is included. `AuthoritativeRecovery` is an explicit fixture recovery model, not a network endpoint. The gateway protocol types (including `AuthorityConversation`) are not wired into the app or UI yet.
- Live gateway items still to verify: attaching with `session.resume` on a real server (including pending-close cancellation, policy refresh and plugin open accounting on reconnect), transcript loading (`omit_messages` is not modelled here), `timeout_s`, password/secret request surfacing, newer-server boundary/why/deadline details, whether to advertise `client.capabilities {server_requests}`, transcript durability relative to `latest_seq`, and resume hydration via `session.resume`/`session.activate`.
- Live updates/reconnection, transcript streaming, approvals, chat creation and sending remain deferred; production shows saved sign-in without connecting until the user taps.
- Release builds are verified as unsigned simulator builds; device signing/archiving is out of scope.
- Rich cards, full inbox, and Pulse are intentionally deferred.
- CI uses the standard free `macos-latest` runner and dynamically selects whatever compatible iPhone simulator is available there; the runner's available Xcode/iOS SDK must be confirmed on the first PR run.
- Ad-hoc launch scenarios are DEBUG-only and intended for reproducible local screenshots/review; Release ignores them.
