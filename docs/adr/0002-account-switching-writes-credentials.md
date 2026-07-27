# 2. Account switching writes credential state

Date: 2026-07-27

## Status

Accepted. Amends the "read-only by construction" claim in ADR-0001 and `plan.md`.

## Context

ClaudeMeter was built strictly read-only: it never wrote to Claude Code's state, and that property carried real weight — ADR-0001 leans on it as the mitigation for not sandboxing.

The multi-account feature breaks that on purpose. Claude Code has no native multi-account support, and macOS gives it exactly one credential slot: the keychain item `service="Claude Code-credentials"`. `/login` overwrites it. So there is no way to switch accounts quickly except to save each account's credential blob while it is logged in and write the chosen one back into that slot later. Passive alternatives were considered and rejected: "monitor both accounts live" is impossible without exercising refresh tokens (the other account's access token dies within hours), and "follow whatever `/login` did" switches nothing.

## Decision

ClaudeMeter becomes an active switcher, with the write surface kept as small as it can be stated:

**Exactly two keychain namespaces are written, and nothing else.**
1. `ClaudeMeter-account-<accountUuid>` — one item per known account, holding a *credential snapshot*: the entire raw `Claude Code-credentials` blob as opaque bytes.
2. `Claude Code-credentials` — the switch target. Writing it is the whole feature.

Constraints that hold the line:
- **Snapshots are opaque.** The blob is never parsed; account identity comes from `~/.claude.json`'s `oauthAccount`, not from the credential JSON. Refresh tokens are carried but never exercised — switching puts bytes where Claude Code looks and lets Claude Code do its own refreshing.
- **`~/.claude.json` is never written.** Claude Code rewrites that file frequently and it holds project state far beyond identity; a last-writer-wins race could destroy data. *Amended 2026-07-27:* the staleness this causes is **not** cosmetic — ClaudeMeter's own capture loop attributes the slot blob using that identity, and trusting it blindly after a switch flipped the active account straight back and briefly wrote the new account's credentials into the old account's snapshot. The fix is a persisted `SwitchOverride` (switched-to uuid, the stale config uuid, and a SHA-256 of the written blob — never the blob itself): capture trusts the override while the config uuid is unchanged and the slot hash matches what we wrote; a config change (user `/login`) hands attribution back to the config; a hash change with the config unchanged means a running claude session restored its own credentials — the override is dropped and the UI says the switch was reverted.
- **Freshness is the safety mechanism.** Every poll re-snapshots the active account, so the stored blob always carries the newest rotated tokens. A switch additionally re-snapshots the outgoing account immediately before writing the target, closing the last gap.
- **Secrets never appear in process arguments.** Reads return the secret on stdout; writes go through `security -i` (interactive mode) with the command — including the hex-encoded secret via `-X` — piped over stdin, invisible to `ps`. Every write is read back and byte-compared.
- **Switching with live sessions warns, not blocks.** A running `claude` process can refresh its token mid-swap and clobber the slot; the confirm dialog makes that visible. The failure mode is self-healing: the next auto-capture re-registers whatever reality the keychain holds.

## Consequences

ClaudeMeter now holds a copy of every known account's credentials (in the login keychain, encrypted at rest, one item per account, deleted when the account is removed from the roster). A stored snapshot can go stale if its refresh token is rotated elsewhere; the remedy is Claude Code's own `/login`, never a refresh by ClaudeMeter, and the post-switch 401 message says exactly that.

`ps`-visible metadata is limited to service names and account UUIDs.

## Empirical status

Verified live: `security -i` honors quoted service names, `-X` hex round-trips exactly (including 2 KB payloads; the real blob is ~510 bytes), failing interactive commands return nonzero (44 = not found), `-U` replaces the payload in place, and auto-capture produced a byte-identical snapshot on first launch.

Resolved 2026-07-27 with a second account: `-U` against the item Claude Code created succeeded without any prompt (the switch write verified; the initial "nothing happens" symptom was the attribution bug above, not an ACL refusal). Still open: longer-term confirmation that Claude Code retains silent read access across many switch cycles; `security set-generic-password-partition-list` remains the escape hatch if a prompt ever appears.
