import AgentKit
import Foundation
import ModuleKit
import Testing

@testable import AgentsSessions

/// A terminal that records the mode Ask AI asked for.
final class ModeTerminal: PermissionReportingTerminalAdapter, @unchecked Sendable {
    let id: TerminalID
    let bundle: String
    let tabs: Bool
    let program: String?
    private let lock = NSLock()
    private var _modes: [TerminalOpenMode] = []
    var modes: [TerminalOpenMode] { lock.withLock { _modes } }

    init(_ id: TerminalID, tabs: Bool, program: String? = nil) {
        self.id = id
        self.bundle = "com.example.\(id.rawValue)"
        self.tabs = tabs
        self.program = program
    }

    var name: LocalizedStringResource { LocalizedStringResource(stringLiteral: "App \(id.rawValue)") }
    var bundleIDs: [String] { [bundle] }
    var supportsNewTab: Bool { tabs }
    func matches(env: [String: String]) -> Bool { program != nil && env["TERM_PROGRAM"] == program }
    func capture(env: [String: String], pid: Int32?, tty: String?) -> TerminalLocator? { nil }
    func attemptFocus(_ locator: TerminalLocator, context: any AdapterContext) async throws(TerminalFocusError)
        -> FocusResult
    { .appOnly }

    func open(
        argv: [String], cwd: URL?, typedText: String?, mode: TerminalOpenMode, context: any AdapterContext
    ) async throws -> OpenTabOutcome {
        lock.withLock { _modes.append(mode) }
        return .running
    }
}

struct InstalledSet: InstalledAppChecking {
    let installed: Set<String>
    func isInstalled(bundleID: String) -> Bool { installed.contains(bundleID) }
}

@MainActor @Suite("Ask AI terminal choice")
struct AskTerminalTests {
    let home: URL
    let file: URL
    static let claude = URL(fileURLWithPath: "/opt/bin/claude")

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vigie-askterm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        file = home.appendingPathComponent("a.swift")
        try Data().write(to: file)
    }

    struct Harness {
        let module: AgentsSessionsModule
        let notifier: RecordingNotifier
        let warp: ModeTerminal
        let ghostty: ModeTerminal
        let iterm: ModeTerminal
        let apple: ModeTerminal
        let clipboard: RecordingClipboard
    }

    func start(_ settings: [String: any SettingValue] = [:], installed: [String] = []) async throws -> Harness {
        let warp = ModeTerminal("warp", tabs: true, program: "WarpTerminal")
        let ghostty = ModeTerminal("ghostty", tabs: true, program: "ghostty")
        let iterm = ModeTerminal("iterm", tabs: true, program: "iTerm.app")
        let apple = ModeTerminal("terminal", tabs: false, program: "Apple_Terminal")
        let notifier = RecordingNotifier()
        let clipboard = RecordingClipboard()
        let context = FakeModuleContext(
            settings: settings, notifier: notifier, clipboard: clipboard,
            executables: PathResolver(paths: ["claude": Self.claude]))
        let ids = installed.isEmpty ? ["com.example.terminal"] : installed.map { "com.example.\($0)" }
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([LaunchAdapter()]),
            terminals: TerminalAdapters([warp, ghostty, iterm, apple]), liveness: FakeLiveness(),
            homeDirectory: home, installedApps: InstalledSet(installed: Set(ids)))
        try await module.start(context: context)
        return Harness(
            module: module, notifier: notifier, warp: warp, ghostty: ghostty, iterm: iterm, apple: apple,
            clipboard: clipboard)
    }

    func drop(_ harness: Harness) async -> DropResult {
        await harness.module.askZone.handler(DropPayload(urls: [file], modifiers: [], source: .dropDisplay))
    }

    // MARK: Resolution

    @Test("auto without a session picks the first installed in order: Warp, Ghostty, iTerm2, Terminal.app")
    func autoStableOrder() async throws {
        #expect(
            try await start(installed: ["warp", "ghostty", "iterm", "terminal"]).module.resolveAskTerminal().adapter?.id
                == "warp")
        #expect(
            try await start(installed: ["ghostty", "iterm", "terminal"]).module.resolveAskTerminal().adapter?.id
                == "ghostty")
        #expect(try await start(installed: ["iterm", "terminal"]).module.resolveAskTerminal().adapter?.id == "iterm")
        #expect(try await start(installed: ["terminal"]).module.resolveAskTerminal().adapter?.id == "terminal")
        // Nothing installed at all still ends on Terminal.app.
        #expect(try await start(installed: ["other"]).module.resolveAskTerminal().adapter?.id == "terminal")
    }

    @Test("auto prefers the terminal of the most recently active session")
    func autoRecentSession() async throws {
        let h = try await start(["terminal": "auto"], installed: ["warp", "iterm", "terminal"])
        let t = TerminalSelectionTests.now
        h.module.apply(
            [.sessionStart(TerminalSelectionTests.context("a", program: "Apple_Terminal", at: t), model: nil)], now: t)
        h.module.apply(
            [.sessionStart(TerminalSelectionTests.context("b", program: "iTerm.app", at: t + 60), model: nil)],
            now: t + 60)
        #expect(h.module.resolveAskTerminal().adapter?.id == "iterm")
        // A recent terminal that is no longer installed is skipped.
        let gone = try await start(installed: ["warp", "terminal"])
        gone.module.apply(
            [.sessionStart(TerminalSelectionTests.context("b", program: "iTerm.app", at: t), model: nil)], now: t)
        #expect(gone.module.resolveAskTerminal().adapter?.id == "warp")
    }

    @Test("an explicit installed terminal wins over everything")
    func explicit() async throws {
        let h = try await start(["terminal": "ghostty"], installed: ["warp", "ghostty", "terminal"])
        let resolved = h.module.resolveAskTerminal()
        #expect(resolved.adapter?.id == "ghostty")
        #expect(resolved.unavailable == nil)
    }

    @Test("an explicit terminal that is not installed falls back to auto and posts a setup problem")
    func notInstalledFallsBack() async throws {
        let h = try await start(["terminal": "iterm"], installed: ["warp", "terminal"])
        let result = await drop(h)
        #expect(h.warp.modes == [.tab])
        #expect(h.iterm.modes.isEmpty)
        guard case .accepted = result else {
            Issue.record("expected accepted")
            return
        }
        let events = h.notifier.events.filter { $0.dedupeKey == AgentsSessionsModule.askTerminalDedupeKey }
        #expect(events.count == 1)
        #expect(events.first?.kind == AgentsSessionsModule.setupProblemKind)
        #expect(events.first?.title.contains("App iterm") == true)
        // A second drop does not post it again; fixing the setting resolves it.
        _ = await drop(h)
        #expect(h.notifier.events.filter { $0.dedupeKey == AgentsSessionsModule.askTerminalDedupeKey }.count == 1)
        try await h.module.settings?.set("warp", for: "terminal")
        _ = await drop(h)
        #expect(h.notifier.resolvedCount == 1)
    }

    @Test("an unknown terminal id also falls back with the setup problem")
    func unknownID() async throws {
        let h = try await start(["terminal": "kitty"], installed: ["terminal"])
        _ = await drop(h)
        #expect(h.apple.modes == [.window])
        #expect(h.notifier.events.contains { $0.dedupeKey == AgentsSessionsModule.askTerminalDedupeKey })
    }

    // MARK: Window or tab

    @Test("a terminal with tabs follows ask_open_in; tab is the default")
    func tabCapable() async throws {
        let unset = try await start(["terminal": "warp"], installed: ["warp"])
        _ = await drop(unset)
        #expect(unset.warp.modes == [.tab])
        let window = try await start(["terminal": "warp", "ask_open_in": "window"], installed: ["warp"])
        _ = await drop(window)
        #expect(window.warp.modes == [.window])
        let tab = try await start(["terminal": "iterm", "ask_open_in": "tab"], installed: ["iterm"])
        _ = await drop(tab)
        #expect(tab.iterm.modes == [.tab])
    }

    @Test("a terminal without tabs ignores tab and always opens a window")
    func noTabs() async throws {
        let h = try await start(["terminal": "terminal", "ask_open_in": "tab"], installed: ["terminal"])
        _ = await drop(h)
        #expect(h.apple.modes == [.window])
    }

    @Test("an unreadable ask_open_in value means tab")
    func garbageOpenIn() async throws {
        let h = try await start(["terminal": "ghostty", "ask_open_in": "sideways"], installed: ["ghostty"])
        #expect(h.module.askOpenIn == .tab)
        _ = await drop(h)
        #expect(h.ghostty.modes == [.tab])
    }

    // MARK: Old config

    @Test("a config without the new keys loads: auto and tab")
    func oldConfig() async throws {
        let h = try await start(installed: ["terminal"])
        #expect(h.module.terminalSetting == "auto")
        #expect(h.module.askOpenIn == .tab)
        #expect(h.module.preferredTerminal == "terminal")
        let descriptors = AgentsSessionsModule.staticManifest.settings
        #expect(descriptors.first { $0.key == "terminal" }?.kind == .string(default: "auto"))
        #expect(descriptors.first { $0.key == "terminal" }?.scope == .local)
        #expect(
            descriptors.first { $0.key == "ask_open_in" }?.kind
                == .enumeration(options: ["window", "tab"], default: "tab"))
        #expect(descriptors.first { $0.key == "ask_open_in" }?.scope == .synced)
    }

    @Test("the Settings model offers Automatic plus installed terminals, and Open in only with tab support")
    func settingsModel() async throws {
        let h = try await start(["terminal": "terminal"], installed: ["warp", "terminal"])
        let model = AskTerminalSettingsModel(module: h.module)
        #expect(model.choices.map(\.id) == ["auto", "warp", "terminal"])
        #expect(!model.showsOpenIn)
        let auto = try await start(installed: ["warp", "terminal"])
        let autoModel = AskTerminalSettingsModel(module: auto.module)
        #expect(autoModel.showsOpenIn, "auto resolves to Warp, which has tabs")
        let missing = try await start(["terminal": "iterm"], installed: ["terminal"])
        #expect(AskTerminalSettingsModel(module: missing.module).choices.last?.id == "iterm")
    }

    @Test("every Ask AI setting shows in the Shelf pane, with the same key and scope")
    func askSettingsLiveInTheShelfPane() async throws {
        let descriptors = AgentsSessionsModule.staticManifest.settings
        let ask = ["ask_default_agent", "ask_cwd", "ask_alt_cwd", "ask_open_in", "terminal"]
        for key in ask {
            #expect(descriptors.first { $0.key == key }?.settingsPane == "shelf", "\(key)")
        }
        #expect(descriptors.filter { $0.settingsPane != nil }.map(\.key).sorted() == ask.sorted())
        #expect(descriptors.first { $0.key == "ask_cwd" }?.scope == .synced)
        #expect(descriptors.first { $0.key == "terminal" }?.scope == .local)
        let h = try await start(installed: ["warp"])
        #expect(h.module.settingsView(hostedIn: "shelf") != nil)
        #expect(h.module.settingsView(hostedIn: "calendar") == nil)
    }
}
