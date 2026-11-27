# Ghostty focus: manual test (Story 5.5)

Not run yet. The adapter follows `docs/decisions/spike-ghostty-focus.md`, which was written from Ghostty 1.3.1's
bundle only: no AppleScript call has been made against a running Ghostty. Run the "live check" of that record
first (value format of `working directory`, `focus` across Spaces, splits), then:

1. Open two Ghostty windows. Give one two tabs in different directories, and split one tab in two panes.
2. Start a Claude Code session in each pane, in distinct directories. Accept the Automation prompt once.
3. Block each session in turn and press `⌥⌘↵`: the exact window, tab and pane must come to the front.
4. Start two sessions in the same directory: Focus raises the window (app-level result), never a wrong pane.
5. `cd` in a shell after a first Focus: the second Focus still finds the pane (cached terminal id).
6. Deny Automation for Ghostty: Ghostty comes to the front and `SETUP · PERMISSION` appears.
7. Set `macos-applescript = false` in Ghostty's config: Focus only activates the app.
8. Quit Ghostty: Focus must not launch it.

If the live check shows `focus` only activates the app, set `GhosttyAdapter.decisionConfirmed` aside and change the
record to app-level. When all steps pass, set `GhosttyAdapter.decisionConfirmed = true`.
