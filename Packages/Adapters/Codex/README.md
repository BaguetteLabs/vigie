# CodexAdapter

Codex CLI agent adapter (SPEC §8.3, FR83, AD-23, Stories 8.1 and 8.2). Depends on AgentKit only.

## Version gate

`CodexAdapter.supportMatrix` is the single table of supported versions: `0.167.0 ... 0.167.0` (the version with
fixtures in `Tests/Fixtures/0.167.0/`), a higher patch of `0.167` is `assumed`, anything else is `unsupported` (no
events; `agents.sessions` raises "Codex adapter: CLI version X unsupported"). `codex --version` prints
`codex-cli 0.167.0`.

## Integration

Codex runs one `notify` program with the event as the last JSON argument (not on stdin). `integrationPlan` /
`removalPlan` return a `ConfigDiff` for `~/.codex/config.toml`, written only by `IntegrationInstaller` (AD-22):

- no `notify`: add `notify = ["<cli>", "hook", "codex"]` as a top-level key;
- another program holds `notify` (A71): `CodexAdapterError.notifyConflict`, nothing changes. With the setting
  `notify_conflict = "run_both"` the plan moves it into `notify = ["<cli>", "hook", "codex", "--chain", <original argv>…]`;
  `vigie hook codex --chain …` runs the original first with the same arguments, then reports (`HookArguments`);
- Disconnect deletes the managed line, or puts the wrapper's original argv back exactly (it is read from the wrapper
  entry itself).

`TOMLTopLevel` reads only the top-level keys (stops at the first table) and throws on anything it cannot read, so a
file it does not understand is never rewritten.

## Events

`notify` has one event, `agent-turn-complete` → `turn.end`. There is no start, prompt, tool, blocked or error event
in it. See `Tests/Fixtures/0.167.0/NOTES.md` for what is documented and what is live-verified. Codex also has native
hooks (stable since this version) that cover more: see "Native hooks" below.

## Transcript path (Story 8.2)

Codex writes one rollout file per session: `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`
(`CodexAdapter.sessionsURL(home:)`; `CODEX_HOME` is not honored yet). Each line is JSON with `ordinal`, `payload`,
`timestamp`, `type`.

- `CodexRolloutDecoder` (pure value) maps one file's lines to events, and the `SessionStore` decides the status
  (AD-5): `session_meta` -> `session.start` (session id, `cwd`; a repeated `session_meta` with the same id, as in a
  resumed file, is not a new session), `event_msg` `task_started` -> `prompt.submit`, `task_complete` -> `turn.end`,
  `turn_context` updates `cwd` and `model` only. Unknown records are ignored and counted. A line that is not JSON
  or is over 1 MiB is skipped and counted. It never throws and never keeps text.
- `CodexRolloutTailer` (actor, off the main actor) follows the files through the `RolloutFileSystem` seam
  (`DiskRolloutFileSystem` on disk): regular files modified in the last 24 hours, newest 8 read, symbolic links
  ignored. A file that existed before the first poll is not replayed (only its first line is read, to learn the
  session); a file that appears later is read from its first byte. An incomplete last line waits for its newline; a
  file that gets smaller is read again from byte 0; deleted files are forgotten. `nextPollDelay` is 2 s while a turn
  is open, 10 s otherwise; `events()` is the polling loop. `rollouts` gives each file's session id and `cwd` (the
  module turns it into the project name with `ProjectFolder`).
- **What a rollout cannot show:** a pending approval and an error. No `needs.input` and no `session.error` is
  produced, so a Codex session is never blocked or failed. `CodexAdapter.limitations` says so, and Settings >
  Agents shows it (`AgentAdapter.limitations`). With Vigie's native hooks installed, `PermissionRequest` shows blocked (approval prompts only): see "Native hooks".
- Tool calls (`custom_tool_call`) are not mapped: their keys are not verified.
- **Wiring:** `CodexAdapter.transcriptWatcher` (`CodexTranscriptWatcher`, capability `transcriptWatch`) starts one
  `CodexRolloutTailer` on `~/.codex/sessions`. `agents.sessions` runs it only while Codex is in the `adapters`
  setting (connected) and its CLI version lets events through (AD-23); the events go to the same reducer as the
  `notify` events (AD-5). The module drops any `needs.input` or `session.error` from a transcript source.
- **One row per run:** the `notify` `thread-id` may differ from the rollout `session_id`. A `notify` event whose
  id no rollout session reported joins the rollout session with the same `cwd` and the most recent activity (at
  most 30 min before the event); the match is remembered. With no match (no `cwd`, other folder, too old, or the
  rollout not seen) it makes its own session, as before. A rollout that Vigie only learns after its `notify`
  event, with another id, gives a second row: the rule does not merge in that direction.
- **Fixtures:** `Tests/Fixtures/rollout-sample/` is synthetic, labeled `0.173.0-alpha.4.1 (schema sample, synthetic)`.
  The `0.167.0` rollout shape is unverified (the files that gave the key names were written by `0.173.0-alpha.4.1`).

## Native hooks (Story 8.2 extension)

**Documented, NOT live-verified** (fixtures: `Tests/Fixtures/hooks-documented/`, README there). Codex hooks are on by
default (`[features] hooks = false` turns them off).

- **Events:** `normalize` tells a hook payload (stdin JSON with `hook_event_name`) from a `notify` one (argument, `type`).
  `SessionStart` -> `session.start`, `UserPromptSubmit` -> `prompt.submit`, `PreToolUse` / `PostToolUse` -> `tool.start` /
  `tool.end` (`tool_name` only), `PermissionRequest` -> `needs.input` (blocked, approval prompts only: it fires when
  Codex is about to ask), `Stop` -> `turn.end`, `SessionEnd` -> `session.end`. Prompt text, `tool_input`,
  `tool_response` and `last_assistant_message` are never read; `transcript_path` is not kept (no event field, the
  tailer finds the files itself). Unknown events and fields, bad JSON, ids over 256 bytes: ignored.
- **CLI:** `vigie hook codex` reads the hook JSON from stdin (the existing `HookArguments.nativeInput` rule: stdin
  when it has content, else the `notify` argument), prints nothing and exits 0, so Codex never sees a decision.
- **Install plan** (`CodexHooksPlan`, AD-22 ConfigDiff, consent, backup): the command is `<symlink> hook codex`, one
  entry per event of `CodexAdapter.hookEvents`. Target: `~/.codex/hooks.json` (created when absent), or
  `[[hooks.<Event>]]` + `[[hooks.<Event>.hooks]]` tables appended to `config.toml` when it already defines hooks there
  (`[hooks.state…]` trust tables do not count). Never both: hooks in both files, an inline `[hooks]` table with keys,
  a plain `[hooks.<Event>]` table, `hooks.X = …` keys, invalid JSON or an unreadable `config.toml` are refused and
  nothing is changed. When the hooks go into `config.toml`, the `notify` edit and the hooks edit are one diff.
  Uninstall removes only entries with Vigie's exact command (and the group each leaves empty); other hooks and keys stay.
  Idempotent. `CODEX_HOME` is not honored yet (like `config.toml`).
- **`notify` stays**, and a foreign `notify` (another program, `ask` policy) no longer blocks the install: hooks need no
  `notify`, so that edit is skipped and the hooks go in. `run_both` still wraps it.
- **Trust:** Codex skips hooks it was not told to trust until the user reviews them with `/hooks`; the trust is tied
  to a hash, so a changed hook is skipped again. Vigie cannot clear this. `AgentAdapter.integrationNotes` carries the
  sentence "Codex asks you to review new hooks with /hooks before they run." (Settings row and install result).
- **Source priority per session:** hooks, then the rollout files, then `notify` (`TranscriptSources.swift`). A native
  hook event keeps its own session id (assumed equal to the rollout `session_id`, not verified) and is never tied to a
  transcript session by folder; the `cwd` rule stays as the safety net for `notify` only. After a native `turn.end`, a
  `turn.end` from `notify` or the transcript for the same session within 30 s is dropped (one "turn done" peek); native
  work on the session lifts the rule. A hook session whose id differs from the rollout's would show twice (the folder
  rule does not merge in that direction).
- **Limitations text:** with a Vigie hook found in `hooks.json` or `config.toml`, `limitations` says blocked is shown
  for approval prompts only; otherwise the earlier lines.

## Usage (Story 8.3)

No credential, no consent, no network (AD-16): Vigie reads Codex's own rollout files through the `RolloutFileSystem`
seam, off the main actor.

- `CodexRateLimitDecoder` (pure) reads the `token_count` records: `info.total_token_usage` (token totals) and
  `rate_limits` (`plan_type` and the windows). A window is `used_percent` (clamped to 0...100), `window_minutes` and
  `resets_at` (Unix seconds). Windows are keyed by `window_minutes`, never by `primary` or `secondary`: 300 is `5h`,
  10080 is `weekly`, 1440 is `daily`, any other length is named by its length (`720 h`, `90 min`). A null window,
  or one without a length or percent, is skipped. A window whose `resets_at` has passed is dropped: unknown, never
  the old percent.
- `CodexUsageProvider` (`usage_providers` entry `plan`, off by default like Claude's) reads the tail (512 KiB) of the
  newest 6 rollout files modified in the last 8 days, takes the newest snapshot, and returns the existing
  `UsageSnapshot`. `isStale` when the snapshot is over 15 minutes old or has no window left (no window: no ring,
  A18). No rollout or no `token_count`: `PlanUsageError.noData` (Settings says it waits). `usesLocalSource` is true, so
  `agents.usage` calls it every 30 s; a call that finds the same files (path, size, date) answers from its cache
  without reading them, so an idle Codex costs one directory listing per 30 s.
- `CodexLogReader` (`usage_providers` entry `local`, on by default like Claude's) gives the 7-day history one
  `UsageRecord` per `token_count` with `last_token_usage`: `cached_input_tokens` is treated as part of
  `input_tokens` (cache read; input is the rest), `cache_write_input_tokens` likewise (cache creation),
  `reasoning_output_tokens` as part of `output_tokens`. Message id `t<total_tokens>`. Session, folder and model come
  from `session_meta` and `turn_context`.
- **Cost:** the price table has no Codex model (`prices.json` section `codex` is empty), so Codex records are
  unpriced and the cost shows with `≈`. Vigie does not invent prices: adding them is Romain's decision.
- **Windows of other lengths** (for example 43200 minutes) are in the snapshot, but the dial and bars of the Usage
  tab only know `5h`, `weekly` and `daily` (`QuotaWindowKind`), so they are not drawn yet.
- **Not done:** several Codex Accounts (the sessions path ignores `CODEX_HOME`); the `0.167.0` shape and real
  `rate_limits` on a real plan are unverified.
