# Sync scope audit (Story 16.4, 2026-12-15)

Every setting key declared anywhere, with the scope it has and the scope decided. `local` keys live in `local.toml` and never
sync; `synced` keys live in `config.toml`. Module keys of scope `local` sit at `[modules."<id>".local]` in `local.toml`.

**Rule.** A key is `local` when its value only makes sense on one Mac: a path that must exist on that Mac and has no safe
fallback (executables, script locations, the config and notes folders), an installed-app or hardware choice (display,
virtual notch, terminal, installed agent adapters, power behaviour, device-local calendar ids), a per-Mac record or
consent, anything that names a device. A key with a home-relative (`~`) form and a safe fallback when the target is
missing stays `synced`.

**Sound `file:~/...` values (decision of commit 21c802d, re-checked).** Kept `synced`. The value is written with `~` so
another Mac resolves its own home, and a missing or unreadable file falls back to the kind's default sound (see
`SoundCatalog`), so nothing breaks on a Mac without the file. The cost is one setup-problem line there.

**Same test applied to the Ask AI and ignore paths.** `ask_cwd` and `ask_alt_cwd` are `~` forms and the tab falls back to
the home folder when the folder is missing; `ignored_paths` entries that do not exist match no session. All three stay
`synced`. `terminal` is already `local`; `ask_open_in` (tab or window) and `ask_default_agent` stay `synced`.

**Keys that changed scope** (migrated once, see below): `agents.sessions` `adapters`, `agents.sessions` `hold_idle_sleep`,
`calendar` `calendars`.

**Migration.** `ConfigStore.migrateScopeChanges()` runs after the first load on every launch. For each pair in
`ConfigStore.scopeMigrations` it copies the value from `config.toml` to `local.toml` when `local.toml` has none, then
removes it from `config.toml`. A value already in `local.toml` wins. A failed write keeps both files and retries next
launch. The step for `[general] prevent_idle_sleep` (Story 4.15) still lands in `config.toml` first, then moves.

**Guard.** Each package has a `ScopeDecisionTests` (VigieCore: `CoreScopeDecisionTests`) holding the full `key:scope` list
of what it declares. Declaring a setting without adding it there fails the test, which is where the decision is made.

## Core settings (`CoreSettings.all`)

| Key | Scope now | Scope decided | Why |
|---|---|---|---|
| general.hide_in_fullscreen | synced | synced | Preference |
| general.open_on_hover | synced | synced | Preference |
| general.close_on_leave | synced | synced | Preference |
| general.hover_delay | synced | synced | Preference |
| general.expand_hotkey | synced | synced | A shortcut is a preference; registration state is not stored |
| general.launch_at_login | local | local | Login item of this Mac |
| general.tab_order | synced | synced | Preference |
| general.home_after | synced | synced | Preference |
| appearance.theme / mode / presence | synced | synced | Personalization |
| appearance.colors.* (open table) | synced | synced | Personalization |
| sounds.enabled | synced | synced | Preference |
| sounds.blocked / failed / done / quota_warning / timer_end / break_reminder / calendar_reminder | synced | synced | Preference; `file:~/...` values: see above |
| notify.quiet_hours / after_focus / min_severity / cooldown | synced | synced | Preference |
| notify.focus_filter_ran | local | local | Record: the Focus filter ran on this Mac |
| onboarding.complete | local | local | Record: onboarding done on this Mac |
| privacy.auto / force | local | local | Screen sharing state of this Mac |
| home.cards | synced | synced | Preference |
| config.folder | local | local | Path of this Mac's config folder |
| sync.icloud | local | local | Sync state of this Mac |
| updates.auto_check / check_interval / auto_install / channel / prices | synced | synced | Preference |
| closed.max_side_width | synced | synced | Visual cap in points, not tied to a display; borderline, kept |
| closed.notch_overlap / notch_side_inset | local | local | Physical notch geometry |
| closed.slots | synced | synced | Items per side; borderline, kept |
| closed.peek / peek_duration | synced | synced | Preference |
| display.display | local | local | Names a display |
| virtual_notch.width / idle / position / placement / style | local | local | Per-display virtual notch |
| integrations."<adapter>".installed_at / target / backup / cli_path (open table) | local | local | Hooks installed on this Mac |
| consents."<id>".granted_at (open table) | local | local | Per-Mac credential consent |
| scripts.confirmations / declined / declined_updates / sources / enabled (open table) | local | local | Per-Mac script trust and enablement |

## Module settings

Registered by `ConfigSchema.register`: every module also has `modules."<id>".enabled` and the notifier rules
`modules."<id>".notify."<kind>".mute / outputs / reminder` (all synced: preferences). `priority` of a module is synced.

| Key | Scope now | Scope decided | Why |
|---|---|---|---|
| agents.sessions `done_to_idle` | synced | synced | Preference |
| agents.sessions `terminal` | local | local | Terminal app installed on this Mac |
| agents.sessions `adapters` | synced | **local** | Names the agent CLIs installed on this Mac |
| agents.sessions `stale_after` | synced | synced | Preference |
| agents.sessions `ignored_paths` | synced | synced | `~` forms; a missing path matches nothing |
| agents.sessions `hold_idle_sleep` | synced | **local** | Power behaviour of this Mac (laptop and desktop differ) |
| agents.sessions `warn_before_sleep` | synced | synced | Preference |
| agents.sessions `ask_default_agent` | synced | synced | Preference |
| agents.sessions `ask_cwd` | synced | synced | `home`, `file_folder` or a `~` path; falls back to home |
| agents.sessions `ask_alt_cwd` | synced | synced | `~` path; falls back to home |
| agents.sessions `ask_open_in` | synced | synced | Tab or window |
| agents.usage `priority`, `order`, `rings`, `pace`, `pace_tolerance`, `warn_threshold`, `warn_action`, `providers.<id>.priority`, `providers.<id>.warn_threshold` | synced | synced | Preferences |
| calendar `reminders`, `hide_all_day` | synced | synced | Preferences |
| calendar `calendars` | synced | **local** | EventKit `calendarIdentifier`s are device-local, so another Mac would match none |
| integrations `update_checks` | synced | synced | Preference |
| notes `hotkey`, `open_on`, `live_preview`, `clipboard_clear` | synced | synced | Preferences |
| notes `folder` | local | local | Path of the notes folder on this Mac |
| shelf `ttl`, `mode`, `expiry_notification`, `airdrop`, `image_to_text` | synced | synced | Preferences |
| time `hotkey`, `presets`, `closed_notch`, `priority`, `pomodoro.*`, `breaks.*` | synced | synced | Preferences |
| Script module settings (`modules."<id>".<key>`, any kind except `secret`) | synced | synced | Declared by the script file, which syncs with the config folder; `secret` settings live in the Keychain. A `path` setting of a script keeps its `~` form |

## Adapter and account settings (`modules."agents.sessions".adapter."<id>"`, `...account."<id>"`)

| Key | Scope now | Scope decided | Why |
|---|---|---|---|
| claude `executable` | local | local | Executable path |
| claude `hooks_scope` | synced | synced | Preference |
| claude `usage_providers` (default Account) | synced | synced | Preference |
| claude `plan_auth` | local | local | Per-Mac credential choice |
| claude `plan_token` | local (secret) | local | Keychain only |
| codex `executable` | local | local | Executable path |
| codex `notify_conflict` | synced | synced | Preference |
| `accounts`, `account.*.label`, `account.*.location` | local | local | Accounts and their folders are per Mac |
| `account.*.usage_providers`, `account.*.plan_auth` | local | local | Per-Account of this Mac |

Terminals (`Packages/Terminals/*`) declare no settings.
