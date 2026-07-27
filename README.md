# ClaudeMeter

Personal macOS menu bar app that watches Claude plan usage. The Clawd icon tints by severity — template monochrome normally, **orange** past your warn threshold (default 80%), **red** past critical (default 95%), gray when disconnected. The color change is the warning; there are no notifications by design.

> **Unofficial.** Not affiliated with, endorsed by, or supported by Anthropic. It reads an undocumented endpoint that can change or disappear without notice.

Data sources:

- **Official limits** — polls the same OAuth endpoint Claude Code's `/usage` uses (`GET api.anthropic.com/api/oauth/usage`), authenticated with the token Claude Code stores in the login Keychain. Session/weekly/scoped percentages and reset times shown as bars in the dropdown.
- **Local transcripts** — parses today's `~/.claude/projects/**/*.jsonl` for per-model token counts and an estimated API-equivalent cost (ccusage-style, labeled "est.").

Polling is adaptive: 60 s while transcripts show recent activity, 5 min idle, plus immediate refresh on wake-from-sleep and dropdown open.

## Build & run (no Xcode required)

```sh
./scripts/bundle.sh          # swift build -c release + assemble + ad-hoc sign
open build/ClaudeMeter.app
```

Dev loop: `swift run ClaudeMeter` also works (Dock icon suppressed via activation policy; launch-at-login is a no-op unbundled).

## Test

```sh
./scripts/test.sh            # runs the ClaudeMeterTestRunner executable
```

The project targets a Command Line Tools-only toolchain (no Xcode). The CLT's Testing.framework is incomplete there (`_TestingInternals` missing) and XCTest is absent, so tests run through a micro-harness executable instead of `swift test`.

## Probe the API contract

```sh
./scripts/probe-usage.sh     # prints the live usage-endpoint response
```

Re-run if the app shows "Usage API response format changed", then update
`Sources/ClaudeMeterTestRunner/Fixtures/usage-response.json` and the decoder.

## Settings (gear icon in the dropdown)

- **Icon follows** — which limit drives the icon color (default: worst of all).
- **Warn / Critical thresholds** — orange and red trigger points.
- **Launch at login** — via `SMAppService` (default on).
- **Preview icon states** — force mono/orange/red/gray to eyeball them.

## Caveats

- The usage endpoint is **undocumented** and may change; failures show a gray icon, never stale-but-wrong colors.
- Keychain access goes through Apple-signed `/usr/bin/security` so the one-time "Always Allow" grant survives ad-hoc re-signing on every rebuild.
- Cost figures are **API-equivalent estimates** from a static price table (`Pricing.swift`) — subscription usage isn't actually billed per token.
- Launch-at-login registers whatever path the bundle ran from. If you move the app (e.g. to `/Applications`), launch it once from the new location to re-register.
- The app is **not sandboxed**, and can't be without dropping the Keychain shell-out and direct `~/.claude` reads. Reasoning in [`docs/adr/0001-no-app-sandbox.md`](docs/adr/0001-no-app-sandbox.md).
- Signing is **ad-hoc** — no Developer ID, so no notarization. Hardened Runtime is enabled anyway.

## Notice

The code in this repository is MIT licensed (see `LICENSE`).

**The MIT grant does not extend to Anthropic's trademarks.** `Sources/ClaudeMeter/Resources/claude-code-clawd.svg` depicts Clawd, the Claude Code mascot, and is Anthropic's property. It is included here for nominative use — identifying the service this tool reads — and is not mine to sublicense. If you fork this for anything beyond personal use, replace that asset with your own.
