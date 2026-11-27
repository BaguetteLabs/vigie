# Codex CLI 0.167.0 fixtures (Story 8.1)

**Status: documented, NOT live-verified.** No `notify` payload was captured from a running Codex: the sandbox rules
for this story forbid running `codex` with a prompt, and Romain's real sessions are not read. Every fixture below is
written by hand from the sources named here. The values (ids, paths, text) are invented; only the keys and the
types come from the sources. The live check that would confirm them is at the end of this file.

Installed CLI when the research ran (2026-11-27): `codex --version` → `codex-cli 0.167.0`.

## Sources

- Config reference, `notify`: https://developers.openai.com/codex/config-advanced (redirects to
  https://learn.chatgpt.com/docs/config-file/config-advanced). `notify = ["python3", "/path/to/notify.py"]`;
  "The script receives a single JSON argument"; common fields `type` (currently `agent-turn-complete`),
  `thread-id`, `turn-id`, `cwd`, `input-messages`, `last-assistant-message`. Only `agent-turn-complete` is
  supported.
- Source of the payload, `codex-rs/hooks/src/legacy_notify.rs` (https://github.com/openai/codex): enum
  `UserNotification`, `#[serde(tag = "type", rename_all = "kebab-case")]`, variant `AgentTurnComplete { thread_id,
  turn_id, cwd, client: Option<String> (omitted when None), input_messages: Vec<String>, last_assistant_message:
  Option<String> (null when None) }`. The JSON string is appended as the last argv entry of the program; the child
  runs with stdin, stdout and stderr null and Codex does not wait for it.
- Native hooks: https://learn.chatgpt.com/docs/hooks and `codex features list` (`hooks  stable  true` on 0.167.0).

## Files

| File | Shape | Source |
| --- | --- | --- |
| `agent-turn-complete.json` | full payload, `client` present | legacy_notify.rs + config reference |
| `agent-turn-complete.no-client.json` | `client` omitted, `last-assistant-message` null, empty `input-messages` | legacy_notify.rs serde attributes |
| `future-event.json` | a `type` the adapter does not know | synthetic: `notify` documents only `agent-turn-complete` |

## SPEC §14.4: what Codex lets Vigie observe

| Question | Answer for 0.167.0 | Evidence |
| --- | --- | --- |
| Are there native hooks? | **Yes.** A stable `hooks` feature (`codex features list`: `hooks stable true`) loads lifecycle hooks from `hooks.json` or `[hooks]` in `config.toml`. 14 events, JSON on stdin with `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `model`. Non-managed hooks must be reviewed and trusted in the CLI (`/hooks`) before they run. | docs + `codex features list` |
| Is an approval request observable? | Not through `notify`. Through native hooks: `PermissionRequest` (`turn_id`, `tool_name`, `tool_input`). | hooks docs |
| Is an error observable? | Not through `notify`. Native hooks have no error event; `PostModelRequest` carries `status` and `error`, and the rollout has an `error` event. | hooks docs, protocol.rs |
| Which `notify` events exist? | `agent-turn-complete` only: a turn ended. It maps to `turn.end`. | config reference |
| Does `notify` say a session started, a prompt was sent, a tool ran? | No. | config reference |

Consequence for this story: the `notify` tier gives `turn.end` only. Story 8.1 is scoped to `notify` (epics.md);
the native hooks (a tier that would give `session.start`, `prompt.submit`, `tool.*`, `needs.input` through
`PermissionRequest`, `session.end`) are a decision for Stories 8.2/8.4 or a new story, and need their own fixtures.

## Session log (rollout) samples: NOT recorded

The story asks for session log samples. None is written here, on purpose: the rollout line envelope and the
`session_meta` shape were not confirmed from a source (the part of `protocol.rs` that defines `RolloutLine`,
`RolloutItem` and `SessionMeta` was not reached). What is known, from `protocol.rs` `EventMsg` (tag `type`,
snake_case): `task_started` (alias `turn_started`), `task_complete` (alias `turn_complete`), `user_message`,
`agent_message`, `token_count` (`info.total_token_usage` / `info.last_token_usage` with `input_tokens`,
`cached_input_tokens`, `output_tokens`, `reasoning_output_tokens`, `total_tokens`; `rate_limits` with `primary`
and `secondary` windows), `exec_approval_request`, `turn_aborted`, `error` (`message`). Rollouts live under
`~/.codex/sessions/`. Story 8.2 needs real samples.

## Live check Romain can do (about 2 minutes, then I can turn the documented fixtures into recorded ones)

1. Make a temp script: `printf '#!/bin/sh\nprintf "%s\\n" "$@" > /tmp/codex-notify-sample.json\n' > /tmp/notify.sh && chmod +x /tmp/notify.sh`.
2. Run one short throwaway turn with the override, so `~/.codex/config.toml` stays untouched:
   `codex -c 'notify=["/tmp/notify.sh"]' exec "say hi in one word"` (one real request on his account).
3. Send `/tmp/codex-notify-sample.json` (it holds only the notify payload; check it for private text first).
4. For Story 8.2: copy one small rollout file from `~/.codex/sessions/` of that same throwaway run.
