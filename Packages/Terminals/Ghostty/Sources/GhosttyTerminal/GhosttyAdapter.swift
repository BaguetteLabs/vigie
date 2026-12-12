import AgentKit
import Foundation

/// Ghostty support (SPEC §7.1.1, Story 5.5, `docs/decisions/spike-ghostty-focus.md`). Ghostty puts no terminal id
/// in the child env, so the session is found over Ghostty's AppleScript dictionary by its working directory; the
/// terminal id found is then cached. Confirmed live on 2026-12-04 (see `MANUAL-TEST.md`).
public struct GhosttyAdapter: PermissionReportingTerminalAdapter {
    public static let bundleID = "com.mitchellh.ghostty"

    /// Whether the manual check in the spike record confirmed the behavior. Confirmed live on 2026-12-04.
    public static let decisionConfirmed = true

    /// The Settings › Agents line describing Ghostty's focus level.
    public static var focusLevelStatement: LocalizedStringResource {
        decisionConfirmed
            ? L10n.resource("ghostty.focus.statement") : L10n.resource("ghostty.focus.statementUnverified")
    }

    /// Locator field keys (spike record, "What `capture` stores").
    public enum Field {
        public static let bundleID = "bundleID"
        /// The session's working directory: the lookup key.
        public static let cwd = "cwd"
        /// Diagnostic only; also keys the terminal id cache.
        public static let tty = "tty"
    }

    public let id: TerminalID = "ghostty"
    public var name: LocalizedStringResource { L10n.resource("ghostty.adapter.name") }
    public let bundleIDs = [GhosttyAdapter.bundleID]
    public var requiredPermissions: Set<Permission> { [.automation(bundleID: Self.bundleID)] }

    private let scripts: any AppleScriptRunning
    private let activator: any AppActivating
    private let cache = TerminalIDCache()

    public init(
        scripts: any AppleScriptRunning = NSAppleScriptRunner(),
        activator: any AppActivating = WorkspaceAppActivator()
    ) {
        self.scripts = scripts
        self.activator = activator
    }

    public func matches(env: [String: String]) -> Bool {
        if env["TERM_PROGRAM"] == "ghostty" { return true }
        if let dir = env["GHOSTTY_RESOURCES_DIR"], !dir.isEmpty { return true }
        return false
    }

    public func capture(env: [String: String], pid: Int32?, tty: String?) -> TerminalLocator? {
        capture(env: env, pid: pid, tty: tty, cwd: nil)
    }

    /// Pure: stores the session cwd (the event's, else `PWD`), the bundle id and the tty. nil without a cwd.
    public func capture(env: [String: String], pid: Int32?, tty: String?, cwd: URL?) -> TerminalLocator? {
        guard matches(env: env) else { return nil }
        let directory = cwd?.path ?? env["PWD"]
        guard let directory, !directory.isEmpty else { return nil }
        var fields: [String: String] = [Field.cwd: directory]
        fields[Field.bundleID] = env["__CFBundleIdentifier"].flatMap(Self.validBundleID) ?? Self.bundleID
        if let tty = tty.flatMap(TTY.normalized) { fields[Field.tty] = tty }
        return TerminalLocator(terminalID: id, fields: fields)
    }

    // MARK: Focus

    /// What the scripts return.
    enum Output {
        static let ok = "ok"
        static let notRunning = "notrunning"
        static let found = "found"
        static let notFound = "notfound"
    }

    /// One Ghostty terminal (split pane) from the listing script.
    struct Terminal: Equatable {
        let id: String
        let windowID: String
        let tabID: String
        let workingDirectory: String
    }

    public func attemptFocus(_ locator: TerminalLocator, context: any AdapterContext) async throws(TerminalFocusError)
        -> FocusResult
    {
        let bundle = locator.fields[Field.bundleID].flatMap(Self.validBundleID) ?? Self.bundleID
        let wanted = locator.fields[Field.cwd].map(Self.normalizedDirectory)
        let key = locator.fields[Field.tty].flatMap(TTY.normalized) ?? wanted
        let cachedID = await key.asyncFlatMap { await cache.id(for: $0) }
        func fallback(_ script: String) async -> FocusResult {
            let result = await activateApp(bundle)
            Self.logOutcome(context, script: script, level: result, activation: "requested")
            return result
        }
        guard wanted != nil || cachedID != nil else { return await fallback("no-key") }

        let listing: String?
        do {
            listing = try await scripts.run(source: Self.listScript(bundleID: bundle))
        } catch let error as AppleScriptError where error.isPermissionDenied {
            context.log.notice("Ghostty refused Apple Events (\(error.number))")
            _ = await activateApp(bundle)
            Self.logOutcome(context, script: "denied", level: nil, activation: "requested")
            throw .permissionRequired(.automation(bundleID: Self.bundleID))
        } catch {
            // Includes AppleScript turned off (`macos-applescript = false`) and Ghostty before 1.3.
            let number = (error as? AppleScriptError)?.number
            context.log.error(
                "Ghostty listing script failed: appleScriptError=\(number.map(String.init) ?? "none", privacy: .public) \(String(describing: error), privacy: .public)"
            )
            return await fallback("list-failed")
        }
        guard let listing else { return await fallback("list-empty") }
        if listing == Output.notRunning {
            Self.logOutcome(context, script: Output.notRunning, level: .failed(reason: ""), activation: "none")
            return .failed(reason: "Ghostty is not running")
        }
        guard let (frontWindow, terminals) = Self.parseListing(listing) else {
            context.log.notice(
                "ghostty listing unparsed: \(Self.listingShape(listing), privacy: .public) appleScriptError=none")
            return await fallback("list-unparsed")
        }

        let target: Terminal
        let exact: Bool
        if let cachedID, let hit = terminals.first(where: { $0.id == cachedID }) {
            (target, exact) = (hit, true)
        } else {
            let hits = terminals.filter { Self.normalizedDirectory($0.workingDirectory) == wanted }
            switch hits.count {
            case 0:
                context.log.notice("ghostty listing: terminals=\(terminals.count, privacy: .public) matches=0")
                if let key { await cache.forget(key) }
                return await fallback("no-match")
            case 1:
                (target, exact) = (hits[0], true)
            default:
                // Ambiguous: the window of the frontmost match, else of the first.
                (target, exact) = (hits.first { $0.windowID == frontWindow } ?? hits[0], false)
            }
        }

        do {
            let source =
                exact
                ? Self.focusScript(bundleID: bundle, terminalID: target.id)
                : Self.windowScript(bundleID: bundle, windowID: target.windowID, tabID: target.tabID)
            let output = try await scripts.run(source: source)
            guard output == Output.found else {
                if let key { await cache.forget(key) }
                return await fallback(output ?? "no-output")
            }
        } catch let error as AppleScriptError where error.isPermissionDenied {
            context.log.notice("Ghostty refused Apple Events (\(error.number))")
            _ = await activateApp(bundle)
            Self.logOutcome(context, script: "denied", level: nil, activation: "requested")
            throw .permissionRequired(.automation(bundleID: Self.bundleID))
        } catch {
            context.log.error("Ghostty focus script failed: \(String(describing: error), privacy: .public)")
            if let key { await cache.forget(key) }
            return await fallback("script-failed")
        }
        if exact, let key { await cache.store(target.id, for: key) }
        // The script selected the tab and raised the window: one cooperative activation after it, without
        // `raiseAllWindows`, so the app comes forward without reordering that window.
        _ = await activateApp(bundle, options: [.cooperative])
        let result: FocusResult = exact ? .exact : .appOnly
        Self.logOutcome(context, script: Output.found, level: result, activation: "requested")
        return result
    }

    // MARK: Ask AI

    /// Ghostty 1.3's dictionary has `new tab` and `new window`: Ask AI can open either.
    public var supportsNewTab: Bool { true }

    public func openTab(argv: [String], cwd: URL?, typedText: String?, context: any AdapterContext) async throws
        -> OpenTabOutcome
    {
        try await open(argv: argv, cwd: cwd, typedText: typedText, mode: .tab, context: context)
    }

    /// Opens a tab (or window) in `cwd` and types the quoted command plus Return as its `initial input`, so the
    /// user's login shell (PATH, aliases) runs it and the tab stays open when the agent exits
    /// (`docs/decisions/ask-ai-terminal.md`). `typedText` is ignored: Ghostty is not ``supportsTypedText``.
    /// Throws `permissionRequired` when Automation is denied (after activating the app).
    public func open(
        argv: [String], cwd: URL?, typedText: String?, mode: TerminalOpenMode, context: any AdapterContext
    ) async throws -> OpenTabOutcome {
        let source = Self.openScript(
            bundleID: Self.bundleID, command: ShellQuote.commandLine(argv: argv, cwd: nil), cwd: cwd, mode: mode)
        do {
            _ = try await scripts.run(source: source)
            return .running
        } catch let error as AppleScriptError where error.isPermissionDenied {
            context.log.notice("Ghostty refused Apple Events (\(error.number))")
            _ = await activateApp(Self.bundleID)
            throw TerminalFocusError.permissionRequired(.automation(bundleID: Self.bundleID))
        } catch let error as AppleScriptError {
            // The number only: the message can hold the script, hence a path. The caller reports it.
            context.log.error("Ghostty open script failed: appleScriptError=\(error.number, privacy: .public)")
            throw error
        }
    }

    /// Built from the dictionary (`sdef /Applications/Ghostty.app`, checked 2026-12-12): `new surface configuration
    /// from <record>` returns a `surface configuration` (record type with `initial working directory` and `initial
    /// input`); `new window with configuration <cfg>`; `new tab in <window> with configuration <cfg>` (the target
    /// is the `in` parameter, a window, not a direct parameter). A tab opens in the front window, or a window when
    /// none is open.
    static func openScript(bundleID: String, command: String, cwd: URL?, mode: TerminalOpenMode) -> String {
        var fields: [String] = []
        if let cwd { fields.append("initial working directory:\(AppleScriptText.literal(cwd.path))") }
        fields.append("initial input:\(AppleScriptText.literal(command)) & return")
        let record = "{" + fields.joined(separator: ", ") + "}"
        let opening: [String] =
            switch mode {
            case .tab:
                [
                    "if (count of windows) is 0 then",
                    "    new window with configuration cfg",
                    "else",
                    "    new tab in front window with configuration cfg",
                    "end if",
                ]
            case .window:
                ["new window with configuration cfg"]
            }
        let body =
            [#"activate"#, "set cfg to new surface configuration from \(record)"] + opening
        return
            ([#"tell application id "\#(bundleID)""#] + body.map { "    " + $0 } + ["end tell"])
            .joined(separator: "\n")
    }

    /// Activation runs after the script finished. The default is the app-level fallback (all windows, cooperative).
    private func activateApp(
        _ bundle: String, options: AppActivationOptions = [.cooperative, .raiseAllWindows]
    ) async -> FocusResult {
        let ids = bundle == Self.bundleID ? bundleIDs : [bundle] + bundleIDs
        let activated = await activator.activate(bundleIDs: ids, options: options)
        return activated ? .appOnly : .failed(reason: "Ghostty is not available")
    }

    /// One diagnostic line per focus attempt: no path, no id, only the script outcome, the level and whether the
    /// app activation was requested (`log stream --predicate 'category == "ghostty" OR category == "agents.sessions"'`).
    private static func logOutcome(
        _ context: any AdapterContext, script: String, level: FocusResult?, activation: String
    ) {
        let category: String =
            switch level {
            case .exact: "exact"
            case .appOnly: "appOnly"
            case .failed: "failed"
            case nil: "permission"
            }
        let (script, activation) = (script as String, activation as String)
        context.log.notice(
            """
            ghostty focus: script=\(script, privacy: .public) level=\(category, privacy: .public) \
            activation=\(activation, privacy: .public)
            """)
    }

    // MARK: Scripts

    /// Lists every terminal: `ok<TAB>front window id`, then one `terminal id<TAB>window id<TAB>tab id<TAB>working
    /// directory` line each, joined by LF. The dictionary has no tab-of-terminal relation, so it walks the tabs of
    /// each window, then the terminals of each tab. Returns `notrunning` without sending an Apple Event when
    /// Ghostty is closed (never launches it).
    ///
    /// The separators are built from `ASCII character` BEFORE the `tell`: inside `tell application "Ghostty"` the
    /// word `tab` is Ghostty's CLASS name, and `"ok" & tab` yields the text "oktab" (a class coerces to its name).
    /// That made the first line `oktab<id>`, never `ok`, so the listing never parsed (live log 2026-12-04:
    /// `script=list-unparsed`). Loop variables avoid every dictionary term. Each id and directory read sits in its own
    /// `try`; a missing value becomes an empty field.
    static func listScript(bundleID: String) -> String {
        """
        -- vigie-ghostty-list
        if application id "\(bundleID)" is not running then return "\(Output.notRunning)"
        set colSep to ASCII character 9
        set rowSep to ASCII character 10
        set out to "\(Output.ok)" & colSep
        tell application id "\(bundleID)"
            try
                set out to out & (id of front window as text)
            end try
            repeat with aWindow in windows
                set winID to ""
                try
                    set winID to (id of aWindow) as text
                end try
                repeat with aTab in tabs of aWindow
                    set tabID to ""
                    try
                        set tabID to (id of aTab) as text
                    end try
                    repeat with aTerm in terminals of aTab
                        try
                            set termID to (id of aTerm) as text
                            set termDir to ""
                            try
                                set termDir to (working directory of aTerm) as text
                            end try
                            set out to out & rowSep & termID & colSep & winID & colSep & tabID & colSep & termDir
                        end try
                    end repeat
                end repeat
            end repeat
        end tell
        return out
        """
    }

    /// Exact focus. `focus` alone focuses the pane but leaves its window on another tab (live test 2026-12-03), so
    /// it finds the tab holding the terminal, selects it, raises its window, then focuses the pane, in that order.
    /// Returns `notfound` when the terminal is gone. (Loop variables differ from the listing's: tests tell the two
    /// scripts apart by `repeat with w in windows`.)
    static func focusScript(bundleID: String, terminalID: String) -> String {
        let literal = AppleScriptText.literal(terminalID)
        return """
            tell application id "\(bundleID)"
                repeat with aWindow in windows
                    repeat with aTab in tabs of aWindow
                        if (count of (terminals of aTab whose id is \(literal))) > 0 then
                            select tab aTab
                            activate window aWindow
                            focus terminal id \(literal)
                            return "\(Output.found)"
                        end if
                    end repeat
                end repeat
                return "\(Output.notFound)"
            end tell
            """
    }

    /// Window-level focus (ambiguous directory): selects the match's tab, then raises its window.
    static func windowScript(bundleID: String, windowID: String, tabID: String) -> String {
        let window = AppleScriptText.literal(windowID)
        let tab = AppleScriptText.literal(tabID)
        return """
            tell application id "\(bundleID)"
                set theWindow to first window whose id is \(window)
                select tab (first tab of theWindow whose id is \(tab))
                activate window theWindow
                return "\(Output.found)"
            end tell
            """
    }

    /// Splits on CRLF, CR or LF (AppleScript joins with whatever the script used; `return` is CR).
    static func lines(of text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Tolerant: any line ending, blank lines ignored, a row needs only a terminal id, a window id and a tab id
    /// (a missing directory, or the text `missing value`, becomes an empty directory).
    static func parseListing(_ text: String) -> (frontWindow: String, terminals: [Terminal])? {
        let lines = lines(of: text)
        guard let header = lines.first else { return nil }
        let head = header.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        guard head.first.map({ $0.trimmingCharacters(in: .whitespaces) }) == Output.ok else { return nil }
        let front = head.count > 1 ? String(head[1]).trimmingCharacters(in: .whitespaces) : ""
        let terminals = lines.dropFirst().compactMap { line -> Terminal? in
            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3, !parts[0].isEmpty, !parts[2].isEmpty else { return nil }
            var directory = parts.count > 3 ? parts[3] : ""
            if directory == "missing value" { directory = "" }
            return Terminal(id: parts[0], windowID: parts[1], tabID: parts[2], workingDirectory: directory)
        }
        return (front, terminals)
    }

    /// The shape of an unparsed listing, never its text (it holds directory names): byte length, line count, and
    /// the field count of the first five lines.
    static func listingShape(_ text: String) -> String {
        let lines = lines(of: text)
        let fields = lines.prefix(5).map { String($0.split(separator: "\t", omittingEmptySubsequences: false).count) }
        let startsOk = lines.first.map { $0.hasPrefix(Output.ok) } ?? false
        return
            "bytes=\(text.utf8.count) lines=\(lines.count) fields=[\(fields.joined(separator: ","))] startsWithOk=\(startsOk)"
    }

    // MARK: Helpers

    /// A path, or a `file://` URL as Ghostty may report it: symlinks resolved (`/var` vs `/private/var`), no
    /// trailing slash.
    static func normalizedDirectory(_ raw: String) -> String {
        let url: URL
        if raw.hasPrefix("file://"), let parsed = URL(string: raw) {
            url = URL(fileURLWithPath: parsed.path)
        } else {
            url = URL(fileURLWithPath: raw)
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Only a plausible bundle id reaches a script.
    static func validBundleID(_ raw: String) -> String? {
        guard raw.lowercased().hasPrefix("com.mitchellh.ghostty"), raw.count <= 64,
            raw.unicodeScalars.allSatisfy({
                $0.properties.isASCIIHexDigit || ("a"..."z").contains($0) || ("A"..."Z").contains($0)
                    || ("0"..."9").contains($0) || $0 == "." || $0 == "-"
            })
        else { return nil }
        return raw
    }
}

/// Remembers the terminal id found for a session (keyed by tty, else cwd) so the next Focus tries it first. The
/// locator is persisted by the session store and has no write-back path for adapters, so the cache lives in memory.
actor TerminalIDCache {
    private var ids: [String: String] = [:]
    func id(for key: String) -> String? { ids[key] }
    func store(_ id: String, for key: String) { ids[key] = id }
    func forget(_ key: String) { ids[key] = nil }
}

extension Optional {
    fileprivate func asyncFlatMap<T>(_ transform: (Wrapped) async -> T?) async -> T? {
        guard let self else { return nil }
        return await transform(self)
    }
}

/// tty path validation.
enum TTY {
    static func normalized(_ raw: String) -> String? {
        let name = raw.hasPrefix("/dev/") ? String(raw.dropFirst("/dev/".count)) : raw
        guard !name.isEmpty, name.count <= 32,
            name.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) })
        else { return nil }
        return "/dev/\(name)"
    }
}

enum L10n {
    static func resource(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, bundle: .atURL(Bundle.module.bundleURL))
    }
}
