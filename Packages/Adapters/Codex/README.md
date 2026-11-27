# CodexAdapter

Codex CLI agent adapter (SPEC §8.3, FR83, AD-23, Story 8.1). Depends on AgentKit only.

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
