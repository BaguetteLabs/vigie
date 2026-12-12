import AgentKit
import Foundation
import ModuleKit

/// The terminal Ask AI opens (`docs/decisions/ask-ai-terminal.md`). `terminal` (local, SPEC §11) names it:
/// `auto` (the default) or a terminal adapter id. `ask_open_in` (synced) is `tab` or `window`, honored only by
/// terminals whose adapter declares ``TerminalAdapter/supportsNewTab``.
extension AgentsSessionsModule {
    nonisolated static let autoTerminal = "auto"
    nonisolated static let defaultAskOpenIn = TerminalOpenMode.tab
    /// `auto` picks the first installed of these when no session names a terminal: the terminals a user installs
    /// on purpose before the one macOS ships (Terminal.app is last, and the final fallback).
    nonisolated static let autoTerminalOrder: [TerminalID] = ["warp", "ghostty", "iterm", "terminal"]

    /// `ask_open_in` descriptor (a custom control in the Shelf pane).
    nonisolated static var askOpenInSetting: SettingDescriptor {
        SettingDescriptor(
            key: "ask_open_in",
            label: LocalizedStringResource("agentsSessions.setting.askOpenIn", bundle: bundle),
            kind: .enumeration(options: TerminalOpenMode.allCases.map(\.rawValue), default: defaultAskOpenIn.rawValue),
            scope: .synced,
            help: LocalizedStringResource("agentsSessions.setting.askOpenIn.help", bundle: bundle),
            customControl: true,
            settingsPane: askSettingsPane)
    }

    /// The raw `terminal` value: `auto` when unset or empty.
    var terminalSetting: String {
        let raw = settings?.value("terminal", as: String.self)?.trimmingCharacters(in: .whitespaces) ?? ""
        return raw.isEmpty ? Self.autoTerminal : raw
    }

    /// `ask_open_in`: `tab` unless the file says `window`.
    var askOpenIn: TerminalOpenMode {
        settings?.value("ask_open_in", as: String.self).flatMap(TerminalOpenMode.init(rawValue:))
            ?? Self.defaultAskOpenIn
    }

    /// The mode Ask AI really uses with `terminal`: a terminal without tab support always opens a window.
    func effectiveOpenMode(for terminal: any TerminalAdapter) -> TerminalOpenMode {
        terminal.supportsNewTab ? askOpenIn : .window
    }

    /// The adapter's app is installed. An adapter with no bundle id (a test double) counts as installed.
    func isInstalled(_ adapter: any TerminalAdapter) -> Bool {
        adapter.bundleIDs.isEmpty || adapter.bundleIDs.contains(where: installedApps.isInstalled(bundleID:))
    }

    /// Registered terminals whose app is installed, in assembly order (the fallback is not a choice).
    var installedTerminals: [any TerminalAdapter] {
        terminals.adapters.filter(isInstalled)
    }

    /// Terminals of current sessions, the most recently active session first: where the user works now.
    var recentTerminalIDs: [TerminalID] {
        store.table.values.sorted { $0.lastEventAt > $1.lastEventAt }.compactMap(\.terminalAdapterID)
    }

    /// `auto`: the terminal of the most recently active session, else the first installed of
    /// ``autoTerminalOrder``, else Terminal.app, else the fallback adapter.
    func autoAskTerminal() -> (any TerminalAdapter)? {
        for id in recentTerminalIDs + Self.autoTerminalOrder {
            if let adapter = terminals.adapter(for: id), isInstalled(adapter) { return adapter }
        }
        return terminals.adapter(for: "terminal") ?? terminals.fallback ?? terminals.adapters.first
    }

    /// The terminal for Ask AI. An explicit choice that is not registered or not installed falls back to
    /// ``autoAskTerminal()`` and reports the choice as `unavailable`, so the caller posts a setup problem.
    func resolveAskTerminal() -> (adapter: (any TerminalAdapter)?, unavailable: String?) {
        let raw = terminalSetting
        guard raw != Self.autoTerminal else { return (autoAskTerminal(), nil) }
        if let id = TerminalID(raw), let adapter = terminals.anyAdapter(for: id), isInstalled(adapter) {
            return (adapter, nil)
        }
        return (autoAskTerminal(), raw)
    }

    // MARK: Setup problem

    nonisolated static let askTerminalDedupeKey = "ask:terminal-not-installed"

    /// `SETUP · TERMINAL`: "Ask AI: <terminal> is not installed", Open settings.
    func reportAskTerminalUnavailable(_ raw: String) {
        let name = TerminalID(raw).flatMap { terminals.anyAdapter(for: $0) }.map { String(localized: $0.name) } ?? raw
        log?.notice("Ask AI: terminal \(raw, privacy: .public) is not available, using auto")
        guard askTerminalAlert == nil, let notifier else { return }
        askTerminalAlert = notifier.post(Self.askTerminalEvent(terminal: name))
    }

    nonisolated static func askTerminalEvent(terminal: String) -> NotifierEvent {
        NotifierEvent(
            kind: setupProblemKind,
            severity: .warn,
            title: SessionRowText.format("agentsSessions.ask.terminalMissing.title", terminal),
            body: string("agentsSessions.ask.terminalMissing.body"),
            action: .openSettings(pane: askSettingsPane.rawValue),
            dedupeKey: askTerminalDedupeKey,
            category: string("agentsSessions.support.category"))
    }
}
