# French glossary and inventory (2026-12-15)

Terms for the French String Catalog entries. Natural macOS French first. Product names, config keys, CLI commands, key paths, TOML, environment variables, URLs and key glyphs stay as written.

Style: infinitive or impersonal form for buttons and labels, `vous` only in sentences that address the user, sentence case. Compact uppercase labels stay uppercase (the English catalog stores them uppercase), accents kept (`ÉCHEC`). Typography: U+00A0 before `:` and inside « », U+202F before `;`, `?`, `!` and `%`.

| English | French | Note |
|---|---|---|
| Notch | encoche | Apple's French term |
| Peek | aperçu | transient notch popup |
| Wing(s) | aile, ailes | left and right of the closed notch |
| Shelf | Étagère | module and tab name |
| Stash | Réserve | kept items with a time to live |
| Drop display | affichage du dépôt | drag-over state |
| Drop / SEND TO | DÉPÔT / ENVOYER VERS | |
| Focus (macOS) | Concentration | macOS French name |
| Focus (bring terminal forward) | Activer | button; "Activer le terminal" in sentences |
| Agents | Agents | |
| Session | session | |
| Usage | Utilisation | |
| Time | Temps | module name |
| Notes | Notes | |
| Home | Accueil | |
| Settings | Réglages | macOS wording |
| Privacy mode | Mode confidentialité | |
| Reduce motion | Réduire les animations | macOS wording |
| Alerts | Alertes | |
| Sounds | Sons | |
| Sync | Synchronisation | |
| Account | Compte | |
| Provider | fournisseur | usage provider |
| Adapter | adaptateur | |
| Hook / integration | hook / intégration | `hook` stays in code style |
| Blocked | BLOQUÉ | |
| Done | TERMINÉ | |
| Working | EN COURS | |
| Idle | INACTIF | |
| Failed | ÉCHEC | |
| Stale | SANS SIGNAL | time since last event |
| Dismiss | FERMER (row chips) / Fermer (peek button) | removes a row / retracts the peek; was ÉCARTER / Écarter |
| Ask AI | Demander à l'IA | |
| Image to Text | Image en texte | |
| Timer | minuteur | |
| Pomodoro | Pomodoro | cycle: cycle |
| Break | pause | |
| Snooze | Reporter | |
| Skip | Passer | |
| Themes | thèmes | proper theme names kept |
| Refresh | Actualiser | button that reads Claude Code's login on request |
| Status line (Claude Code) | ligne d'état | the line Claude Code draws under its prompt; `statusLine` stays in code style |
| Status line bridge | relais de la ligne d'état | short form « le relais »; never « pont » |
| Login (credentials) | identifiants | « les identifiants de Claude Code »; never « identifiant » alone for a login |
| Keychain | trousseau | "accès au trousseau"; the item itself stays "Keychain item" → « élément du trousseau » |

Fit rule (2026-12-20): a compact uppercase label must fit its container in French. `FrenchFitTests` (VigieUI) measures the long ones; shorten the French (synonym or abbreviation) before widening the UI. Shortened so far: `EN AVANCE`, `HEBDO SEULEMENT`, `QUOTIDIEN SEULEMENT`, `JOURNAUX LOCAUX`, `%lldJ %lldH REST.`, `DANS %lldH`, `RELÂCHER ET …` (drop zones), peek buttons `Activer`, `Commencer`, `Reporter`.

## Inventory (before any French string)

23 catalogs, 1430 keys, none with `fr`, none `shouldTranslate: false`, none stale (all `extractionState: manual`). 357 keys hold format placeholders, 26 use plural variations (`zero`/`one`/`other`, 6 with substitutions), about 130 are accessibility strings.

| Catalog | Keys |
|---|---|
| App InfoPlist | 3 |
| App Localizable | 4 |
| Wire | 1 |
| ModuleKit | 1 |
| Terminals (Generic 6, Ghostty 3, ITerm 1, TerminalApp 1, Warp 4) | 15 |
| AgentKit | 7 |
| Adapters (Claude 18, Codex 11) | 29 |
| VigieCLI | 26 |
| AgentsUsage | 89 |
| Calendar | 59 |
| Notes | 64 |
| Shelf | 75 |
| Time | 79 |
| Integrations | 102 |
| AgentsSessions | 151 |
| VigieCore Config | 100 |
| VigieCore Localizable | 321 |
| VigieUI | 304 |

Language selection: `developmentLanguage: en` in `App/project.yml`, `defaultLocalization: "en"` in every `Package.swift`. Code already resolves locale from `Bundle.module.preferredLocalizations`. Hard-coded `en_US_POSIX` formatters only parse and format machine timestamps. `Scripts/check-locales.sh` ships `SHIPPED_LOCALES=(en)`; `fr` joins it when every catalog is done.
