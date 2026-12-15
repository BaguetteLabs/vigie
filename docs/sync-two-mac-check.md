# Two-Mac sync check (Stories 16.3 and 16.4, Flow 5)

A manual check Romain runs with two Macs signed in to the same Apple Account, iCloud Drive on for both. Vigie
release builds (or both dev builds: they sync under `iCloud Drive/Vigie Dev`, never mixed with the release one).
Nothing here is automated. Mac A = MacBook, Mac B = Mac Studio.

## Numbered checklist for the two Macs (Story 16.4)

Do this first. It covers what is new in 16.4; the sections below are the 16.3 steps and stay valid. Back up
`~/.config/vigie` on both Macs before you start. Backups live in
`~/Library/Application Support/Vigie/config-backups/` (`Vigie Dev` for a dev build; the folder is
`AppEnvironment.configBackupsFolderURL`, outside every synced or git folder).

1. Mac A: change a few settings (theme, `closed.slots`). Settings › Sync › turn iCloud on. No choice appears (iCloud
   holds no config). The result line names a `pre-sync-YYYYMMDD-HHMMSS` folder; it holds Mac A's `config.toml`.
2. Mac B (different settings, iCloud config arrived): Settings › Sync › turn iCloud on. The choice appears with the
   number of differing settings, the backup folder, and three actions: **Use iCloud settings**, **Upload this Mac's
   settings**, **Review differences**. Nothing has changed yet.
3. Press **Review differences**: each key shows this Mac's and iCloud's value, a "This Mac / iCloud" pick (iCloud
   by default), no secret value. Pick two keys for This Mac, **Apply**. Mac B now shows the merge. Check the backup
   folder holds Mac B's old `config.toml` and `icloud/config.toml`. Mac A receives the merged file live.
4. Fresh install (delete the app's `onboarding complete` record or use a new user): the theme step shows **Use the
   settings from iCloud**. Press it: it adopts iCloud's config (with a backup) and onboarding goes on. With iCloud
   Drive off, nothing shows.
5. Empty iCloud next to a customised Mac (needs a third state, so do it after step 7 on Mac B, or with a spare Mac):
   with sync off, put a `config.toml` that holds only comments in `iCloud Drive/Vigie/config/`, keep a customised
   `~/.config/vigie/config.toml`, turn sync on. The choice appears and **Upload this Mac's settings** is the default
   (return key). Pick it: iCloud now holds this Mac's settings, the old iCloud file is in `icloud/` in the backup.
6. Two edits at once: turn off Wi-Fi on Mac B, change `closed.slots` on both Macs, turn Wi-Fi on. When iCloud reports
   a conflict, `config.toml` keeps its current content and a file `config.conflict-YYYYMMDD-HHMMSS.toml` appears
   next to it (not in `themes/`). A peek says a conflicting copy was saved and where. Open the copy: it holds the
   other Mac's version. It does not come back a second time.
7. Turn sync off on Mac B (its old `~/.config/vigie/config.toml` is still there). A choice appears: **Keep the iCloud
   settings on this Mac** (default), **Keep this Mac's old settings**, **Review differences**. Pick the first: Mac B's
   `~/.config/vigie/config.toml` now equals iCloud's; the backup holds Mac B's old copy in `local/config.toml`.
8. Check scope: on Mac B, `grep -E 'adapters|hold_idle_sleep|calendars' ~/.config/vigie/config.toml` finds nothing; they
   are in `local.toml` under `[modules."agents.sessions".local]` and `[modules.calendar.local]` (audit:
   `docs/decisions/sync-scope-audit.md`). Settings still show your values after the first launch of this build.
9. Note pass or fail per step with the build numbers in `PROGRESS.md`.

## The first-enable flow in detail

- **Backup:** before sync moves, adopts or replaces anything, Vigie copies `config.toml`, `themes/` and `modules/` (those
  that exist) to `config-backups/pre-sync-YYYYMMDD-HHMMSS/` (5 newest kept). When a config is replaced or adopted its
  `config.toml` goes to `icloud/` (turning on) or `local/` (turning off). If the backup fails, nothing changes and an
  error shows.
- **Choice (turning on):** shown when both Macs have a `config.toml` and the parsed settings differ. Machine-specific
  (`local`) keys never count. A Mac with only default settings adopts iCloud's silently. If iCloud holds only defaults
  next to a customised Mac, the choice shows with **Upload this Mac's settings** as the default.
- **Onboarding:** a fresh Mac with iCloud Drive on and an iCloud config shows the row "Use the settings from iCloud".
- **Conflict copies:** see step 6. If a copy cannot be saved, the versions stay unresolved in iCloud and a warning
  "config.toml has conflicting versions" shows until a later reload works.
- **Turning off:** see step 7.

## Setup (Story 16.3)

1. On Mac A: Settings › Sync, turn **iCloud** on, confirm. The status reads `ON · ~/Library/Mobile Documents/com~apple~CloudDocs/Vigie`.
   `Reveal in Finder` shows `Vigie/config/config.toml`, `themes/`, `modules/` and `Vigie/Notes/`.
2. Check `~/.config/vigie/` and `~/Notes/Vigie/` on Mac A are now empty, and `local.toml` (Application Support)
   has `[config] folder` and `[modules.notes.local] folder` pointing into iCloud Drive.
3. Wait until Finder shows `Vigie/config/config.toml` on Mac B (no cloud badge, or click it to download).
4. On Mac B: Settings › Sync, turn **iCloud** on. The confirmation says Mac B will use the config and notes already
   there; when Mac B's own settings differ, the choice of checklist step 2 comes first. Confirm. Mac B's own
   `~/.config/vigie/` and `~/Notes/Vigie/` are left untouched (not merged; the config is in the backup).

## Personalization applies live (AC 1)

5. On Mac A: change the theme (Appearance) and one status color (`[appearance.colors]` in `config.toml`).
6. On Mac B, without relaunching: the theme and the color change within a few seconds of iCloud delivering the file.
7. On Mac B, check Displays, Virtual notch and the Agents terminal settings are unchanged (they live in Mac B's
   `local.toml`).
8. `grep -E 'display|virtual_notch|terminal|privacy|launch_at_login' "~/Library/Mobile Documents/com~apple~CloudDocs/Vigie/config/config.toml"`
   finds nothing machine-specific.

## Scripts and secrets (AC 2, AC 3)

9. On Mac A: add a script module with a `secret` setting (for example a GitHub token), confirm it, enter the token.
10. On Mac B, once `modules/<file>.md` has synced: the script shows **awaiting confirmation**, does not run, and its
    token field is empty. Grep the synced folder for the token: no match.
11. On Mac B: confirm it; it asks for the token there. Enter it; it runs.
12. On Mac A: decline (or disable) the script. On Mac B it keeps running.

## Dataless files

13. On Mac B, in Finder, right-click `Vigie/config` › **Remove Download**. Vigie keeps its values (Console: subsystem
    `fr.baguettelabs.vigie`, category `config`: "config.toml is downloading from iCloud; keeping the last values",
    once). Change a value on Mac A: Mac B downloads and applies it.

## Notes

14. Set up notes on Mac A (recovery key saved). On Mac B the Notes tab waits for the key through iCloud Keychain or
    asks for the recovery key; it never offers to create a second key.

## Turning off

15. On Mac B: Settings › Sync, turn off, confirm (a choice first when Mac B's old settings file differs, checklist
    step 7). Files move to Mac B's defaults, the `local.toml` records are gone,
    status `OFF`. Note: this removes them from iCloud Drive, so Mac A now runs on its last values and, at next
    launch, falls back to its default folder with a "recorded folder is missing" line in Settings › General. Turn
    sync off on Mac A too (or on again on Mac B) to settle.
16. With iCloud Drive turned off in System Settings, the Sync row reads `UNAVAILABLE · iCloud Drive is off` and the
    toggle cannot be turned on.

Record the result (pass/fail per step, macOS versions, build numbers) in `PROGRESS.md`.
