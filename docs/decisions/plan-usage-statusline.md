# Plan usage from Claude Code's status line

Date: 2026-12-15, updated 2026-12-16. Status: **APPROVED (2026-12-16, Romain), as a hybrid with the Keychain path.** The SPEC §7.2 is updated. The spine is not edited by agents: Romain pastes the AD-9 amendment (see PROGRESS 2026-12-16) and the AD-23 text below.

Related: SPEC §7.2, AD-9, AD-16, AD-17, AD-22, AD-23, `Packages/Adapters/Claude/Sources/ClaudeAdapter/Usage/PLAN-ENDPOINT.md`.

## Problem

The two plan-limit sources for Claude today both need a credential:

- `plan_auth = token`: the user pastes a token, stored in the Keychain.
- `plan_auth = claude_code`: Vigie reads Claude Code's login from the Keychain after `Allow`, then calls the unofficial `/api/oauth/usage` endpoint.

The second one triggers macOS password prompts (Claude Code rewrites its item and drops Vigie's trust). Both sit in a terms grey area: Anthropic's legal-and-compliance page says developers may not collect, store or intermediate Claude.ai credentials.

## Decision (proposed)

Add a third source, `plan_auth = statusline`, that never touches a credential.

Claude Code runs the user's configured `statusLine` command and feeds it JSON on stdin (docs: <https://code.claude.com/docs/en/statusline>). For claude.ai Pro, Max and Ultra subscribers that JSON holds `rate_limits.five_hour.{used_percentage,resets_at}`, `rate_limits.seven_day.{used_percentage,resets_at}` and optionally `rate_limits.spend_limit.*` (`resets_at` is Unix epoch seconds). The field appears only after the first API response of a session. The command runs again on each new assistant message and when a window reaches `resets_at`.

Vigie ships the command: `vigie statusline`. It copies the `rate_limits` object (and nothing else) to a small file. The Claude adapter reads that file. No network, no Keychain, no token, no consent record.

```
Claude Code --stdin JSON--> vigie statusline --account <id> [--then "<original>"]
                                |-- writes <statusline dir>/<account>.json (0600, atomic)
                                `-- --then: runs the user's own command with the same stdin,
                                    relays its stdout and exit code
ClaudePlanUsageProvider (plan_auth = statusline) --reads--> that file --> UsageSnapshot
```

### The CLI (`vigie statusline`)

- `vigie statusline [--account <id>] [--then "<command>"]`. `--account` defaults to `default`.
- Reads stdin (at most 1 MiB), parses JSON, keeps only `rate_limits` and, inside it, only `five_hour`, `seven_day` (`used_percentage`, `resets_at`) and the scalar members of `spend_limit`. It drops everything else: no cwd, model, transcript path or session id.
- Writes `{"version":1,"account":"<id>","captured_at":<epoch seconds>,"rate_limits":{…}}` to `AppEnvironment.statusLineFileURL(account:)`: a temp file in the same folder, mode 0600, then `rename`. The folder is `<Application Support>/<app folder>/statusline/` (so `Vigie Dev` for the dev build, AD-17).
- No `rate_limits` (non-subscriber, or before the first response): writes nothing.
- `--then`: runs the command with `/bin/sh -c`, the same stdin bytes piped in, a 2 s timeout, and relays its stdout and exit code unchanged. A user's existing status line keeps working. A timeout or a command that cannot start gives an empty line and exit 0.
- Without `--then`: prints nothing.
- It never fails loudly: every error exits 0 with no output. It logs nothing about content. It imports Wire only (AD-1).

### The reader (`statusline` source)

- Maps `used_percentage` to `UsageWindow.used` (percent, `limit` nil, like the endpoint's `utilization`) and `resets_at` epoch seconds to a `Date`. The Keychain endpoint uses ISO-8601 strings; the two parsers stay separate.
- Window names: `five_hour` is `5h`, `seven_day` is `weekly`, as for the endpoint.
- **Rollover rule:** a window whose `resets_at` is in the past is dropped (the window rolled over, the old percent is wrong). Vigie shows unknown, never the old percent and never an invented 0%.
- **Freshness:** the snapshot carries `captured_at` as `fetchedAt`. A capture older than 15 minutes is returned with `isStale = true`, so the UI shows `STALE · HH:MM` with the capture time, the same label as the other sources.
- **No file, a malformed file, or a file of another version:** a `noData` state ("Waiting for Claude Code"), not an error alert.
- One file per Account (`<account id>.json`), never merged.
- Refresh: polled every 30 s by `agents.usage` through its scheduler, off the main actor. The 5-minute job of the other sources is unchanged.

### The installer

An explicit Settings action on Settings › Agents, `Install status line bridge` / `Remove status line bridge`. It is never automatic and not part of the hook install. It reuses the `IntegrationInstaller` diff and confirmation (AD-22): Vigie shows the diff, re-reads the target, backs it up, writes atomically.

- Target: each Account's `settings.json` (the Account's `CLAUDE_CONFIG_DIR`, as for hooks).
- No `statusLine`: adds `"statusLine": {"type": "command", "command": "<cli> statusline --account <id>"}`.
- A `statusLine` command exists: replaces only its `command` with `<cli> statusline --account <id> --then '<original>'`. The original is embedded, single-quoted, in the wrapper itself, so Remove decodes it and restores the exact original string. Other members of the `statusLine` object (`padding`, …) are kept as they are.
- Remove: restores the original command, or deletes the `statusLine` entry if Vigie added it.
- A `statusLine` entry that is not an object with a string `command` (or a settings file that is not valid JSON) is refused, nothing is written.
- Record: the installer's usual record, `[integrations."claude-statusline"]` in `local.toml`, separate from the hook record `[integrations."claude"]`.
- The wrapper is recognized by its exact prefix `<cli> statusline --account <id>`. Re-installing is a no-op.

Why the original lives in the wrapper and not only in `local.toml`: the record is per adapter (it names the first target), while the bridge is installed per Account. The settings file is the one place that is always next to the thing it describes, and it survives a `local.toml` reset.

## Hybrid with `claude_code` (approved 2026-12-16)

Romain: combine the current strategy with the status line source as much as possible. For people with sessions active, no Keychain read is needed. If the data is stale, users can force a refresh, which may prompt for Keychain access. The prompt never appears unannounced.

Source order for `plan_auth = claude_code`:

1. The status line capture, when the bridge is installed and the capture is 15 minutes old or less (same Account): used as is. No Keychain read, no network call, no consent needed.
2. Else a token already held in memory, not expired, consent granted: call the usage endpoint. No Keychain read.
3. Else (nothing held, expired, after a 401, after a relaunch): no background read. The last values stay, stale with their age (the capture time, or the last endpoint fetch), and a Refresh control shows.

The Keychain is read only on user action: Refresh (Usage tab plan card, Settings › Usage next to the plan toggle) and the consent flow. A short note, "May ask for Keychain access", shows next to Refresh before the read. A manual Refresh always tries, also during a back-off; single-flight keeps concurrent presses to one read. When stale and the bridge has never delivered a capture, the card adds: "Install the status line bridge in Settings › Agents to avoid Keychain prompts". No new `plan_auth` value, no new alert kind. A stale capture never replaces newer endpoint values. Implementation: `UsageFetchTrigger` (`background` / `user`) in AgentKit; `ClaudePlanUsageProvider`; the Refresh in `agents.usage` and the Usage tab card.

## Amendments (approved with the hybrid; spine text pasted by Romain)

### AD-23, Usage identity (add)

> A third plan source, `statusline`, carries no credential. The adapter reads a file that `vigie statusline` (the CLI, AD-1: Wire only) writes under `AppEnvironment.statusLineDirectory` (AD-17), one file per Account. It needs no consent record and no SecretStore entry (AD-9 does not apply: nothing secret is read or written). `agents.usage` polls it every 30 s. The status line bridge is installed only by an explicit user action through `IntegrationInstaller` (AD-22), with its own record `[integrations."<adapter id>-statusline"]`.

### SPEC §7.2 (add after the Claude sign-in bullet)

> - **Claude status line source** (`plan_auth = statusline`, per Account, per Mac): Vigie reads the rate limits Claude Code itself passes to its status line command. No Keychain, token or network is involved. The user installs the bridge from Settings › Agents (`Install status line bridge`, with a diff to confirm); an existing status line command keeps working, wrapped. Values exist only for claude.ai Pro, Max and Ultra subscribers, only after a session has answered once, and only while Claude Code runs. A window whose reset time has passed is shown as unknown. A value older than 15 minutes is shown with its age (`STALE · HH:MM`).

### SPEC §11 (`plan_auth` line)

> `plan_auth = "token"   # token | claude_code | statusline`

## Terms rationale

Anthropic's legal-and-compliance page says developers may not collect, store or intermediate Claude.ai credentials. `claude_code` reads Claude Code's stored login and sends it to an unofficial endpoint, which sits next to that line. `statusline` reads no credential at all: it uses a documented Claude Code extension point (`statusLine`) and the data Claude Code chooses to give it. Vigie sees percentages and reset times, and nothing it could use to act as the user.

## Limits

- Subscribers only (Pro, Max, Ultra). For API-key users `rate_limits` is absent and the source stays empty.
- Data only while a Claude Code session runs. After the last session ends, the file does not change; the value ages and turns `STALE`.
- A session must have had one API response before `rate_limits` appears.
- Claude Code accepts one `statusLine` command. If the user has one, the bridge wraps it (`--then`). A tool that rewrites `statusLine` later (another installer, a plugin) removes the bridge; the Settings status line then reads "not installed".
- The status line command runs on every assistant message: it must be fast. The CLI does one small atomic write; `--then` adds the user's own command time, capped at 2 s.
- The bridge can only be installed in `settings.json` files Vigie can write (user scope, per Account location). Project-scope `statusLine` overrides are not touched.

## Open ruling for Romain

Make `statusline` the recommended default for subscribers in a later release (onboarding offers it first, `token` and `claude_code` move behind `Advanced`). Not decided here. This change keeps the default exactly as it is today (`plan_auth = token`) and the source off until the user turns it on.
