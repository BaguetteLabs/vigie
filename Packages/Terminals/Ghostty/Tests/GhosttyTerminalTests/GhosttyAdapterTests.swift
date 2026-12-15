import AgentKit
import Foundation
import Testing
import os

@testable import GhosttyTerminal

// MARK: - Fakes

/// Answers each script by its kind: the listing script, then the focus or window script.
actor FakeScripts: AppleScriptRunning {
    private(set) var sources: [String] = []
    private(set) var listing: Result<String?, AppleScriptError>
    let action: Result<String?, AppleScriptError>

    init(
        listing: Result<String?, AppleScriptError>,
        action: Result<String?, AppleScriptError> = .success("found")
    ) {
        self.listing = listing
        self.action = action
    }

    func run(source: String) async throws -> String? {
        sources.append(source)
        return try (source.contains("vigie-ghostty-list") ? listing : action).get()
    }

    func setListing(_ value: Result<String?, AppleScriptError>) { listing = value }

    var actions: [String] { sources.filter { !$0.contains("vigie-ghostty-list") } }
}

actor FakeActivator: AppActivating {
    private(set) var calls: [[String]] = []
    private(set) var options: [AppActivationOptions] = []
    /// How many scripts had run when each activation happened (proves activation comes after the script).
    private(set) var scriptsRunAtActivation: [Int] = []
    let available: Bool
    let scripts: FakeScripts?

    init(available: Bool = true, watching scripts: FakeScripts? = nil) {
        self.available = available
        self.scripts = scripts
    }

    func activate(bundleIDs: [String]) async -> Bool {
        await activate(bundleIDs: bundleIDs, options: [])
    }

    func activate(bundleIDs: [String], options: AppActivationOptions) async -> Bool {
        calls.append(bundleIDs)
        self.options.append(options)
        scriptsRunAtActivation.append(await scripts?.sources.count ?? 0)
        return available
    }
}

struct NoSecrets: SecretStore {
    func read(_ key: String) async throws -> String? { nil }
    func write(_ value: String?, for key: String) async throws {}
}

struct NoExecutables: ExecutableResolver {
    func resolve(_ name: String) async -> URL? { nil }
}

struct NoHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

func makeContext() -> AdapterContextBox {
    AdapterContextBox(
        settings: DefaultsReadOnlySettings(descriptors: []), secrets: NoSecrets(), executables: NoExecutables(),
        http: NoHTTP(), log: Logger(subsystem: "fr.baguettelabs.vigie.tests", category: "ghostty"))
}

/// A listing: header with the front window id, then `terminal<TAB>window<TAB>tab<TAB>directory` rows. The tab id
/// is `<window>-tab` unless the row names it.
func listing(front: String = "w1", _ rows: [(String, String, String)]) -> String {
    listing(front: front, tabbed: rows.map { ($0.0, $0.1, "\($0.1)-tab", $0.2) })
}

func listing(front: String = "w1", tabbed rows: [(String, String, String, String)]) -> String {
    (["ok\t\(front)"] + rows.map { "\($0.0)\t\($0.1)\t\($0.2)\t\($0.3)" }).joined(separator: "\n")
}

/// True when `needles` occur in `text` in this order.
func occurInOrder(_ text: String, _ needles: [String]) -> Bool {
    var rest = text[...]
    for needle in needles {
        guard let found = rest.range(of: needle) else { return false }
        rest = rest[found.upperBound...]
    }
    return true
}

func locator(cwd: String = "/Users/me/app", tty: String? = nil) -> TerminalLocator {
    var fields = ["cwd": cwd, "bundleID": "com.mitchellh.ghostty"]
    if let tty { fields["tty"] = tty }
    return TerminalLocator(terminalID: "ghostty", fields: fields)
}

let denied = AppleScriptError(number: -1743, message: "Not authorized")

// MARK: - Tests

@Suite struct GhosttyAdapterTests {
    @Test func identity() {
        let adapter = GhosttyAdapter(scripts: FakeScripts(listing: .success(nil)), activator: FakeActivator())
        #expect(adapter.id == "ghostty")
        #expect(adapter.bundleIDs == ["com.mitchellh.ghostty"])
        #expect(adapter.requiredPermissions == [.automation(bundleID: "com.mitchellh.ghostty")])
        #expect(String(localizedEnglish: adapter.name) == "Ghostty")
        #expect(String(localizedEnglish: GhosttyAdapter.focusLevelStatement).hasPrefix("Ghostty: exact terminal"))
        #expect(GhosttyAdapter.decisionConfirmed)
        #expect(!String(localizedEnglish: GhosttyAdapter.focusLevelStatement).contains("unverified"))
    }

    @Test func matchesTermProgramOrResourcesDir() {
        let adapter = GhosttyAdapter()
        #expect(adapter.matches(env: ["TERM_PROGRAM": "ghostty"]))
        #expect(adapter.matches(env: ["GHOSTTY_RESOURCES_DIR": "/Applications/Ghostty.app/Contents/Resources/ghostty"]))
        #expect(!adapter.matches(env: ["TERM_PROGRAM": "iTerm.app"]))
        #expect(!adapter.matches(env: ["GHOSTTY_RESOURCES_DIR": ""]))
        #expect(!adapter.matches(env: [:]))
    }

    @Test func captureUsesEventCwdThenPWDWithoutScripts() async {
        let scripts = FakeScripts(listing: .success(nil))
        let activator = FakeActivator()
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        let env = ["TERM_PROGRAM": "ghostty", "PWD": "/from/env", "__CFBundleIdentifier": "com.mitchellh.ghostty"]

        let fromEvent = adapter.capture(env: env, pid: 7, tty: "ttys004", cwd: URL(fileURLWithPath: "/from/event"))
        #expect(
            fromEvent?.fields == ["cwd": "/from/event", "bundleID": "com.mitchellh.ghostty", "tty": "/dev/ttys004"])
        #expect(adapter.capture(env: env, pid: nil, tty: nil, cwd: nil)?.fields["cwd"] == "/from/env")
        #expect(adapter.capture(env: env, pid: nil, tty: nil)?.fields["cwd"] == "/from/env")
        // No directory, or not Ghostty: nothing to look up.
        #expect(adapter.capture(env: ["TERM_PROGRAM": "ghostty"], pid: nil, tty: nil, cwd: nil) == nil)
        #expect(adapter.capture(env: ["PWD": "/x"], pid: nil, tty: nil, cwd: URL(fileURLWithPath: "/x")) == nil)
        // An odd bundle id never reaches a script.
        let odd = ["TERM_PROGRAM": "ghostty", "PWD": "/x", "__CFBundleIdentifier": "evil\" & quit"]
        #expect(adapter.capture(env: odd, pid: nil, tty: nil)?.fields["bundleID"] == "com.mitchellh.ghostty")

        #expect(await scripts.sources.isEmpty)
        #expect(await activator.calls.isEmpty)
    }

    @Test func uniqueCwdMatchFocusesTheTerminalExactly() async {
        let scripts = FakeScripts(
            listing: .success(listing([("t1", "w1", "/Users/me/other"), ("t2", "w2", "/Users/me/app")])))
        let activator = FakeActivator()
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)

        #expect(await adapter.focus(locator(), context: makeContext()) == .exact)
        let actions = await scripts.actions
        #expect(actions.count == 1)
        #expect(actions.first?.contains("focus terminal id \"t2\"") == true)
        #expect(await activator.calls == [["com.mitchellh.ghostty"]])
    }

    @Test func exactFocusRunsTheScriptThenActivatesOnceCooperativelyWithoutRaisingAllWindows() async {
        let scripts = FakeScripts(listing: .success(listing([("t2", "w2", "/Users/me/app")])))
        let activator = FakeActivator(watching: scripts)
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)

        #expect(await adapter.focus(locator(), context: makeContext()) == .exact)
        #expect(await scripts.sources.count == 2)
        #expect(await activator.calls == [["com.mitchellh.ghostty"]])
        #expect(await activator.options == [.cooperative])
        #expect(await activator.scriptsRunAtActivation == [2])
    }

    @Test func appLevelFallbackActivatesCooperativelyAndRaisesAllWindows() async {
        let scripts = FakeScripts(listing: .success(listing([("t1", "w1", "/Users/me/other")])))
        let activator = FakeActivator(watching: scripts)
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        #expect(await adapter.focus(locator(), context: makeContext()) == .appOnly)
        #expect(await activator.options == [[.cooperative, .raiseAllWindows]])
        #expect(await activator.scriptsRunAtActivation == [1])
    }

    @Test func permissionDeniedActivatesThenThrows() async {
        let scripts = FakeScripts(listing: .failure(denied))
        let activator = FakeActivator(watching: scripts)
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        await #expect(throws: TerminalFocusError.permissionRequired(.automation(bundleID: "com.mitchellh.ghostty"))) {
            try await adapter.attemptFocus(locator(), context: makeContext())
        }
        #expect(await activator.calls == [["com.mitchellh.ghostty"]])
        #expect(await activator.options == [[.cooperative, .raiseAllWindows]])
        #expect(await activator.scriptsRunAtActivation == [1])
    }

    @Test func cwdIsComparedAfterSymlinksTrailingSlashAndFileURL() async throws {
        // A real directory, so the symlink resolution has something to resolve (`/var` vs `/private/var`).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ghostty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.resolvingSymlinksInPath().path
        let linked = "/private" + real == dir.path ? real : dir.path
        for reported in [real + "/", "file://" + real, linked, real] {
            let scripts = FakeScripts(listing: .success(listing([("t9", "w1", reported)])))
            let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())
            #expect(await adapter.focus(locator(cwd: dir.path), context: makeContext()) == .exact)
        }
    }

    @Test func cachedIDIsTriedFirstEvenAfterCd() async {
        let scripts = FakeScripts(listing: .success(listing([("t2", "w2", "/Users/me/app")])))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())
        let located = locator(tty: "/dev/ttys004")
        #expect(await adapter.focus(located, context: makeContext()) == .exact)

        // The pane `cd`s elsewhere and another pane now holds the old directory.
        await scripts.setListing(
            .success(listing([("t2", "w2", "/Users/me/elsewhere"), ("t3", "w1", "/Users/me/app")])))
        #expect(await adapter.focus(located, context: makeContext()) == .exact)
        let actions = await scripts.actions
        #expect(actions.count == 2)
        #expect(actions.allSatisfy { $0.contains("focus terminal id \"t2\"") })
    }

    @Test func staleCachedIDFallsBackToTheCwdSearch() async {
        let scripts = FakeScripts(listing: .success(listing([("t2", "w2", "/Users/me/app")])))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())
        let located = locator(tty: "/dev/ttys004")
        #expect(await adapter.focus(located, context: makeContext()) == .exact)

        await scripts.setListing(.success(listing([("t7", "w1", "/Users/me/app")])))
        #expect(await adapter.focus(located, context: makeContext()) == .exact)
        #expect(await scripts.actions.last?.contains("focus terminal id \"t7\"") == true)
    }

    @Test func ambiguousCwdFocusesTheFrontWindowAtWindowLevel() async {
        let scripts = FakeScripts(
            listing: .success(listing(front: "w2", [("t1", "w1", "/Users/me/app"), ("t2", "w2", "/Users/me/app")])))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())

        #expect(await adapter.focus(locator(), context: makeContext()) == .appOnly)
        let actions = await scripts.actions
        #expect(actions.count == 1)
        #expect(actions.first?.contains("activate window") == true)
        #expect(actions.first?.contains("\"w2\"") == true)
        #expect(actions.first?.contains("\"w2-tab\"") == true)
        #expect(actions.first?.contains("focus terminal") == false)
        // The frontmost match's tab is selected before its window is activated.
        #expect(occurInOrder(actions.first ?? "", ["select tab", "activate window"]))
    }

    @Test func terminalInANonSelectedTabSelectsTheTabBeforeRaisingTheWindowAndFocusing() async {
        let scripts = FakeScripts(
            listing: .success(
                listing(tabbed: [("t1", "w1", "tab1", "/Users/me/other"), ("t2", "w1", "tab2", "/Users/me/app")])))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())

        #expect(await adapter.focus(locator(), context: makeContext()) == .exact)
        let source = await scripts.actions.first ?? ""
        #expect(occurInOrder(source, ["select tab", "activate window", "focus terminal id \"t2\""]))
        #expect(source.contains("tabs of"))
        #expect(source.contains("notfound"))
    }

    @Test func cachedIDPathAlsoSelectsTheTab() async {
        let scripts = FakeScripts(
            listing: .success(listing(tabbed: [("t2", "w2", "tab5", "/Users/me/app")])))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())
        let located = locator(tty: "/dev/ttys004")
        #expect(await adapter.focus(located, context: makeContext()) == .exact)
        await scripts.setListing(.success(listing(tabbed: [("t2", "w2", "tab6", "/Users/me/elsewhere")])))
        #expect(await adapter.focus(located, context: makeContext()) == .exact)
        let actions = await scripts.actions
        #expect(actions.count == 2)
        for action in actions {
            #expect(occurInOrder(action, ["select tab", "activate window", "focus terminal id \"t2\""]))
        }
    }

    @Test func terminalGoneBeforeTheFocusScriptActivatesTheApp() async {
        let scripts = FakeScripts(
            listing: .success(listing([("t2", "w2", "/Users/me/app")])), action: .success("notfound"))
        let activator = FakeActivator()
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        #expect((try? await adapter.attemptFocus(locator(), context: makeContext())) == .appOnly)
        #expect(await activator.calls == [["com.mitchellh.ghostty"]])
    }

    @Test func ambiguousCwdWithoutFrontMatchUsesTheFirst() async {
        let scripts = FakeScripts(
            listing: .success(listing(front: "w9", [("t1", "w1", "/Users/me/app"), ("t2", "w2", "/Users/me/app")])))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())
        #expect(await adapter.focus(locator(), context: makeContext()) == .appOnly)
        #expect(await scripts.actions.first?.contains("\"w1\"") == true)
    }

    @Test func nothingMatchingActivatesTheAppOnly() async {
        let scripts = FakeScripts(listing: .success(listing([("t1", "w1", "/Users/me/other")])))
        let activator = FakeActivator()
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        #expect(await adapter.focus(locator(), context: makeContext()) == .appOnly)
        #expect(await scripts.actions.isEmpty)
        #expect(await activator.calls == [["com.mitchellh.ghostty"]])
    }

    @Test func ghosttyNotRunningFailsWithoutLaunchingIt() async {
        let scripts = FakeScripts(listing: .success("notrunning"))
        let activator = FakeActivator()
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        #expect(await adapter.focus(locator(), context: makeContext()) == .failed(reason: "Ghostty is not running"))
        #expect(await activator.calls.isEmpty)
        #expect(await scripts.actions.isEmpty)
        // The listing script checks `is not running` before it addresses Ghostty (no launch from a query).
        let source = GhosttyAdapter.listScript(bundleID: "com.mitchellh.ghostty")
        let guardRange = source.range(of: "is not running")
        let tellRange = source.range(of: "tell application id")
        #expect(guardRange != nil && tellRange != nil && guardRange!.lowerBound < tellRange!.lowerBound)
    }

    @Test func appleScriptDisabledOrOddOutputActivatesTheAppOnly() async {
        let failures: [Result<String?, AppleScriptError>] = [
            .failure(AppleScriptError(number: -10004, message: "AppleScript is disabled")),
            .success(nil), .success("weird"),
        ]
        for failure in failures {
            let activator = FakeActivator()
            let adapter = GhosttyAdapter(scripts: FakeScripts(listing: failure), activator: activator)
            #expect((try? await adapter.attemptFocus(locator(), context: makeContext())) == .appOnly)
            #expect(await activator.calls == [["com.mitchellh.ghostty"]])
        }
    }

    @Test func automationDeniedThrowsTheTypedPermissionErrorAfterActivating() async {
        let activator = FakeActivator()
        let adapter = GhosttyAdapter(scripts: FakeScripts(listing: .failure(denied)), activator: activator)
        await #expect(throws: TerminalFocusError.permissionRequired(.automation(bundleID: "com.mitchellh.ghostty"))) {
            try await adapter.attemptFocus(locator(), context: makeContext())
        }
        #expect(await activator.calls == [["com.mitchellh.ghostty"]])
        #expect(await adapter.focus(locator(), context: makeContext()) == .appOnly)
    }

    @Test func automationDeniedOnTheFocusCallAlsoThrows() async {
        let scripts = FakeScripts(listing: .success(listing([("t2", "w2", "/Users/me/app")])), action: .failure(denied))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator())
        await #expect(throws: TerminalFocusError.permissionRequired(.automation(bundleID: "com.mitchellh.ghostty"))) {
            try await adapter.attemptFocus(locator(), context: makeContext())
        }
    }

    @Test func focusScriptFailureFallsBackToTheApp() async {
        let scripts = FakeScripts(
            listing: .success(listing([("t2", "w2", "/Users/me/app")])),
            action: .failure(AppleScriptError(number: -1728, message: "Can't get terminal")))
        let activator = FakeActivator()
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        #expect((try? await adapter.attemptFocus(locator(), context: makeContext())) == .appOnly)
        #expect(await activator.calls == [["com.mitchellh.ghostty"]])
    }

    @Test func locatorWithoutAnythingToMatchSkipsScripts() async {
        let scripts = FakeScripts(listing: .success(listing([])))
        let adapter = GhosttyAdapter(scripts: scripts, activator: FakeActivator(available: false))
        let empty = TerminalLocator(terminalID: "ghostty", fields: [:])
        #expect(await adapter.focus(empty, context: makeContext()) == .failed(reason: "Ghostty is not available"))
        #expect(await scripts.sources.isEmpty)
    }

    @Test func parseListingReadsRowsAndRejectsOtherText() {
        let parsed = GhosttyAdapter.parseListing("ok\tw1\nt1\tw1\ttabA\t/a b\nbad line\nt2\tw2\ttabB\t/c")
        #expect(parsed?.frontWindow == "w1")
        #expect(parsed?.terminals.map(\.id) == ["t1", "t2"])
        #expect(parsed?.terminals.map(\.windowID) == ["w1", "w2"])
        #expect(parsed?.terminals.map(\.tabID) == ["tabA", "tabB"])
        #expect(parsed?.terminals.first?.workingDirectory == "/a b")
        #expect(GhosttyAdapter.parseListing("nope") == nil)
    }
}

// MARK: - Real-looking listing output

@Suite struct GhosttyListingParseTests {
    let rows = ["T1\tW1\tB1\t/Users/me/app", "T2\tW1\tB2\t/Users/me/My Project"]

    @Test(arguments: ["\n", "\r", "\r\n"])
    func anyLineEndingParses(_ eol: String) throws {
        let text = (["ok\tW1"] + rows).joined(separator: eol)
        let parsed = try #require(GhosttyAdapter.parseListing(text))
        #expect(parsed.frontWindow == "W1")
        #expect(parsed.terminals.map(\.id) == ["T1", "T2"])
        #expect(parsed.terminals[1].workingDirectory == "/Users/me/My Project")
        #expect(parsed.terminals[1].tabID == "B2")
    }

    @Test func trailingAndInteriorBlankLinesAreIgnored() throws {
        let text = "ok\tW1\r\r" + rows[0] + "\r\r\r"
        let parsed = try #require(GhosttyAdapter.parseListing(text))
        #expect(parsed.terminals.count == 1)
    }

    @Test func missingDirectoryStillParses() throws {
        for row in ["T1\tW1\tB1\tmissing value", "T1\tW1\tB1\t", "T1\tW1\tB1"] {
            let parsed = try #require(GhosttyAdapter.parseListing("ok\tW1\n" + row))
            #expect(parsed.terminals == [.init(id: "T1", windowID: "W1", tabID: "B1", workingDirectory: "")])
        }
    }

    @Test func emptyFrontWindowAndNoTerminalsParse() throws {
        let parsed = try #require(GhosttyAdapter.parseListing("ok\t"))
        #expect(parsed.frontWindow.isEmpty && parsed.terminals.isEmpty)
        #expect(GhosttyAdapter.parseListing("ok") != nil)
    }

    @Test func errorTextAndWrongHeadersDoNotParse() {
        #expect(GhosttyAdapter.parseListing("Can\u{2019}t make class tab into type text. (-1700)") == nil)
        #expect(GhosttyAdapter.parseListing("oktab\tW1\nT1\tW1\tB1\t/x") == nil)
        #expect(GhosttyAdapter.parseListing("") == nil)
        #expect(GhosttyAdapter.parseListing("\n\r\n") == nil)
    }

    @Test func shapeNeverContainsTheText() {
        let text = (["ok\tW1"] + rows).joined(separator: "\r")
        let shape = GhosttyAdapter.listingShape(text)
        #expect(shape.contains("lines=3") && shape.contains("fields=[2,4,4]") && shape.contains("startsWithOk=true"))
        #expect(!shape.contains("Users") && !shape.contains("Project"))
        #expect(GhosttyAdapter.listingShape("boom").contains("startsWithOk=false"))
    }

    @Test func listScriptBuildsSeparatorsOutsideTheTellAndNeverUsesTheTabWord() throws {
        let source = GhosttyAdapter.listScript(bundleID: "com.mitchellh.ghostty")
        let tell = try #require(source.range(of: "tell application id"))
        let sep = try #require(source.range(of: "set colSep to ASCII character 9"))
        #expect(sep.lowerBound < tell.lowerBound)
        #expect(source.contains("ASCII character 10"))
        #expect(!source.contains("& tab ") && !source.contains("linefeed"))
    }

    @Test func unparsedListingActivatesTheAppOnly() async {
        let activator = FakeActivator()
        let scripts = FakeScripts(listing: .success("oktab\tW1\nT1\tW1\tB1\t/Users/me/app"))
        let adapter = GhosttyAdapter(scripts: scripts, activator: activator)
        #expect((try? await adapter.attemptFocus(locator(), context: makeContext())) == .appOnly)
    }
}
