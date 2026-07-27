# Data contracts

ClaudeMeter depends on four external shapes it does not own. All four are **undocumented or internal to Claude Code** and can change without notice, so each is decoded defensively and each has a re-verification command. When something breaks, start here.

For how these feed the app, see [`architecture.md`](architecture.md).

---

## 1. Usage endpoint

The official plan-limit percentages — the same data Claude Code's `/usage` command shows.

```
GET https://api.anthropic.com/api/oauth/usage
Authorization: Bearer <access token from Keychain>
anthropic-beta: oauth-2025-04-20
Content-Type: application/json
```

Consumed by `UsageFetcher.request(token:)` and `UsageDecoding.snapshot(fromJSON:)` in `Sources/ClaudeMeterCore/UsageAPI.swift`. Status handling: `200` → decode; `401`/`403` → `unauthorized` (re-read token once, then surface "use Claude Code once to refresh"); anything else → `http(code)`.

### Response shape

The decoder reads **two representations** and prefers the modern one. A captured sample lives at `Sources/ClaudeMeterTestRunner/Fixtures/usage-response.json`.

**Modern — `limits[]` array (preferred).** Each entry:

```json
{
  "kind": "session",          // or "weekly_all", "weekly_scoped", future values
  "percent": 29,              // 0–100 utilization
  "resets_at": "2026-07-19T11:39:59.632993+00:00",
  "scope": {                  // present on weekly_scoped; null otherwise
    "model": { "display_name": "Fable" }
  }
}
```

`UsageDecoding` keeps only entries with both `kind` and `percent`; the rest are dropped. `scope.model.display_name` becomes `LimitStatus.scopeModel` and distinguishes per-model weekly caps (id `weekly_scoped:Fable`). Other fields in the payload (`group`, `severity`, `is_active`, `extra_usage`, `spend`, and various null-valued keys) are ignored.

**Legacy — flat blocks (fallback).** Used only when `limits[]` is absent or empty:

```json
"five_hour":       { "utilization": 29.0, "resets_at": "…" },
"seven_day":       { "utilization": 3.0,  "resets_at": "…" },
"seven_day_opus":  null,
"seven_day_sonnet": null
```

Mapped to synthetic kinds `session` / `weekly_all` / `seven_day_opus` / `seven_day_sonnet`; blocks with no `utilization` are skipped.

`LimitStatus.displayName` turns these kinds into UI labels (`Session (5h)`, `Weekly (all models)`, `Weekly (Fable)`, `Weekly (Opus)`, …), falling back to a prettified kind for anything unrecognized — so a new limit kind still renders, just with a generic name.

### Date quirk

`resets_at` carries **6 fractional-second digits** (`…59.632993+00:00`), which some `ISO8601DateFormatter` configurations reject. `UsageDecoding.parseISO8601` tries fractional first, then plain, then strips the fraction with a regex as a last resort. A limit whose date won't parse still shows — just without a reset time.

### Re-verify

```sh
./scripts/probe-usage.sh          # prints the live JSON with your real token
```

If the app shows **"Usage API response format changed — re-run scripts/probe-usage.sh"**, the shape drifted. Fix flow: run the probe, update the fixture at `Sources/ClaudeMeterTestRunner/Fixtures/usage-response.json`, adjust `UsageDecoding.Response` / the decode logic, and re-run `./scripts/test.sh`.

---

## 2. Keychain credential

The OAuth token Claude Code stores after login.

- **Item:** login-keychain generic password, service name **`Claude Code-credentials`**.
- **Payload:** JSON — `claudeAiOauth.accessToken` (string) and `claudeAiOauth.expiresAt` (milliseconds since epoch, optional).

Consumed by `KeychainTokenProvider.readToken()`. `expiresAt` is converted to a `Date` and used to pre-emptively re-read the token before issuing a request.

**Since the multi-account feature this item is also *written*** — an account switch replaces its payload with a stored snapshot via `security -i` + `add-generic-password -U` (`KeychainStore.writePassword`), and per-account snapshots of the whole blob live under `ClaudeMeter-account-<accountUuid>`. The blob stays opaque either way: it is copied, never parsed beyond what `readToken()` already did. See `docs/adr/0002-account-switching-writes-credentials.md`.

### Why it's read via the `security` CLI

`readToken()` shells out to `/usr/bin/security find-generic-password -s "Claude Code-credentials" -w` rather than calling `SecItemCopyMatching`. **Do not "modernize" this to the Security framework API.** The app is ad-hoc code-signed and re-signed on every `bundle.sh` run, which changes its code identity — with the framework API, macOS treats each rebuild as a new app and re-prompts for Keychain access. The Apple-signed `security` binary already holds the user's "Always Allow" grant, so shelling out to it is prompt-free across rebuilds.

### Re-verify

```sh
security find-generic-password -s "Claude Code-credentials" -w
```

Prints the credential JSON if present. **"Can't read Claude Code credentials — is Claude Code signed in?"** in the app means this item is missing or access was denied (log into Claude Code, or grant access). A `null`/renamed structure surfaces as "Unrecognized credential format" — check whether `claudeAiOauth.accessToken` still exists.

---

## 3. JSONL transcripts

Claude Code's local session logs, used for the per-model token/cost breakdown *and* the poll-cadence activity signal.

- **Location:** `~/.claude/projects/<project-slug>/*.jsonl` (recursively; one JSON object per line).
- **Read by:** `TranscriptScanner.parse(fileAt:since:)` and `TranscriptActivity.lastActivity()` in `Sources/ClaudeMeterCore/TranscriptScanner.swift`.

### Fields consumed (assistant lines only)

```jsonc
{
  "type": "assistant",              // only these lines are counted
  "isApiErrorMessage": false,       // true → skipped
  "timestamp": "2026-07-19T…",      // must parse and be ≥ start of today
  "uuid": "…",                      // fallback dedup key if message.id absent
  "message": {
    "id": "msg_…",                  // dedup key (see below)
    "model": "claude-fable-5",      // "<synthetic>" / any "<…>" → skipped
    "usage": {
      "input_tokens": 10,
      "output_tokens": 200,
      "cache_read_input_tokens": 1000,
      // preferred detailed form:
      "cache_creation": {
        "ephemeral_5m_input_tokens": 2000,
        "ephemeral_1h_input_tokens": 3000
      },
      // fallback flat form (used only if cache_creation absent):
      "cache_creation_input_tokens": 2000
    }
  }
}
```

Behavior that matters:

- **Only today.** Files are skipped unless their mtime is ≥ start of day; individual lines are skipped unless their `timestamp` parses and is ≥ start of day.
- **Streaming dedup.** A single assistant message appears on multiple lines during streaming, each with *cumulative* usage. The scanner keys by `message.id` (falling back to `uuid`) and keeps the **last** occurrence, so tokens aren't double-counted. Lines with neither id are summed as-is.
- **Cache buckets.** The detailed `cache_creation.ephemeral_5m/1h_input_tokens` split is preferred; the flat `cache_creation_input_tokens` is treated as 5-minute writes. This split matters because 1-hour cache writes are priced 2× vs 1.25× (see `Pricing.swift`).
- **Skips:** `isApiErrorMessage: true`, models beginning `<` (e.g. `<synthetic>`), and any malformed/non-JSON line (silently ignored).
- **Per-file cache.** `TranscriptScanner` caches each file's parsed result keyed by `(mtime, size)`, so unchanged files aren't re-parsed on the next poll.

### Cost is an estimate

Token counts here are real, but the dollar figures are **API-equivalent estimates** (`Pricing.swift`) — subscription usage isn't billed per token. The UI labels them "est." accordingly; keep that labeling if you touch the today block.

### Re-verify

```sh
ls -t ~/.claude/projects/*/*.jsonl | head -1        # find the newest transcript
# then inspect a line's message.usage shape, e.g. with:
tail -1 "$(ls -t ~/.claude/projects/*/*.jsonl | head -1)" | python3 -m json.tool
```

If today's numbers look wrong, confirm the `usage` sub-shape above still holds (Claude Code has changed these keys before) and check the `ScannerAndPricingTests` fixtures in `Sources/ClaudeMeterTestRunner/`.

---

## 4. `~/.claude.json` — account identity

Claude Code's main config file; ClaudeMeter reads exactly one key from it.

- **Location:** `~/.claude.json` (large — project histories live in it too).
- **Field consumed:** `oauthAccount` → `accountUuid`, `emailAddress`, `displayName?`, `organizationName?`.
- **Read by:** `ClaudeConfigReader.currentIdentity()` in `Sources/ClaudeMeterCore/Accounts.swift`, once per poll, to auto-register accounts and mark which one is active.
- **Never written.** Claude Code rewrites this file frequently; a concurrent write from ClaudeMeter could lose its state (see `docs/adr/0002`). Consequence: after a ClaudeMeter account switch this identity is **stale** until the user's next `/login` — which is why capture attribution goes through `SwitchOverride` (Core, `Accounts.swift`) instead of trusting this field unconditionally.

### Re-verify

```sh
python3 -c "import json; print(json.load(open('$HOME/.claude.json'))['oauthAccount'])"
```

If `oauthAccount` is missing or renamed, auto-capture silently stops registering accounts (the roster freezes but nothing breaks); update `AccountIdentity`/`ClaudeConfigReader` and the `claude-config.json` fixture together.
