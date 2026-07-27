# 1. ClaudeMeter is not sandboxed

Date: 2026-07-27

## Status

Accepted

## Context

The App Sandbox is Apple's headline security recommendation for macOS apps, and its absence is the first thing a reader auditing this repository will notice. It is missing on purpose.

ClaudeMeter's two data sources are both, structurally, things the sandbox exists to prevent:

1. **The Keychain read spawns a subprocess.** `KeychainTokenProvider.readToken()` (`Sources/ClaudeMeterCore/UsageAPI.swift`) executes `/usr/bin/security find-generic-password` rather than calling `SecItemCopyMatching`. A sandboxed process cannot spawn arbitrary executables, so this mechanism cannot survive sandboxing in any form.

2. **Transcript scanning reads outside the container.** `TranscriptScanner` enumerates `~/.claude/projects/**/*.jsonl` directly. Under the sandbox that path is unreachable without a user-selected folder grant plus a security-scoped bookmark persisted across launches.

The subprocess is not laziness. This machine has no Xcode and no Developer ID (`security find-identity -p codesigning` reports zero valid identities), so every build is ad-hoc signed. Ad-hoc signing changes the app's code identity on **every rebuild**, and macOS ties Keychain ACL grants to code identity — so a `SecItemCopyMatching` implementation would re-trigger the "ClaudeMeter wants to access your keychain" consent dialog after every single build. The Apple-signed `security` binary has a stable identity, so its "Always Allow" grant persists. The shell-out is what makes the app usable during development.

## Decision

Do not adopt the App Sandbox. Keep the `/usr/bin/security` shell-out and the direct `~/.claude` reads.

## Consequences

**Accepted costs.** The app runs with the full ambient authority of the user account. Nothing constrains it from reading files beyond `~/.claude` should a future change go wrong, and there is no container isolating its state. The app can never ship on the Mac App Store, which requires sandboxing.

**What limits the exposure instead.** The app was originally read-only by construction; since [ADR-0002](0002-account-switching-writes-credentials.md) it writes exactly two keychain namespaces (its own `ClaudeMeter-account-*` snapshots and the `Claude Code-credentials` slot when switching accounts) and still writes nothing else — no files, no `~/.claude` state — and never exercises the OAuth refresh token. The single `Process` invocation uses a fixed argument array with no shell interpretation, so there is no injection surface. Network egress is one hardcoded HTTPS constant. Hardened Runtime is enabled in `scripts/bundle.sh`, which brings library validation even under an ad-hoc signature.

**What would change this.** Acquiring a Developer ID removes the underlying driver: with a stable signing identity, the Keychain ACL grant survives rebuilds, `SecItemCopyMatching` becomes practical, and the only remaining sandbox obstacle is the `~/.claude` read — solvable with a one-time folder grant. If a Developer ID is ever obtained, revisit this decision rather than assuming it still holds.

## Alternatives considered

**Sandbox with `SecItemCopyMatching` and a folder grant.** Rejected for now. It is the correct end state but costs a rewrite of two documented mechanics, and without a Developer ID it reintroduces a Keychain consent prompt on every rebuild — enough friction to make the development loop painful for a personal tool.

**A separate non-sandboxed XPC helper for the Keychain read.** Rejected as disproportionate. It adds a second signed component and an IPC boundary to a single-user menu bar utility, and the helper would still hold the same authority.
