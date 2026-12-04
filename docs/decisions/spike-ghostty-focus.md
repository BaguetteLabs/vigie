# Spike 1.6: focus a specific Ghostty tab

- **Story:** 1.6 (FR43 research, SPEC §7.1.1 / §14.1, A9, AD-23 Terminals), feeds Story 5.5 and `openTab(argv:cwd:)` (Epic 9, Ask AI)
- **Date:** 2026-11-27
- **Ghostty version investigated:** 1.3.1 (`com.mitchellh.ghostty`), installed in `/Applications/Ghostty.app`, macOS 26.5
- **Prototype:** none. The findings come from reading the app bundle only (see "How this was checked").

## Decision

**Exact-terminal focus is available through Ghostty's built-in AppleScript dictionary. Confirmed live on 2026-12-04 (see "Status").** Ghostty 1.3.1 ships `Contents/Resources/Ghostty.sdef` and sets `OSAScriptingDefinition` and `NSAppleScriptEnabled` in its `Info.plist`. The dictionary has `window`, `tab` and `terminal` classes with stable ids, a `working directory` property on each terminal, and the commands `focus`, `select tab`, `activate window`, `new tab` and `new window`. That is enough to focus the exact split, tab and window of a session.

What Ghostty does **not** give is a terminal id in the child environment. So the locator cannot name the terminal directly at `session.start`. Vigie must find the terminal by **working directory** (and title as a tie-breaker), then cache the terminal id.

Level of focus for Story 5.5: **exact terminal (split, tab and window)**, reached by working-directory lookup. It degrades to window-level when the cwd is ambiguous, and to app-level when AppleScript is off, denied or finds nothing.

- **Permission:** Automation (Apple Events) for `com.mitchellh.ghostty`. No Accessibility, no Screen Recording. Vigie already carries `com.apple.security.automation.apple-events` and `NSAppleEventsUsageDescription` (Story 6.1), so this adds nothing to the entitlements.
- **Confidence:** high on the API surface (read from the shipped sdef), medium on behavior until the live check below is done. The Mac running the spike was not inside Ghostty and Ghostty was not running, so no `osascript` call was made (see "What could not be verified").

## Status: confirmed live on 2026-12-04

Romain approved the manual tests in `Packages/Terminals/Ghostty/MANUAL-TEST.md` on 2026-12-04 on the signed build ("steps 1 to 5 were done yesterday, the ghostty manual tests are approved"). `GhosttyAdapter.decisionConfirmed` is `true`.

- Focus from the notch expanded view selects the right tab and pane (log `script=found level=exact`).
- Step 6, Automation denied: Ghostty comes to the front and the `SETUP · PERMISSION` peek appears.
- Step 7, `macos-applescript = false` with Ghostty fully restarted: Ghostty comes to the front without selecting the tab.
- Step 8, Ghostty not running: cannot be tried live, because sessions leave the list when Ghostty quits. Covered by the unit test (`script=notrunning level=failed activation=none`).
- Caveat: steps 3 to 5 ran on 2026-12-03 on a build whose listing script was still broken (`list-unparsed`, fixed on 2026-12-04 in 2fdf4e9). Steps 4 and 5 were not re-run on the fixed build. Romain approved anyway.

## Live test 2026-12-04: the listing never parsed (`script=list-unparsed`)

Romain's signed build logged `ghostty focus: script=list-unparsed level=appOnly` on every Focus after the nested listing of 2026-12-03, so the tab was never selected. The runner throws on a script error, so the script ran and returned text whose first line was not `ok`. Most likely cause, from the sdef and AppleScript semantics: the sdef defines a CLASS named `tab` (`Gtab`). Inside `tell application id "com.mitchellh.ghostty"` the word `tab` resolves to that class, not to the standard-additions TAB constant. `"ok" & tab & frontID` then coerces the class to its name and gives the text `oktab<id>`; the rows get the same `tab` where the separators belong. The header `oktab...` fails the `ok` check. (The window-only listing of 2026-12-02 probably did not hit this the same way, or was never exercised with a class of that name; not verified.) Not seen live: no AppleScript was run for this fix.

Fix: the separators are built before the `tell` with `ASCII character 9` and `ASCII character 10`; loop variables avoid dictionary terms; every id and the directory sit in their own `try` (a missing `working directory` becomes an empty field); ids are coerced with `as text`. The parser accepts CRLF, CR and LF, ignores blank lines, and keeps a row that has a terminal id, a window id and a tab id even when the directory is missing or `missing value`. When the output still does not parse, the log line `ghostty listing unparsed: bytes=N lines=N fields=[...] startsWithOk=...` shows the shape and never the text. If `startsWithOk=false` with `lines=1`, the cause is something else (an error string); a failing script logs `appleScriptError=<number>`.

Live check: read `log stream --predicate 'category == "ghostty"'` for the `ghostty focus:` line. `script=found level=exact` means the tab was selected. `script=list-unparsed` plus the shape line means the guess was wrong. `/Users/3rgo/.claude/jobs/4526e9ea/tmp/ghostty-list.applescript` is the same listing script for `osascript`.

## Live test 2026-12-03: `focus` does not select the tab

Romain tested Story 5.5 against a running Ghostty. `focus terminal id "<id>"` focuses the right pane, but when the terminal sits in another tab of the same window, the window stays on the current tab. The sdef only says `focus` brings the window to the front; it says nothing about selecting a tab. The sdef also has no tab-of-terminal relation, so the adapter now walks `tabs of window`, then `terminals of tab`.

Sequence now used for exact focus (and for the cached terminal id path, which uses the same script): find the tab that holds the terminal id, then `select tab`, `activate window`, `focus terminal id`, in that order; the script returns `found`, or `notfound` when the terminal is gone. The window-level fallback (ambiguous directory) selects the frontmost match's tab, then activates its window. The listing rows are `terminal id<TAB>window id<TAB>tab id<TAB>working directory`. Not re-tested live after the change; `decisionConfirmed` stayed false until `MANUAL-TEST.md` passed (it did, 2026-12-04).

## Evidence

### AppleScript / Apple Events (supported, on by default)

- `Info.plist`: `OSAScriptingDefinition = Ghostty.sdef`, `NSAppleScriptEnabled = 1`.
- `Contents/Resources/Ghostty.sdef` (Ghostty Suite) exposes:
  - `application`: `front window`, `window` elements, `terminal` elements (all terminals across all windows), `version`.
  - `window`: `id`, `name` (title), `selected tab`, `tab` elements, `terminal` elements. Command `activate window`.
  - `tab`: `id`, `name` (title), `index`, `selected`, `focused terminal`, `terminal` elements. Command `select tab`.
  - `terminal` (one split pane): `id` (stable id for the surface), `name` (current title), **`working directory`**. Commands `focus` ("Focus a terminal, bringing its window to the front"), `split`, `close`, `input text`, `send key`.
  - `surface configuration` record: `initial working directory`, `command`, `initial input`, `wait after command`, `environment variables`, `font size`. Used by `new window` and `new tab` (`with configuration`).
- The `macos-applescript` config key (default `true`, in `ghostty(5)`) turns the whole dictionary on or off. A user who sets it to `false` gets no AppleScript at all. The binary holds the message "AppleScript is disabled by the macos-applescript configuration." The app config of this Mac does not set it (`+show-config` lists no override).
- `Ghostty.app` holds the entitlement `com.apple.security.automation.apple-events` with the text "A program running within Ghostty would like to use AppleScript." That entitlement is for Ghostty's own children, not a requirement for Vigie to control Ghostty.

### CLI / IPC

- `Contents/MacOS/ghostty +help` lists the actions `+version`, `+list-fonts`, `+list-keybinds`, `+list-themes`, `+list-colors`, `+list-actions`, `+ssh-cache`, `+edit-config`, `+show-config`, `+validate-config`, `+show-face`, `+crash-report`, `+boo`, `+new-window`.
- **No action selects or lists tabs.** `+new-window` answers "is not supported on this platform" on macOS. The help text says launching the emulator from the CLI is not supported on macOS; use `open -na Ghostty.app --args ...`.
- No socket or other IPC found in the bundle (`strings` on the binary, bundle resources, `ghostty(1)` and `ghostty(5)`). AppleScript is the only external control route in 1.3.1.
- `Ghostty +list-actions` / `perform action` (an AppleScript command) can run keybind actions such as `goto_tab` on a terminal. Not needed: `focus` and `select tab` are direct.

### Environment exposed to child processes

Checked from the bundle, since the spike did not run inside Ghostty:

| Variable | Source | Identifies the terminal? |
|---|---|---|
| `TERM_PROGRAM` | Ghostty sets it, and the docs for `shell-integration-features = ssh-env` name it with `TERM_PROGRAM_VERSION` and `COLORTERM`. The binary contains the name. Expected value `ghostty`. | No. **Use it for `matches(env:)`.** |
| `TERM_PROGRAM_VERSION` | same | No (version only) |
| `TERM` | `xterm-ghostty` (the app ships `terminfo/78/xterm-ghostty`) | No. Secondary signal only (SSH or tmux can change it). |
| `__CFBundleIdentifier` | set by LaunchServices when the app is opened normally; expected `com.mitchellh.ghostty` | No: it names the app, useful to choose which app to activate |
| `GHOSTTY_RESOURCES_DIR`, `GHOSTTY_BIN_DIR`, `GHOSTTY_SHELL_FEATURES`, `GHOSTTY_ZSH_ZDOTDIR`, `GHOSTTY_BASH_*`, `GHOSTTY_SHELL_INTEGRATION_XDG_DIR` | shell integration plumbing (read in `Resources/ghostty/shell-integration/*`) | No. Same value in every terminal. `GHOSTTY_RESOURCES_DIR` can serve as a second "this is Ghostty" signal. |
| Terminal / surface / tab / window id | **None found.** The binary has no `GHOSTTY_SURFACE_ID`-style variable. | n/a |

So the child env tells Vigie "this is Ghostty" but not "which terminal".

### Working directory is only as good as shell integration

The terminal's `working directory` comes from Ghostty tracking the shell's reported directory (the shell integration scripts in `Resources/ghostty/shell-integration/{bash,zsh,fish,elvish,nushell}` and OSC 7). With shell integration off or an unsupported shell, the value may be the directory the terminal started in. Ghostty enables shell integration by default (`shell-integration = detect`), so most users have it. When the agent changes directory itself (a Claude Code session often starts where the shell is), the shell's reported directory is still the shell's cwd, not the agent's. For Claude Code the shell cwd at launch equals the session cwd, so the match holds until the user `cd`s in the shell after the agent exits.

### Accessibility

Not investigated further. The AppleScript dictionary is complete and public, so AX tab selection would be a worse route (broad permission, depends on Ghostty's UI tree) and is **not recommended**. Ghostty draws tabs with native AppKit (nib files `TerminalTabsTitlebar*.nib` in the bundle), so AX would probably work, but there is no reason to take it on.

## What `capture(env:pid:tty:)` stores for Ghostty

`capture` stays pure: env only.

```
TerminalLocator(terminal: "ghostty",
                payload: [
                  "bundleID": env["__CFBundleIdentifier"] ?? "com.mitchellh.ghostty",
                  "cwd":      <session cwd from the event, else env["PWD"]>,   // lookup key
                  "tty":      tty                                              // diagnostic only
                ])
```

- `matches(env:)`: `env["TERM_PROGRAM"] == "ghostty"`, or `GHOSTTY_RESOURCES_DIR` is present.
- `cwd` is the lookup key. If `capture` cannot get the session cwd (its signature has none), Story 5.5 should pass the event's `cwd` in through the context or the locator builder. `PWD` from the hook's environment is the fallback.
- After the first successful lookup, Vigie stores `terminalID` (the AppleScript terminal `id`) in the persisted locator. The next focus tries that id first and only falls back to the cwd search when the id no longer exists.

## `focus(_:)` for Ghostty (recommended for Story 5.5)

1. Ensure Ghostty is running (`NSRunningApplication` with the bundle id). If not, activate-only is pointless; return a failure result so the caller shows its normal "terminal not found" state. Never launch Ghostty from a script query: an `osascript` `tell application` to a closed app launches it.
2. Resolve the terminal, in this order:
   a. cached `terminalID`: `terminal id "<id>"` exists, then use it.
   b. else collect terminals whose `working directory` equals `cwd` (compare after resolving symlinks and trailing slash; macOS `/private/var` vs `/var` can differ).
   c. exactly one match: use it, and cache its id.
   d. more than one match: prefer one whose `name` (title) contains the agent's title hint if the adapter sets one; otherwise prefer the one in the frontmost window; otherwise take the first and report window-level confidence. Do not guess silently: the result should say which level was reached.
3. `focus terminal id "<id>"`. Per the sdef it brings the window to the front. Then `NSRunningApplication.activate()` as a safety net.
4. If the dictionary call fails: `-1743` (Automation denied) maps to the existing `PERMISSION` setup problem for Ghostty. `-1728` / no terminal found, or AppleScript disabled (`macos-applescript = false`): activate the app only.

Sketch of the query (for the implementer, not tested):

```applescript
tell application id "com.mitchellh.ghostty"
    set hits to every terminal whose working directory is "/path/of/session"
    if (count of hits) is 1 then focus (item 1 of hits)
end tell
```

Use `NSAppleScript` or `NSAppleEventDescriptor` from Vigie's own process, off the main actor, with a timeout (Apple Events to an unresponsive app block). The call is user-initiated only (AD-23).

## `openTab(argv:cwd:)` for Ghostty (Ask AI, Epic 9)

Ghostty can open a new tab at a directory and run a command:

```applescript
tell application id "com.mitchellh.ghostty"
    set cfg to new surface configuration
    -- fields: initial working directory, command, initial input, wait after command, environment variables
    new tab in front window with configuration {initial working directory:"<cwd>", command:"<shell-quoted argv>", wait after command:false}
end tell
```

- If Ghostty has no window, use `new window with configuration {...}` instead (`front window` does not exist).
- `command` runs *instead of the shell*. When the process ends, the tab closes unless `wait after command` is `true`. For Ask AI the user wants an interactive agent, so run it as `command`, and keep the tab open on exit with `wait after command:true` if the story wants the output to stay.
- Alternative that keeps the user's shell and aliases: open the tab with only `initial working directory` and use `initial input` to type the command ("Input sent to the terminal after launch"). That reaches the user's PATH from their login shell, which a bare `command` may lack. Pick one in Epic 9 after a live test; the argv must be shell-quoted either way.
- These commands need the same Automation permission.
- `open -na Ghostty.app --args -e <command>` is the no-permission fallback (new instance, new window, no cwd control except `--working-directory=<cwd>`). Not recommended: it starts a second Ghostty process.

## Risks and limits

- **No terminal id in the env.** Two terminals in the same directory (two agents in one repo, or a split pair) cannot be told apart with certainty. Window-level focus is the honest floor. A possible later improvement: have the hook set a unique title with OSC 2 on the tty (`printf '\033]2;vigie:<id>\a' > /dev/ttysNNN`) and match the terminal `name`. Not tested; Ghostty's `title` shell-integration feature may overwrite the title on the next prompt.
- **Cwd drift.** The terminal's `working directory` is the shell's directory. If the user `cd`s before focusing a long-lived session, the cached `terminalID` is the only thing that still works. Cache it at the first successful lookup (ideally at session start, but that would mean an Apple Events call per session start; do it lazily at the first focus, or at the first `session.blocked`).
- **Shell integration off** or `macos-applescript = false`: `working directory` is stale, or there is no dictionary. Fall back to app-level and show "Ghostty: app-level focus" in Settings › Agents (Story 5.5 AC).
- **First use shows the macOS Automation prompt** ("Vigie wants to control Ghostty"). A denied prompt is permanent until the user changes it in System Settings › Privacy & Security › Automation; the existing `PERMISSION` setup problem covers it.
- **Young API.** The AppleScript dictionary is new in Ghostty 1.3. Older Ghostty (1.2 and before) has no sdef, so app-level only there. Detect by reading `CFBundleShortVersionString` or by the failed query. Record the tested version (1.3.1).
- **Stale ids.** A closed terminal's id is gone; the lookup falls through to the cwd search, then to app-level.
- **Stable vs other builds.** Only `com.mitchellh.ghostty` is known. A tip/nightly build has another bundle id; use `bundleID` from `__CFBundleIdentifier`.
- **Quick terminal and full-screen:** the `terminals` element includes every surface, but whether a quick-terminal surface appears in `window` elements was not tested.

## What could not be verified

- **No live AppleScript call was made.** Ghostty was not running during the spike, and `osascript` to a closed Ghostty launches it and opens a window in the user's real setup, plus the Automation prompt must be accepted by the user. Everything above about runtime behavior (the value format of `working directory`, whether `focus` raises another Space or full-screen window, `terminal id` stability across restarts, `whose working directory is` filtering working, behavior with splits) comes from the sdef and the docs, not from observation.
- The spike did not run inside a Ghostty terminal, so the values of `TERM_PROGRAM`, `TERM_PROGRAM_VERSION` and `__CFBundleIdentifier` were not read from a live child process.

## How to run the live check (5 minutes, you are in Ghostty)

Open Ghostty with two windows; one window with two tabs in different directories, one tab split into two panes. In one of the terminals:

```sh
env | grep -E '^(TERM_PROGRAM|TERM_PROGRAM_VERSION|TERM|__CFBundleIdentifier|GHOSTTY_)' | sed 's/=.*/=…/'   # which variables exist
osascript -e 'tell application id "com.mitchellh.ghostty" to get {id, working directory} of every terminal'   # read-only; accepts the Automation prompt once
```

Then, from another app (for example Terminal.app, so Ghostty starts in the background), run this with an id and a directory taken from the first query:

```sh
osascript -e 'tell application id "com.mitchellh.ghostty" to focus terminal id "<id>"'
osascript -e 'tell application id "com.mitchellh.ghostty" to focus (first terminal whose working directory is "<dir>")'
```

Check that the right window, tab and pane come to the front, across windows and Spaces, and that `working directory` follows a `cd` in a terminal. If `focus` only activates the app, change the decision to app-level.

## Hand-off to Story 5.5

`Packages/Terminals/Ghostty` should: match on `TERM_PROGRAM == "ghostty"`; capture `bundleID`, `cwd` and `tty`; focus by Apple Events as above with the `terminalID` cache and the three fallbacks (window, app, setup problem); and show the achieved level in Settings › Agents ("Ghostty: exact terminal when the directory is unique, otherwise window or app level"). The 5.5 acceptance criterion "level below exact-tab states the level" applies to the fallback cases. Run the live check first and update this record with the result.
