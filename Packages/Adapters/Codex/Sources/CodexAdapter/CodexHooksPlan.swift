import AgentKit
import CryptoKit
import Foundation

/// Plans the native hook edits for one Codex home (SPEC §8.3, AD-22). Documented, not live-verified: the shapes come
/// from the Codex hooks documentation (`Tests/Fixtures/hooks-documented/README.md`). Pure apart from reading the
/// files through the injected reader; never writes (`IntegrationInstaller` applies the diffs).
///
/// Codex reads its hooks from `hooks.json` OR from `[[hooks.<Event>]]` tables in `config.toml`, never both. The plan
/// follows the user's choice:
/// - `config.toml` already defines hooks → the entries are appended there as `[[hooks.<Event>]]` +
///   `[[hooks.<Event>.hooks]]` tables (an inline `[hooks]` table or `hooks.X = …` keys are refused: Vigie cannot
///   append to them safely);
/// - otherwise `hooks.json` (created when absent);
/// - both define hooks → `CodexAdapterError.hooksInTwoPlaces`, nothing is changed.
/// `[hooks.state…]` tables (where Codex may remember what the user trusted) do not count as hook definitions.
///
/// A managed entry is identified only by its exact command (`IntegrationInputs.hookCommand(for:)`). Install adds one
/// entry to each of ``CodexAdapter/hookEvents`` that lacks it; remove deletes only entries with that exact command
/// (and the group each one leaves empty), in both files. Every other key, entry and key order is kept.
struct CodexHooksPlan {
    let configURL: URL
    let hooksURL: URL
    let command: String
    let reader: any ConfigFileReader

    enum Target: Equatable {
        case json
        case toml
    }

    /// One file as read: its text and hash (both nil when it does not exist).
    struct Source {
        let text: String
        let hash: String?
    }

    // MARK: Target

    func target() throws -> Target {
        let config = try readConfig()
        let configDefines = try Self.definesHooks(in: config.text, path: configURL.path)
        guard let json = try readHooksFile() else { return configDefines ? .toml : .json }
        let jsonDefines = !(try rootMembers(of: json)).filter { $0.key == "hooks" }.isEmpty
        if configDefines && jsonDefines {
            throw CodexAdapterError.hooksInTwoPlaces(first: hooksURL.path, second: configURL.path)
        }
        return configDefines ? .toml : .json
    }

    // MARK: hooks.json

    func jsonInstall() throws -> ConfigDiff? {
        let current = try readJSON()
        var hooks = try hooksSection(of: current.root)
        var added = 0
        for event in CodexAdapter.hookEvents {
            let index = hooks.firstIndex { $0.key == event }
            var groups: [OrderedJSON] = []
            if let index {
                guard case .array(let existing) = hooks[index].value else { throw invalidHooks(hooksURL) }
                groups = existing
            }
            guard !groups.contains(where: containsManagedHook) else { continue }
            groups.append(managedGroup)
            added += 1
            if let index {
                hooks[index].value = .array(groups)
            } else {
                hooks.append((event, .array(groups)))
            }
        }
        guard added > 0 else { return nil }
        return jsonDiff(
            current, root: replacingHooks(in: current.root, with: hooks), summary: installSummary(added, hooksURL))
    }

    func jsonRemove() throws -> ConfigDiff? {
        let current = try readJSON()
        guard current.baseHash != nil else { return nil }
        let hooks = try hooksSection(of: current.root)
        var removed = 0
        var events: [(key: String, value: OrderedJSON)] = []
        for (event, value) in hooks {
            guard case .array(let groups) = value else {
                events.append((event, value))
                continue
            }
            var kept: [OrderedJSON] = []
            var changed = false
            for group in groups {
                guard case .object(var members) = group,
                    let hooksIndex = members.firstIndex(where: { $0.key == "hooks" }),
                    case .array(let entries) = members[hooksIndex].value
                else {
                    kept.append(group)
                    continue
                }
                let remaining = entries.filter { !isManagedHook($0) }
                guard remaining.count < entries.count else {
                    kept.append(group)
                    continue
                }
                removed += entries.count - remaining.count
                changed = true
                if !remaining.isEmpty {
                    members[hooksIndex].value = .array(remaining)
                    kept.append(.object(members))
                }
            }
            if !changed {
                events.append((event, value))
            } else if !kept.isEmpty {
                events.append((event, .array(kept)))
            }
        }
        guard removed > 0 else { return nil }
        let summary = String(
            format: String(localized: "codex.plan.hooks.remove.summary", bundle: .module), displayPath(hooksURL))
        return jsonDiff(current, root: replacingHooks(in: current.root, with: events), summary: summary)
    }

    // MARK: config.toml

    func readConfig() throws -> Source {
        guard let data = try reader.read(configURL) else { return Source(text: "", hash: nil) }
        let text = String(decoding: data, as: UTF8.self)
        return Source(text: text, hash: Self.hash(data))
    }

    /// `text` with the missing managed tables appended, and how many were added.
    func tomlInstalling(into text: String) throws -> (text: String, added: Int) {
        let lines = text.components(separatedBy: "\n")
        let present = Set(managedSubTables(in: lines).map(\.event))
        var out = text
        var added = 0
        for event in CodexAdapter.hookEvents where !present.contains(event) {
            if !out.isEmpty {
                if !out.hasSuffix("\n") { out += "\n" }
                out += "\n"
            }
            out += block(for: event)
            added += 1
        }
        return (out, added)
    }

    /// `text` without the managed tables (each with the empty `[[hooks.<Event>]]` header above it and one blank
    /// line before that), and how many were removed.
    func tomlRemoving(from text: String) -> (text: String, removed: Int) {
        var lines = text.components(separatedBy: "\n")
        var removed = 0
        // Bottom to top, so earlier indices stay valid.
        for table in managedSubTables(in: lines).reversed() {
            var start = table.header
            if start > 0, let group = Self.header(of: lines[start - 1]), group.isSubTable(of: table.event) {
                start -= 1
            }
            if start > 0, lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty { start -= 1 }
            lines.removeSubrange(start...table.lastBodyLine)
            removed += 1
        }
        return (lines.joined(separator: "\n"), removed)
    }

    func tomlDiff(old: Source, newText: String, summary: String) -> ConfigDiff {
        ConfigDiff(path: configURL, baseHash: old.hash, oldText: old.text, newText: newText, summary: summary)
    }

    // MARK: TOML tables (line based)

    private struct TableHeader {
        let path: [String]
        let isArray: Bool

        func isSubTable(of event: String) -> Bool { path == ["hooks", event] && isArray }
    }

    private struct ManagedTable {
        let event: String
        /// Index of the `[[hooks.<Event>.hooks]]` line.
        let header: Int
        /// Index of the last non-blank line of its body (the header itself for an empty body).
        let lastBodyLine: Int
    }

    private func block(for event: String) -> String {
        """
        [[hooks.\(event)]]
        [[hooks.\(event).hooks]]
        type = "command"
        command = \(TOMLTopLevel.quoted(command))

        """
    }

    /// The `[[hooks.<Event>.hooks]]` tables whose body is exactly Vigie's `type` and `command` lines.
    private func managedSubTables(in lines: [String]) -> [ManagedTable] {
        var result: [ManagedTable] = []
        let commandLine = "command = \(TOMLTopLevel.quoted(command))"
        var index = 0
        while index < lines.count {
            guard let header = Self.header(of: lines[index]), header.isArray, header.path.count == 3,
                header.path[0] == "hooks", header.path[2] == "hooks", CodexAdapter.hookEvents.contains(header.path[1])
            else {
                index += 1
                continue
            }
            var body: [(Int, String)] = []
            var next = index + 1
            while next < lines.count, Self.header(of: lines[next]) == nil {
                let trimmed = lines[next].trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { body.append((next, trimmed)) }
                next += 1
            }
            if body.count == 2, body[0].1 == #"type = "command""#, body[1].1 == commandLine {
                result.append(ManagedTable(event: header.path[1], header: index, lastBodyLine: body[1].0))
            }
            index = next
        }
        return result
    }

    /// The table a `[…]` or `[[…]]` line opens, or nil for any other line.
    private static func header(of line: String) -> TableHeader? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") else { return nil }
        let isArray = trimmed.hasPrefix("[[")
        let open = isArray ? 2 : 1
        let closer = isArray ? "]]" : "]"
        var path: [String] = []
        var part = ""
        var quote: Character?
        var index = trimmed.index(trimmed.startIndex, offsetBy: open)
        while index < trimmed.endIndex {
            let character = trimmed[index]
            if let open = quote {
                if character == open { quote = nil } else { part.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if trimmed[index...].hasPrefix(closer) {
                path.append(part.trimmingCharacters(in: .whitespaces))
                return path.contains("") ? nil : TableHeader(path: path, isArray: isArray)
            } else if character == "." {
                path.append(part.trimmingCharacters(in: .whitespaces))
                part = ""
            } else {
                part.append(character)
            }
            index = trimmed.index(after: index)
        }
        return nil
    }

    /// True when `text` defines hooks in a form Vigie can append to. Throws for a form it cannot (an inline
    /// `[hooks]` table with keys, a plain `[hooks.<Event>]` table, `hooks…` keys at the top level) and for a file
    /// that is not readable TOML at the top level.
    static func definesHooks(in text: String, path: String) throws -> Bool {
        guard let toml = try? TOMLTopLevel(text) else { throw CodexAdapterError.invalidConfig(path: path) }
        if toml.entries.contains(where: { $0.key == "hooks" || $0.key.hasPrefix("hooks.") }) {
            throw CodexAdapterError.invalidHooks(path: path)
        }
        let lines = text.components(separatedBy: "\n")
        var defines = false
        for (index, line) in lines.enumerated() {
            guard let header = header(of: line), header.path.first == "hooks" else { continue }
            if header.path.count == 1 {
                // A plain `[hooks]` table is fine while it holds no key (its children are separate tables).
                var next = index + 1
                while next < lines.count, Self.header(of: lines[next]) == nil {
                    let trimmed = lines[next].trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty, !trimmed.hasPrefix("#") { throw CodexAdapterError.invalidHooks(path: path) }
                    next += 1
                }
            } else if header.path[1] == "state" {
                continue
            } else if header.isArray {
                defines = true
            } else {
                throw CodexAdapterError.invalidHooks(path: path)
            }
        }
        return defines
    }

    // MARK: Shape of a managed command

    /// True for any Vigie hook command for Codex, whatever build's CLI path: `<…/vigie or …/vigie-dev> hook codex`.
    /// Used to tell "hooks are installed" without knowing the CLI path (``CodexAdapter/limitations``).
    static func isVigieCommand(_ command: String) -> Bool {
        let suffix = " hook \(CodexAdapter.agentID.rawValue)"
        guard command.hasSuffix(suffix) else { return false }
        var program = String(command.dropLast(suffix.count))
        if program.hasPrefix("'"), program.hasSuffix("'"), program.count >= 2 {
            program = String(program.dropFirst().dropLast())
        }
        let name = program.split(separator: "/").last.map(String.init) ?? program
        return name == "vigie" || name == "vigie-dev"
    }

    /// True when the hooks file or `config.toml` already holds a Vigie hook command for Codex.
    static func hasVigieHooks(hooksText: String?, configText: String?) -> Bool {
        if let hooksText, case .object(let root)? = try? OrderedJSON.parse(hooksText),
            case .object(let hooks)? = root.first(where: { $0.key == "hooks" })?.value
        {
            for (_, value) in hooks {
                guard case .array(let groups) = value else { continue }
                for group in groups {
                    guard case .array(let entries) = group["hooks"] else { continue }
                    if entries.contains(where: { $0["command"]?.stringValue.map(isVigieCommand) == true }) {
                        return true
                    }
                }
            }
        }
        guard let configText else { return false }
        var inHookTable = false
        for line in configText.components(separatedBy: "\n") {
            if let header = header(of: line) {
                inHookTable =
                    header.isArray && header.path.count == 3 && header.path[0] == "hooks"
                    && header.path[2] == "hooks"
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard inHookTable, trimmed.hasPrefix("command"), let equals = trimmed.firstIndex(of: "=") else { continue }
            let value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { continue }
            let unescaped = String(value.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            if isVigieCommand(unescaped) { return true }
        }
        return false
    }

    // MARK: JSON helpers

    private struct JSONCurrent {
        let oldText: String
        let baseHash: String?
        let root: [(key: String, value: OrderedJSON)]
    }

    private func invalidHooks(_ url: URL) -> CodexAdapterError { .invalidHooks(path: url.path) }

    private func displayPath(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

    private var managedGroup: OrderedJSON {
        .object([("hooks", .array([.object([("type", .string("command")), ("command", .string(command))])]))])
    }

    private func isManagedHook(_ entry: OrderedJSON) -> Bool { entry["command"]?.stringValue == command }

    private func containsManagedHook(_ group: OrderedJSON) -> Bool {
        guard case .array(let entries) = group["hooks"] else { return false }
        return entries.contains(where: isManagedHook)
    }

    private func readHooksFile() throws -> String? {
        try reader.read(hooksURL).map { String(decoding: $0, as: UTF8.self) }
    }

    private func rootMembers(of text: String) throws -> [(key: String, value: OrderedJSON)] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        guard case .object(let root) = try? OrderedJSON.parse(text) else { throw invalidHooks(hooksURL) }
        return root
    }

    private func readJSON() throws -> JSONCurrent {
        guard let data = try reader.read(hooksURL) else { return JSONCurrent(oldText: "", baseHash: nil, root: []) }
        let text = String(decoding: data, as: UTF8.self)
        return JSONCurrent(oldText: text, baseHash: Self.hash(data), root: try rootMembers(of: text))
    }

    private func hooksSection(of root: [(key: String, value: OrderedJSON)]) throws -> [(
        key: String, value: OrderedJSON
    )] {
        guard let value = root.first(where: { $0.key == "hooks" })?.value else { return [] }
        guard case .object(let hooks) = value else { throw invalidHooks(hooksURL) }
        return hooks
    }

    private func replacingHooks(
        in root: [(key: String, value: OrderedJSON)], with hooks: [(key: String, value: OrderedJSON)]
    ) -> [(key: String, value: OrderedJSON)] {
        var root = root
        if let index = root.firstIndex(where: { $0.key == "hooks" }) {
            root[index].value = .object(hooks)
        } else {
            root.append(("hooks", .object(hooks)))
        }
        return root
    }

    private func jsonDiff(_ current: JSONCurrent, root: [(key: String, value: OrderedJSON)], summary: String)
        -> ConfigDiff
    {
        let trailingNewline = current.oldText.isEmpty || current.oldText.hasSuffix("\n")
        let newText = OrderedJSON.object(root).serialized() + (trailingNewline ? "\n" : "")
        return ConfigDiff(
            path: hooksURL, baseHash: current.baseHash, oldText: current.oldText, newText: newText, summary: summary)
    }

    func installSummary(_ count: Int, _ url: URL) -> String {
        String(format: String(localized: "codex.plan.hooks.install.summary", bundle: .module), count, displayPath(url))
    }

    func removeSummary(_ url: URL) -> String {
        String(format: String(localized: "codex.plan.hooks.remove.summary", bundle: .module), displayPath(url))
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
