# Hermes iOS slice

A small, runnable native iPhone SwiftUI slice for the Hermes client: an offline-capable chat shell with original SwiftUI mascot artwork, a minimal identity drawer, and deterministic DEBUG-only fixtures for local review. Production builds always start in an honest disconnected state.

- Shared Xcode scheme: `Hermes` (app + `HermesTests`).
- Swift 6 language mode with complete concurrency checking.
- Minimum deployment target: iOS 26.0. iPhone only (`TARGETED_DEVICE_FAMILY = 1`).
- Apple frameworks only (SwiftUI, Foundation, Observation, CoreGraphics). No UIKit, no PushKit, no microphone, no networking, no third-party packages.
- No live services, credentials, enrollment, real authentication, device registration, server calls, or simulated successful live calls. Real auth and device registration remain deferred.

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
- `LiveAlias` is an ephemeral in-memory alias bound to a scoped key and never persisted.
- `LiveSessionRouter` resolves push/selection/default targets per scope. The latest explicit action wins: a later selection replaces an older push target and a later push replaces an older selection. A late default ticket returns `.supersededBy(...)` when any explicit target landed first. Route IDs are deduplicated per scope, so the same route ID is accepted independently in two scopes.
- `ChatTransport` is a protocol boundary; `ChatState` is a pure value reducer for draft, send, delivery states, manual busy retry and deduplicated transcripts. The only concrete transport is the DEBUG-only `FixtureChatTransport` actor (typed, deterministic, idempotent per client message ID, no clock/randomness/network).
- Ownership policy: only RPC code `4090` with reason `SESSION_OWNER_BUSY` is definitively unsent (manual retry allowed, automatic retry forbidden). Every other failure — including `4090` with `SESSION_OWNER_UNCONFIRMED`, a missing reason, or an unknown reason, and non-4090 codes — is unconfirmed and never retried.
- Confirmed-busy sends restore the draft only when the composer is empty; a visible Retry action is offered only for confirmed-busy messages. Manually pressing Send with that restored busy text supersedes the old busy bubble (removing its Retry) so the same text cannot be sent twice by hand. Unconfirmed/unknown messages never restore draft text and never retry. Message text supports native selection/copy (`.textSelection(.enabled)`).

### Replay, approvals, and calls

- `ReplayState` is bound to one explicit session (scope + conversation), uses an opaque `String` epoch checked only for equality, and scopes recovery high-water marks by epoch and session. `gateway.ready` is modeled separately as an epoch announcement only (no sequence or snapshot) and never acts as a complete refetch or clear of reconciliation. A valid replay response for an unconfirmed epoch is discarded as `.staleGeneration`, records that epoch's observed high-water sequence for later recovery coverage, and suspends approvals.
- Explicit fixture recovery uses `AuthoritativeRecovery` (authoritative history + a non-optional open-request snapshot; a fixture model, not an invented network endpoint). Reconciliation is required after truncation, gaps, epoch mismatch, malformed/conflicting batches and disconnect; it clears only when the recovery matches the session and confirmed epoch, covers the observed high-water sequence, validates entries/envelopes, is consistent with its snapshot (a history that resolves a request while the snapshot still lists it, omits an open history request, or changes content for one ID is rejected), and supplies the snapshot. Truncated batches return `.refetchRequired` and gaps keep the cursor unchanged; neither advances the cursor or re-enables approvals. A normal contiguous batch without an authoritative snapshot never re-enables suspended approvals. Malformed sequence data (negative/zero sequences, entries past declared latest, duplicate entry IDs/history IDs, conflicting entries at one sequence, impossible overflow cases) fails closed with suspension and an unchanged cursor, without constructing ranges or allocating by declared sequence size. In the ordinary replay path, a known open RPC ID with identical content is a harmless duplicate, but changed content under that open ID fails closed as `.malformedBatch(.conflictingRequest)` with unchanged cursor, suspension and high-water recording; it is never silently swapped in. Same-key offer replacement is limited to authoritative recovery/ApprovalCenter reconciliation, not the ordinary path. Snapshot-only fixture recovery remains supported. Replies, events and server requests stay distinct; duplicates are deduplicated.
- Request identity has one RPC source: `ServerRequest.id` is the outer JSON-RPC ID used in live frames, open requests, cancellation and responses; `ApprovalOffer.id` is the distinct nested business `request_id`, and `ApprovalOffer.rpcRequestID` must equal the outer RPC ID. Envelopes must match the bound session scope/conversation and the nested offer; invalid envelopes/snapshots are rejected. On an epoch change, old approval keys are withdrawn and new-epoch open requests are offered even when the raw RPC string is reused.
- `ApprovalCenter` keys approvals by scope + conversation + connection epoch + RPC request ID (so a shared center cannot replace or withdraw another conversation's offer) and supports per-channel suspension. Suspension invalidates offers awaiting decisions and rejects decisions with `.suspended`; `reconcileAuthoritative` withdraws old-epoch/missing offers, offers snapshot approvals, and unsuspends; during authoritative recovery/reconciliation, duplicate same-key offers with changed business identity/content replace the prior offer rather than retaining a stale actionable one (ordinary replay conflicts fail closed as above); `withdraw`, `reconcile(openRequestIDs:)` and `disconnect` remain available. `SessionApprovalGate` is the actual combined decision path connecting replay suppression, recovery, offers and decisions. It presents immutable `ApprovalDecisionToken`s containing session, epoch, RPC ID, presentation generation and the exact offer snapshot; stale tokens (delayed old-epoch taps, same-epoch disconnect/recovery, cross-session taps or changed offers) are rejected as `.staleDecisionToken` without consuming a current offer, and decisions require tokens with no bare-ID shortcut.
- `CallState` is a pure call reducer with `MockCallAdapter` (maps scoped call identities to its own system UUIDs, executes effects, tracks push completion IDs instead of closures; remote work is independent of local audio activation and speech, and a failed second answer tap never clears remote work owned by an in-flight first answer). Every call action/effect carries `CallIdentity` (scope, conversation, invite ID), including late callbacks, so same-ID invites in another scope or conversation are isolated. Effects always report (or report-then-end) before completing a push, and each callback completionID completes exactly once, last:
  - new invitation: `reportIncoming`, then `completePush`;
  - duplicate delivery for the still-active scoped identity: re-`reportIncoming` without ending the active call, then `completePush`;
  - duplicate inactive, stale, busy-distinct or expired delivery: `reportIncoming`, `endReportedCall`, then `completePush`; busy invites are remembered, and expired deliveries also emit `markMissed`; completion remains last;
  - missed, declined, cancelled, timed-out, remote-cancelled or remotely ended calls emit `endSystemCall`; answer actions carry an `actionID` and resolve exactly once via `answerSucceeded` (remote acceptance) or `failAnswer` (immediate rejection, remote rejection, timeout, cancel, teardown/reset while answering).
- Call lifecycle covers authentication-off reporting, exact-once push completions, answer plus activation gating with activation IDs, cancellation (including cancelling outstanding activation), answering/connection timeouts, mute, interruption, teardown/reset preserving abandoned scoped identities through late `answerAccepted` hangup, late activation deactivation only when no other call owns audio, and stopping speech without interrupting remote work. Live calls are never available.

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

- `IdentityRoutingTests` — scoped keys, origin normalization, account identity, ephemeral aliases, latest explicit action vs late default, per-scope route dedupe, session isolation, logout purge and per-account logout-generation default tickets.
- `SessionOwnershipTests` — 4090+BUSY unsent vs 4090+UNCONFIRMED/nil/unknown and other failures unconfirmed with no retry.
- `ReplayTests` — opaque epoch equality, gatewayReady epoch-only behavior, explicit authoritative recovery coverage/high-water/session scoping, unconfirmed-epoch high-water memory, truncation and every gap shape keeping cursor and disabling approvals, ordinary open-request content conflicts (existing open and within one batch), identical redelivery duplicates, conflicting-sequence rejection, history/snapshot contradiction rejection, malformed zero/negative/Int.max/inconsistent/duplicate-history rejection without overflow or allocation, snapshot-only recovery preservation, final-state opened/closed reconciliation, RPC/envelope/scope validation, stale generation and late recovery discard.
- `ApprovalTests` — explicit once/deny, scope/conversation/epoch/RPC keys, shared-center conversation isolation, withdraw, reconcile snapshot, per-channel suspend/reconcileAuthoritative/disconnect, changed same-key offer replacement, expiry, double taps, no text authorization, restart/new epoch independence.
- `SessionApprovalGateTests` — actual combined replay+approval decision path with immutable presentation tokens: delayed epoch-A token rejected without consuming epoch-B replacement, changed same-key offer replacement on recovery, same-epoch disconnect/recovery token invalidation, cross-session delayed taps, ordinary changed-content conflict requiring high-water-covering recovery and invalidating old tokens, conflicting sequence and within-batch conflicts, identical redelivery keeping tokens valid, truncation, all gap shapes, malformed batch suspension, same-epoch gatewayReady, incomplete/late/wrong-session recovery, covering snapshot re-enable, epoch change withdrawing old keys/offering reused RPC IDs, replay closes/opens approvals, scope/conversation isolation.
- `CallReducerTests` — report-before-auth, completion ordering/exact-once per callbackID, duplicate/stale/busy/expired delivery effects (including markMissed), scoped identity isolation across scopes/conversations and late callbacks, answer action IDs resolved success/failure exactly once across all paths, answer/audio activation IDs, interruption/outstanding activation cancellation, timeouts, remote cancel, teardown/reset late acceptance, remote end deactivation once, late activation from another call not deactivating active audio, speech vs remote work, adapter UUID mapping, failed second answer tap preserving remote work.
- `ChatStateTests` — disconnected never sends, draft rules, delivery states, busy draft restore + manual retry + manual send superseding busy bubble, no retry for unconfirmed/unknown, reply dedupe, accessibility Retry action matrix, composer placeholder rules.
- `FixtureTransportTests` — DEBUG-only launch flags and screenshot scenarios, Release flag ignoring, deterministic/idempotent transport, plum main agent and specialists, AppModel isolation, background notice persistence, retry.
- `ThemeAndMetricsTests` — light/dark contrast, per-tone white-on-accent and accent-text-on-background/surface contrast, stable tone colors, 412pt/18 Pro Max metrics, header/auto-scroll/follow-reply rules, immediate header collapse at all text sizes.

## Repository hygiene

- `.gitignore` excludes DerivedData/build products, result bundles, Xcode user state, local captures/screenshots, and private/credential files.
- Local hooks live in `.githooks/` (install with `git config core.hooksPath .githooks`):
  - `pre-commit` blocks direct commits on `main`/`master`.
  - `pre-push` blocks pushes to `main`/`master` (including explicit refspecs), blocks all deletions (including `--delete` refspecs), and verifies the pushed commit matches the SHA recorded by `scripts/pre-pr.sh` in `$(git rev-parse --git-dir)/hermes-tested-sha`.
- `scripts/pre-pr.sh` is the reusable pre-PR command; `scripts/sha-guard.sh` holds shared clean-tree/HEAD/marker checks (including an explicit dirty-tree refusal when recording the tested SHA); `scripts/verify-hook-guards.sh` verifies staged/unstaged/untracked/commit-during-run/failed-run cases, dirty-tree marker refusal, pre-push refusals and the full pre-pr.sh certification/refusal flow in scratch repositories with stubbed build tools only.
- `.github/pull_request_template.md` includes independent review (Claude review) and test evidence fields.
- `.github/workflows/ios-ci.yml` runs on every `pull_request` to any branch with a single required job display name, **iOS build and tests**:
  - standard free `macos-latest` runner, read-only `contents`, no secrets, no skip gates, no `pull_request_target`;
  - pinned GitHub-owned action `actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803` (v6, full SHA) with `persist-credentials: false`;
  - dynamically selects a compatible available iPhone simulator, runs the real tests, builds unsigned Release for simulator, and verifies fixture exclusion (marker, launch flags, fixture agent name and reply phrase) with a Debug positive control.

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
  State/
    ChatState.swift                    Pure chat state reducer, busy retry, transport value types
    AppModel.swift                     MainActor navigation + fixture/disconnected orchestration + scenario launch
  Transport/
    ChatTransport.swift                Transport protocol (no network implementation)
  Theme/
    Theme.swift                        Light/dark palettes, contrast helpers, per-tone accents and mascot gradients
    LayoutMetrics.swift                Pure layout, scroll and follow-reply rules
  Views/
    RootView.swift                     Screen + drawer overlay + accessibility focus handoff
    ChatScreen.swift                   Transcript, measured header scroll, notice announcements, empty state
    ChatHeaderView.swift               Expanded/compact accessible header, menu, unavailable phone
    MascotView.swift                   Original glossy SwiftUI mascot artwork (plum main + specialist silhouettes)
    MessageBubbleView.swift            Per-tone bubbles, timestamps, delivery states, selection/copy, retry
    ComposerBar.swift                  60pt floating composer, attach/mic/send, accessibility placeholder, focus scenario
    DrawerView.swift                   Scrollable identity drawer, pink glow, mascot-row checked agent list
    DebugModeBadge.swift               Visible DEBUG fixture indicator (#if DEBUG only)
  DebugFixtures/                       #if DEBUG only: synthetic content, long history, deterministic transport
HermesTests/                           9 Swift Testing suites
scripts/                               Simulator selection, CI, pre-PR, SHA guards, hook guard checks, fixture checks
.githooks/                             pre-commit and pre-push guards
.github/workflows/ios-ci.yml           Pull-request CI (all PRs, exact required job name)
.github/pull_request_template.md       PR template with independent review and test evidence
```

## Limitations

- No live transport, real authentication, device registration, enrollment, push notifications, microphone, real-time calls, or media capture. Production is intentionally disconnected.
- Fixture chat is synthetic, DEBUG-only, local, and deterministic; it never simulates a successful live call or live server delivery.
- Call/approval/replay logic is modeled and unit-tested with pure reducers, a combined approval gate and mock adapters; no system call UI or PushKit integration is included. `AuthoritativeRecovery` is an explicit fixture recovery model, not a network endpoint.
- Real authentication and device registration remain deferred; production stays explicitly disconnected.
- Release builds are verified as unsigned simulator builds; device signing/archiving is out of scope.
- Rich cards, full inbox, and Pulse are intentionally deferred.
- CI uses the standard free `macos-latest` runner and dynamically selects whatever compatible iPhone simulator is available there; the runner's available Xcode/iOS SDK must be confirmed on the first PR run.
- Ad-hoc launch scenarios are DEBUG-only and intended for reproducible local screenshots/review; Release ignores them.
