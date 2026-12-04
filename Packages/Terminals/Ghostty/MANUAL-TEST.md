# Ghostty focus: manual test (Story 5.5)

Approved by Romain on 2026-12-04, live on the signed build. The adapter follows
`docs/decisions/spike-ghostty-focus.md`. Steps:

1. Open two Ghostty windows. Give one two tabs in different directories, and split one tab in two panes.
2. Start a Claude Code session in each pane, in distinct directories. Accept the Automation prompt once.
3. Block each session in turn and press `⌥⌘↵`: the exact window, tab and pane must come to the front.
4. Start two sessions in the same directory: Focus raises the window (app-level result), never a wrong pane.
5. `cd` in a shell after a first Focus: the second Focus still finds the pane (cached terminal id).
6. Deny Automation for Ghostty: Ghostty comes to the front and `SETUP · PERMISSION` appears.
7. Set `macos-applescript = false` in Ghostty's config: Focus only activates the app.
8. Quit Ghostty: Focus must not launch it.

## Results

| Step | Result | Date | Build | Note |
|---|---|---|---|---|
| 1 to 5 | OK | 2026-12-03 | signed build, listing script still broken (`list-unparsed`) | Romain: "steps 1 to 5 were done yesterday, the ghostty manual tests are approved". |
| Expanded view focus | OK | 2026-12-04 | signed build with the listing fix (2fdf4e9) | Selects the right tab and pane; log `script=found level=exact`. |
| 6 | OK | 2026-12-04 | signed build | Automation denied: Ghostty comes to the front, `SETUP · PERMISSION` peek appears. |
| 7 | OK | 2026-12-04 | signed build | `macos-applescript = false`, Ghostty fully restarted: Ghostty comes to the front, tab not selected. |
| 8 | Not tried live | 2026-12-04 | n/a | Sessions leave the list when Ghostty quits, so there is nothing to Focus. Covered by the unit test (`script=notrunning level=failed activation=none`). |

Caveat: steps 3 to 5 ran on 2026-12-03 on a build whose listing script was still broken (`list-unparsed`, fixed on
2026-12-04 in 2fdf4e9). Steps 4 and 5 were not re-run on the fixed build. Romain approved anyway.

`GhosttyAdapter.decisionConfirmed` is `true`.
