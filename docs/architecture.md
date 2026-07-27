# Architecture

How ClaudeMeter is put together and why. For the *decisions* behind the app see [`../plan.md`](../plan.md); for the *external shapes* it depends on see [`data-contracts.md`](data-contracts.md).

## Module boundary

The SwiftPM package (`Package.swift`) has three targets, and the split is the single most important structural fact about the codebase:

```
ClaudeMeterCore   ──depends on──▶  (Foundation only, no AppKit/SwiftUI)
      ▲     ▲
      │     └──────────────┐
ClaudeMeter          ClaudeMeterTestRunner
(app: @main, AppKit) (test executable)
```

- **`ClaudeMeterCore`** is pure, UI-free logic: the usage API client and decoder, the Keychain read, the JSONL scanner, the pricing table, the severity mapping, and settings. It imports only `Foundation`. Everything here is `public` so the test runner can reach it.
- **`ClaudeMeter`** is the app — `@main`, the observable app state, the poll scheduler, the icon renderer, and the SwiftUI views. It depends on Core and is the only target that touches AppKit/SwiftUI/`SMAppService`.
- **`ClaudeMeterTestRunner`** is the test executable. It depends on **Core only** — it *cannot* import the app target. The practical consequence: **only `ClaudeMeterCore` is unit-testable.** Fixtures live in `Sources/ClaudeMeterTestRunner/Fixtures/`.

**Extension guidance:** when you add behavior, put the part worth testing in Core and keep `ClaudeMeter` a thin layer that renders `AppState`. If you find yourself wanting to unit-test something in the app target, that's the signal to move it down into Core.

## Data flow

Exactly one component fetches; everything else reads.

```
                    ┌───────────────────────── PollScheduler (@MainActor) ─────────────────────────┐
                    │  async loop, interval chosen by nextInterval()                                │
                    │    • wake-from-sleep  → pollNow()  (via static weak wakeTarget)                │
                    │    • Refresh button / dropdown-open → AppState.requestRefresh() → pollNow()    │
                    └──────────────┬───────────────────────────────────┬───────────────────────────┘
                                   │ each tick                          │ each tick
                                   ▼                                    ▼
                 TranscriptScanner.todaySummary()            UsageFetcher.fetch()
                 (actor; reads ~/.claude JSONL)              (actor; GET /api/oauth/usage)
                                   │                                    │
                                   ▼                                    ▼
                        AppState.applyToday(_)         AppState.applySuccess(_) / applyFailure(_)
                                   └───────────────┬────────────────────┘
                                                   ▼
                                        AppState (@MainActor, ObservableObject)
                                                   │  @Published
                                   ┌───────────────┼──────────────────┐
                                   ▼               ▼                  ▼
                              MenuView       LimitRow /          IconRenderer.image(for:)
                                             TodaySummarySection  → menu-bar NSImage
```

`PollScheduler.startIfNeeded()` installs `AppState.requestRefresh` — a `@MainActor` closure — so the UI can trigger an immediate poll without holding a reference to the scheduler. The views never call the network or the scanner directly; they only read `@Published` properties on `AppState`.

**Accounts (since the multi-account feature):** each tick also calls `AccountManager.captureCurrent()` (actor, `Sources/ClaudeMeterCore/Accounts.swift`), which reads `oauthAccount` from `~/.claude.json`, auto-registers the logged-in account, and re-snapshots its credential blob into `ClaudeMeter-account-<uuid>`; results land in `AppState.applyAccounts(_:active:)` and render as the dropdown's `AccountsSection`. `requestSwitch`/`requestRemoveAccount` closures are installed alongside `requestRefresh`; a switch writes the stored snapshot back into `Claude Code-credentials` (via `KeychainStore`, secrets over stdin — never argv), invalidates `UsageFetcher`'s cached token, and forces a poll. This is the one place the app *writes* Claude Code state — scope and reasoning in `docs/adr/0002-account-switching-writes-credentials.md`.

## The icon is a pure function of state

There is no notification logic, no crossing detection, and no timer that watches thresholds. `AppState.recomputeIcon()` is called whenever inputs change (new snapshot, settings edit, or the debug override) and derives the icon in one shot:

1. If `debugForcedState` is set (Settings preview buttons), use it.
2. Else if the last successful fetch is older than `staleAfter` (15 min), or there's no driving limit, go **gray** (disconnected) — colors must never outlive the data that justifies them.
3. Else map the driving limit through `Severity.of(percent:warnAt:criticalAt:)` → `.normal`/`.warn`/`.critical` → mono/orange/red.

The **driving limit** is `AppState.drivingLimit`: the limit whose `id` matches the user's `drivingMetricID` setting, falling back to `snapshot.worst` (the max-percent limit) when the setting is "worst of all" or the pinned limit disappeared from the response.

`Severity.of` clamps `criticalAt` up to `warnAt` if the user drags critical below warn, so warn always wins in that inverted case.

## Component responsibilities

### `ClaudeMeterCore`

| Type | File | Responsibility |
|---|---|---|
| `LimitStatus` | `UsageAPI.swift` | One limit (kind, optional scope model, percent, reset date); derives `id` and a human `displayName`. |
| `UsageSnapshot` | `UsageAPI.swift` | The set of limits from one fetch; `worst` and `limit(id:)` lookups. |
| `UsageDecoding` | `UsageAPI.swift` | Decodes the endpoint JSON — prefers the modern `limits[]` array, falls back to legacy blocks; `parseISO8601` handles the fractional-seconds quirk. Tolerant of unknown/missing fields. |
| `OAuthToken` / `KeychainTokenProvider` | `UsageAPI.swift` | Reads Claude Code's OAuth credentials via `/usr/bin/security`; exposes access token + expiry. |
| `UsageFetcher` | `UsageAPI.swift` | **Actor.** Caches the token, issues the GET, re-reads once on 401, maps status codes to `UsageFetchError`. |
| `TranscriptActivity` | `TranscriptScanner.swift` | `lastActivity()` — newest JSONL mtime under the projects dir; the poll-cadence signal. |
| `ModelUsage` / `TodaySummary` | `TranscriptScanner.swift` | Per-model token tallies (input/output/cache buckets) + `shortName`; the sorted day summary. |
| `TranscriptScanner` | `TranscriptScanner.swift` | **Actor.** Scans today's JSONL into a `TodaySummary`; per-file `(mtime, size)` cache; dedups streaming duplicates by message id; skips synthetic/error/malformed lines. |
| `Pricing` | `Pricing.swift` | Static API-equivalent price table (substring match on model id); per-usage and per-summary cost, with an "unknown model" flag. |
| `Severity` | `Severity.swift` | Pure `(percent, warnAt, criticalAt) → .normal/.warn/.critical`, critical clamped ≥ warn. |
| `AppSettings` | `AppSettings.swift` | `Codable` settings (driving metric id, warn/critical thresholds, launch-at-login); JSON-encoded into `UserDefaults` under one key. |

### `ClaudeMeter` (app)

| Type | File | Responsibility |
|---|---|---|
| `ClaudeMeterApp` | `ClaudeMeterApp.swift` | `@main`; sets `.accessory` activation policy; builds the `MenuBarExtra(.window)`; wires launch-at-login and starts the scheduler from the label's `.task`. |
| `AppState` | `AppState.swift` | `@MainActor ObservableObject` — the single source of UI truth: snapshot, today summary, freshness, error text, computed `iconState`, and settings. |
| `PollScheduler` | `PollScheduler.swift` | `@MainActor` async poll loop; adaptive interval; wake observer; `requestRefresh` wiring. |
| `IconState` / `IconRenderer` | `IconRenderer.swift` | Renders the bundled spark SVG to an `NSImage` per state — mono is a template image, orange/red/gray are `sourceAtop` tints; results cached. |
| `LaunchAtLogin` | `LaunchAtLogin.swift` | `SMAppService.mainApp` register/unregister; no-op when unbundled. |
| `MenuView` / `LimitRow` / `TodaySummarySection` | `MenuView.swift` | The dropdown: per-limit bars with reset times, the "Today" block, Refresh/Quit, and the Settings toggle. |
| `SettingsView` | `SettingsView.swift` | Metric picker, threshold sliders (each keeps warn ≤ critical), launch-at-login toggle, icon-state preview buttons. |

## Swift 6 concurrency

Strict concurrency is on. The model:

- `UsageFetcher` and `TranscriptScanner` are **actors** — the fetch and the filesystem scan run off the main actor. `PollScheduler.nextInterval()` also hops to a detached utility task for the mtime walk.
- `AppState` and `PollScheduler` are **`@MainActor`** — all UI state mutation is main-actor-isolated.
- **Wake-observer gotcha:** the `NSWorkspace.didWakeNotification` closure can't capture non-`Sendable` `self`. `PollScheduler` works around this with a `static weak var wakeTarget` that the closure resolves on the main actor. Preserve that pattern if you touch `startIfNeeded()` — capturing `self` directly will not compile under Swift 6.

## Build & test toolchain

The machine has Command Line Tools, **not Xcode**. Consequences baked into the repo:

- No `.xcodeproj`, no asset catalog. The Claude spark is a bundled SVG (`Sources/ClaudeMeter/Resources/claude-spark.svg`) rendered at runtime, not an image set.
- The `.app` is assembled by `scripts/bundle.sh` (`swift build -c release` → copy binary + `Info.plist` + resource bundle → ad-hoc `codesign -s -`). `Info.plist` sets `LSUIElement` (menu-bar-only, no Dock) and bundle id `com.manyu.claudemeter`.
- Tests are a plain executable (`ClaudeMeterTestRunner`) run by `scripts/test.sh`, because the CLT's Testing.framework is missing `_TestingInternals` and XCTest is absent. See `CLAUDE.md` for the single-test workflow.
