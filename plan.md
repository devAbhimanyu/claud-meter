# ClaudeMeter — Plan & Decision Record

## Why

Working in Claude Code, it's easy to burn through the 5-hour session window or the weekly cap without noticing until you're throttled mid-task. ClaudeMeter is an at-a-glance guard: a macOS menu bar app whose icon changes color as you approach a limit you set. The color change itself is the warning — you glance at the menu bar, you know where you stand.

Personal use, one Mac. Not distributed.

## Decisions (from the design interview)

Each of these was a deliberate choice, not a default. They're recorded here because the *why* isn't visible in the code.

| Decision | Choice | Why |
|---|---|---|
| **Data source** | Both official % (drives the icon) and local JSONL detail (dropdown) | The official endpoint gives the numbers that actually rate-limit you; JSONL gives per-model/cost detail the endpoint doesn't. |
| **Metric driving the icon** | User-selectable in Settings; default = worst of all limits | The API returns several limits (session, weekly, per-model); "whichever is closest to its wall" is the one glance that matters, but power users may want to pin one. |
| **Warning UX** | Icon color only — **no notifications** | *Revised mid-interview.* A repeating notification nag was considered and rejected: since you can't act on a hit 5-hour window except by stopping, a nag mostly punishes you for something you can't fix. The passive color cue is enough. |
| **Icon states** | Mono (normal) → orange (warn, default 80%) → red (critical, default 95%), both thresholds settable; gray = disconnected | Discrete jumps are glanceable at menu-bar size; a continuous gradient reads terribly at 18pt. Mono is the resting state so the menu bar stays native-looking most of the time. |
| **Stack** | Swift 6 + SwiftUI `MenuBarExtra`, SwiftPM, hand-assembled `.app`, ad-hoc codesign | Native `MenuBarExtra` is purpose-built for this; ~15 MB RAM vs 100+ for Electron. No Xcode on the machine, so the `.app` is assembled by a script. |
| **Polling** | Adaptive: 60 s when transcripts show recent activity, 5 min idle; immediate on wake + dropdown-open | Fresh when you're mid-session and burning quota; polite to an undocumented endpoint when you're away. The activity signal is free — the scanner already stats those files. |
| **Distribution** | Personal only — ad-hoc signing, no notarization | Keeps the Claude logo a non-issue and avoids the $99/yr Developer ID + Gatekeeper path. |

## What was verified before building (not assumed)

- **Usage endpoint**: `GET https://api.anthropic.com/api/oauth/usage`, path and field names extracted from the Claude Code binary. Live probe confirmed it returns a modern `limits[]` array (kind/percent/resets_at/scope) *and* legacy `five_hour`/`seven_day` blocks; requires header `anthropic-beta: oauth-2025-04-20`.
- **Auth**: login-Keychain generic password, service `"Claude Code-credentials"`, JSON containing `claudeAiOauth.accessToken` + `expiresAt`.
- **Transcripts**: `~/.claude/projects/<slug>/*.jsonl`; assistant lines carry `message.usage` (token counts) and `message.model`.
- **Toolchain**: Swift 6.3.3 (arm64), Command Line Tools only.

## How the build diverged from the initial plan

The plan was followed, with three deliberate deviations discovered during implementation:

1. **Separate `ClaudeMeterCore` module.** The plan put everything in one target. The build split out a pure, UI-free `ClaudeMeterCore` so the logic (API client, decoder, scanner, pricing, severity, settings) is unit-testable independent of AppKit. This is now the central architectural boundary.
2. **Keychain via `/usr/bin/security`, not `SecItemCopyMatching`.** The planned API-based read would re-trigger the macOS consent prompt on every rebuild (ad-hoc re-signing changes code identity). Shelling out to the Apple-signed `security` binary preserves the one-time "Always Allow" grant.
3. **Micro-harness tests, not `swift test`.** The CLT toolchain has an incomplete Testing.framework (`_TestingInternals` missing) and no XCTest, so tests run as a plain executable (`ClaudeMeterTestRunner`) with a hand-rolled harness.

## Implementation sequence (as executed)

1. Scaffold: git init, SwiftPM package, `MenuBarExtra` shell, prove the hand-built `.app` launches via `bundle.sh`.
2. Probe the real API; capture a sanitized fixture; write a decoder tolerant of unknown/missing fields.
3. Icon: bundle the Claude spark SVG, `IconRenderer` with the three tint states + `Severity` mapping, settings-pane preview buttons to eyeball each state.
4. Live data: `UsageFetcher` + `PollScheduler` + `AppState` → real bars, icon tinted from the driving metric.
5. JSONL summary: `TranscriptScanner` + `Pricing` → today block; activity signal flips the poll cadence.
6. Settings + polish: metric picker, thresholds, launch-at-login, disconnected/stale states.

## Risks and how they're handled

- **Undocumented endpoint may change** → decoder ignores unknowns; on decode failure the icon goes gray with a "re-run the probe" hint rather than showing wrong numbers; `probe-usage.sh` re-pins the schema.
- **Token expires while Claude Code is idle** → expected 401 path with an actionable message; we never refresh the token ourselves (that would race Claude Code's session).
- **Colored icon breaks the template-icon convention** → deliberate; mono is the default, and with no notifications the icon is the only warning surface, so orange/red must stay high-contrast in both light and dark menu bars.
- **Price table drifts** → costs are labeled "est.", table isolated in `Pricing.swift`.

## Deliberately out of scope (v1)

- No notifications, sounds, or menu-bar text — icon color only.
- No historical charts or multi-day trends (that's what ccusage prints in a terminal).
- No incremental JSONL index — today's files are small enough to re-scan per poll, with a per-file (mtime, size) cache to skip unchanged ones.
- No token refresh, no writing to any Claude Code state — strictly read-only.

## Status

Built and verified end-to-end: reads the Keychain token, polls the endpoint (confirmed live connection), renders bars matching `/usage`, tints the icon from the driving metric, shows today's per-model tokens + estimated cost, and registers launch-at-login. Test suite passes (52 checks). Repo is git-initialized but has no commits yet.
