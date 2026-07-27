# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

ClaudeMeter is a personal macOS menu bar app (SwiftUI `MenuBarExtra`) that tints the Clawd icon (the Claude Code mascot) by how close the account is to its Claude plan limits. It reads Anthropic's OAuth usage endpoint (the same one Claude Code's `/usage` uses) for the official percentages, and parses local `~/.claude/projects/**/*.jsonl` transcripts for a per-model token/cost breakdown. The color change *is* the warning — there are deliberately no notifications. It also switches between Claude accounts by saving/restoring credential snapshots in the keychain (see below).

## Build, run, test

**This machine has Swift Command Line Tools but no Xcode.** That constraint shapes the whole toolchain — do not reach for `xcodebuild`, `.xcodeproj`, asset catalogs, or `swift test`.

```sh
./scripts/bundle.sh          # swift build -c release → assemble .app → ad-hoc codesign; outputs build/ClaudeMeter.app
open build/ClaudeMeter.app   # run the bundled app
./scripts/test.sh            # run the test suite
./scripts/probe-usage.sh     # print the live usage-endpoint JSON (re-pin the API contract)
swift run ClaudeMeter        # fast dev iteration (Dock icon suppressed in code; launch-at-login is a no-op unbundled)
swift build                  # compile check without bundling
```

**Tests are a plain executable, not `swift test`.** The CLT's Testing.framework is incomplete (`_TestingInternals` is missing) and XCTest is absent, so tests live in the `ClaudeMeterTestRunner` executable target driven by a hand-rolled harness (`Sources/ClaudeMeterTestRunner/TestMain.swift`). To run a single test group, comment out the others in `TestMain.main()` — the harness has no name-based filtering. A failing check prints `✗ <label> [<group>, line N]` and the process exits non-zero.

**Notifications and launch-at-login only work from the bundled `.app`.** For anything touching `SMAppService` or bundle identity, the dev loop is `./scripts/bundle.sh && open build/ClaudeMeter.app`, not `swift run`.

## Module boundary (important)

The package has three targets, and the split is load-bearing:

- **`ClaudeMeterCore`** — pure, UI-free, fully testable logic. Owns the usage API client + decoder (`UsageAPI.swift`), the Keychain token read, the JSONL scanner (`TranscriptScanner.swift`), the pricing table (`Pricing.swift`), the `Severity` mapping, and `AppSettings`. **No AppKit/SwiftUI imports.** Anything the test runner needs to exercise must live here and be `public`.
- **`ClaudeMeter`** — the app: `@main`, `AppState` (the `@MainActor ObservableObject`), `PollScheduler`, `IconRenderer`, and the SwiftUI views. Depends on Core.
- **`ClaudeMeterTestRunner`** — the test executable. Depends on Core only (it cannot import the app target), so **only `ClaudeMeterCore` code is unit-testable**. Test fixtures live in `Sources/ClaudeMeterTestRunner/Fixtures/`.

When adding logic, default to putting the testable part in Core and keeping `ClaudeMeter` as the thin AppKit/SwiftUI shell that renders `AppState`.

## Data flow

`PollScheduler` owns an async loop that, each tick, calls `TranscriptScanner.todaySummary()` and `UsageFetcher.fetch()`, then pushes results into `AppState` (`@MainActor`). Every SwiftUI view reads from `AppState`; nothing fetches on its own. The one exception is `AppState.requestRefresh`, a closure the scheduler installs so the "Refresh" button and dropdown-open can force an immediate poll.

The icon is a **pure function of state**: `AppState.recomputeIcon()` maps the driving limit's utilization through `Severity.of(percent:warnAt:criticalAt:)` to mono/orange/red — there is no crossing-detection or timer state. If the last successful fetch is older than `staleAfter` (15 min) the icon goes gray regardless of the last-known percentage, so colors never lie about freshness.

## Non-obvious mechanics — don't "fix" these

- **Keychain read shells out to `/usr/bin/security`**, not `SecItemCopyMatching`. This is intentional: ad-hoc re-signing on every rebuild changes the app's code identity and would re-trigger the Keychain consent prompt each time, whereas the Apple-signed `security` binary keeps its "Always Allow" grant. See `KeychainTokenProvider.readToken()`.
- **Never use the OAuth refresh token.** `UsageFetcher` reads the access token fresh, and on 401 re-reads it once — but it never refreshes. Refreshing would race Claude Code's own session and could invalidate the user's login. A persistent 401 surfaces as an actionable "use Claude Code once to refresh" message, not an error dialog. This holds for account switching too: credential snapshots are opaque bytes, carried but never parsed or refreshed.
- **Account switching is the app's only write surface** (`AccountManager` in Core, ADR-0002): exactly two keychain namespaces — its own `ClaudeMeter-account-<uuid>` snapshots and the `Claude Code-credentials` slot on switch. `~/.claude.json` is read (`oauthAccount` only) but **never written** — Claude Code rewrites that file constantly and a race could lose its state. Keychain writes go through `security -i` with the hex-encoded secret on **stdin** (never argv — `ps` must never see token material), followed by a mandatory read-back byte-compare.
- **The usage endpoint is undocumented** (path/fields were extracted from the Claude Code binary). The decoder (`UsageDecoding`) tolerates unknown/missing fields: it prefers the modern `limits[]` array and falls back to legacy `five_hour`/`seven_day` blocks. On a decode failure the icon goes gray with a "run scripts/probe-usage.sh" hint rather than showing wrong numbers. If the schema changes, re-run the probe and update the fixture + decoder together.
- **Date parsing has a manual fallback.** The API emits 6-digit fractional seconds that some `ISO8601DateFormatter` configs reject; `UsageDecoding.parseISO8601` tries fractional, then plain, then strips the fraction with a regex.
- **`request` in `UsageFetcher` shadows the `URLRequest` local.** That's fine — leave it.
- **Costs are API-equivalent estimates**, not real charges (subscription usage isn't billed per token). The price table is isolated in `Pricing.swift`; cache rates derive from input price (read 0.1×, 5-min write 1.25×, 1-h write 2×). Keep the "est." labeling in the UI.

## Swift 6 concurrency

Strict concurrency is on. `UsageFetcher` and `TranscriptScanner` are `actor`s; `AppState` and `PollScheduler` are `@MainActor`. The wake-from-sleep observer deliberately routes through a `static weak var wakeTarget` to avoid capturing non-`Sendable` `self` in the `NSWorkspace` notification closure — keep that pattern if you touch `PollScheduler.startIfNeeded()`.

## Where to look

- `plan.md` — why the app exists and the decisions behind it (from the design interview).
- `docs/architecture.md` — component responsibilities and the data-flow diagram.
- `docs/data-contracts.md` — the usage-endpoint shape, the JSONL transcript shape this depends on, and the Keychain item, with re-verification steps.
