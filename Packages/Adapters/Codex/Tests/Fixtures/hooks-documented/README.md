# Codex native hook payloads (documented, not live)

**Status: documented, NOT live-verified.** Every file here is written by hand from the Codex hooks documentation
(https://learn.chatgpt.com/docs/hooks). No hook was captured from a running Codex: the rules of this work forbid
running `codex`, and `~/.codex` is never read. All ids, paths and texts are invented. Only the key names and the
types come from the documentation.

What the documentation says, as used by the tests:

- Common stdin fields: `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `model`.
- `SessionStart`: `source` (`startup`, `resume`, `clear`, `compact`, `fork`).
- `UserPromptSubmit`: `turn_id`, `prompt`.
- `PreToolUse`, `PermissionRequest`, `PostToolUse`: `turn_id`, `tool_name`, `tool_input`; `PostToolUse` adds
  `tool_use_id` and `tool_response`.
- `Stop`: `turn_id`, `stop_hook_active`, `last_assistant_message`.
- `SessionEnd`: `reason`.
- `PermissionRequest` fires only when Codex is about to ask for approval. A hook that prints nothing lets the normal
  prompt continue; Vigie never prints a decision.

`future-event.json` is a documented event Vigie does not register (`PreCompact`): it must produce no event.

To turn these into recorded fixtures: install the Codex hooks from Settings > Agents, run `/hooks` in Codex and
trust them, then capture the stdin of one `vigie hook codex` call per event.
