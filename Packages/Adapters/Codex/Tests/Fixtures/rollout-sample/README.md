# Codex rollout samples (Story 8.2)

**Version label: `0.173.0-alpha.4.1 (schema sample, synthetic)`.** This is the `cli_version` written inside the
rollout files that the key-name study of 2026-12-15 looked at. It is not the version the support matrix gates on
(`0.167.0`). Whether the `0.167.0` rollout has the same shape is **unverified**.

Every file here is synthetic. Only the key names and the record `type` names come from the study (top-level keys
`ordinal`, `payload`, `timestamp`, `type`; `session_meta`, `turn_context`, `event_msg`, `response_item`, ...). The
ids, folders, model names and text are invented. No real rollout was copied, no real id, path or message text is
here. Do not replace these with real session files.

| File | What it covers |
| --- | --- |
| `normal-turn.jsonl` | session_meta, turn_context, task_started, response_items, token_count, task_complete |
| `two-turns.jsonl` | one session with two turns |
| `resumed.jsonl` | a second `session_meta` with the same session id and `source: "resume"`, then a new turn |
| `unknown-types.jsonl` | unknown top-level types, unknown `event_msg` and `response_item` types, JSON lines that are not objects |
| `truncated-last-line.jsonl` | the last line is cut and has no newline (Codex is still writing it) |
| `malformed-line.jsonl` | lines that are not valid JSON between valid lines |
| `empty.jsonl` | zero bytes |

The very long line is not stored: the tests build a line above the 1 MiB bound in memory.
