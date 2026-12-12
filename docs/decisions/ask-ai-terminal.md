# Decision: which terminal Ask AI opens, and window or tab

- **Date:** 2026-12-11
- **Trigger:** live, 2026-12-04: "Ask AI about a file" opened Terminal.app, but the user works in Warp.
- **Builds on:** `docs/decisions/ask-ai-launch.md` (how the command is built per agent and per terminal).

## Cause

`AskAI.askAI` chose `terminals.anyAdapter(for: preferredTerminal)`. `preferredTerminal` read the local `terminal`
setting, whose default was `terminal` (Terminal.app). Nothing sent the user to that setting (it had no custom
control), so every user who never edited `local.toml` got Terminal.app. Ghostty had no `openTab` at all: it fell to
the copied command.

## Settings

| Key | Scope | Values | Default |
|---|---|---|---|
| `terminal` (reused, SPEC §11 `[modules."agents.sessions".local]`) | local | `auto`, `terminal`, `warp`, `ghostty`, `iterm` | `auto` (was `terminal`) |
| `ask_open_in` (new, next to `ask_cwd`) | synced | `tab`, `window` | `tab` |

The existing local `terminal` key is reused instead of a new `ask_ai.terminal`: it is the SPEC key, it is machine
specific (an app installed on one Mac), and the Settings picker writes it. It still serves the old purpose (the
adapter for a session whose env names no terminal): `auto` keeps Terminal.app there, so focus behavior does not
change. `ask_open_in` follows the flat `ask_*` naming of `ask_cwd`. Default `tab` because SPEC §7.1 says Ask AI
"opens a new terminal tab". An old config without either key loads and gets `auto` and `tab`.

## Resolution (`AgentsSessionsModule.resolveAskTerminal`)

1. Explicit id, registered and installed: that terminal.
2. Explicit id not installed or unknown: fall back to `auto` **and** post a `setup.problem` through `Notifier`
   (`Ask AI: <terminal> is not installed`, opens Settings › Shelf; deduped, resolved by the next clean drop).
3. `auto`: the terminal of the most recently active session (`lastEventAt`) when it is installed, else the first
   installed of Warp, Ghostty, iTerm2, Terminal.app, else Terminal.app, else the generic fallback adapter.

The SPEC lists `terminal | warp | ghostty | iterm`, which is a list of values, not a preference order. Following it
literally would always pick Terminal.app, which ships with macOS, so `auto` puts the terminals a user installs on
purpose first. "Installed" is a Launch Services lookup of the adapter's bundle ids (`InstalledAppChecking`).

## What each terminal can do

| Terminal | New window | New tab | Runs the command | Types text without Return | Mechanism |
|---|---|---|---|---|---|
| Terminal.app | yes | no | yes | no | AppleScript `do script`. Its dictionary has no new-tab command; a tab needs System Events keystrokes (Accessibility), which the spec forbids. Always a window. |
| iTerm2 | yes | yes | yes | yes | AppleScript: `create window with default profile`, or `tell current window to create tab with default profile`; `write text`. |
| Ghostty 1.3 | yes | yes | yes | no | AppleScript `set cfg to new surface configuration from {initial working directory:…, initial input:… & return}`, then `new window with configuration cfg` or `new tab in front window with configuration cfg` (checked against `sdef /Applications/Ghostty.app` on 2026-12-12; `new tab` takes its window in the `in` parameter). The command is typed as `initial input` with Return, so the user's login shell (PATH, aliases) runs it and the tab stays open after the agent exits. |
| Warp | yes | yes | **no** | no | No AppleScript. URI `warp://action/new_window?path=<cwd>` or `new_tab?path=<cwd>` opens at the folder only. Vigie opens it, brings Warp forward, copies the full command line (`cd '<dir>' && '<agent>' '<prompt>'`) to the clipboard and shows the drop readout `COMMAND COPIED` (2 s, easy to miss once Warp is in front) and an info peek "Command copied / Paste it in Warp (Cmd+V)" (kind `setup.problem`, severity `info`, never the command text); the user pastes with ⌘V and presses Return. |
| Generic fallback | no | no | no | no | Activates a running known terminal, copies the command. |

`TerminalAdapter.supportsNewTab` is the capability. The module passes `.window` to a terminal that does not declare
it, so a stored `tab` is ignored there, and Settings hides "Open in" for it. Settings shows "Open in" only when the
selected terminal (or the one `auto` resolves to) supports tabs.

Warp: only Warp's own URI scheme and the strings in its binary were checked (see `ask-ai-launch.md`); its docs were
not re-read for this change. If Warp later documents a command parameter, only `WarpAdapter.open` changes.

## Settings location (2026-12-12)

The Ask AI rows (`terminal` picker, `ask_open_in`, `ask_default_agent`, `ask_cwd`, `ask_alt_cwd`) show in the Shelf
pane (Settings › Shelf), not Agents: Ask AI is a zone of the drop display. Config keys, scopes and the owner module
(`agents.sessions`) did not change, so there is no migration. Mechanism: `SettingDescriptor.settingsPane` (the pane
that shows the setting) and `NotchModule.settingsView(hostedIn:)` (custom controls for another module's pane);
`SettingsController.moduleRows` and `hostedSettingsViews` compose them, so no module imports another.
The setup problems for a missing agent or terminal open the Shelf pane.

## Failed launches (2026-12-12)

A terminal script that fails with an error number other than -1743/-1744 raises `SETUP · TERMINAL` ("Ask AI: <terminal>
could not start the command", AppleScript error number only) and copies the command, so the user is never left with
nothing. -1743/-1744 raise `SETUP · PERMISSION`, whose text now says where to grant it (System Settings › Privacy &
Security › Automation › Vigie › <terminal>), and also copy the command.

## Safety

- Every argv element and the `cd` folder go through `ShellQuote.quote` (single quotes, `'` as `'\''`). Tests cover
  spaces, quotes, `$`, backticks, newlines, `;` and non-ASCII. AppleScript strings go through `AppleScriptText.literal`.
- Vigie never reads file contents. The log keeps only the terminal id and the outcome (a failed script is logged as
  `<id> failed, command copied`, without the error text, which may contain the script).
- No System Events keystroke simulation, no `osascript` process, no Accessibility permission.

## Not verified (needs a live check)

Warp's URIs on the installed version; Ghostty's `new tab ... with configuration` record syntax and `initial input`
behavior (and whether launching Ghostty with the script leaves one extra default window); Automation prompts for
Terminal.app, iTerm2 and Ghostty; the `auto` choice on a real machine.
