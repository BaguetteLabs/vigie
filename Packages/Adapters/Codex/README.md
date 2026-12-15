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
hooks (stable since this version) that cover more; they are not used yet.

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
  Agents shows it (`AgentAdapter.limitations`). Native `PermissionRequest` hooks could show blocked; they are not
  used yet.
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
