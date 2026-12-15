import AgentKit
import CryptoKit
import Foundation

/// Plans the status line bridge edit to one Claude Code `settings.json` (`docs/decisions/plan-usage-statusline.md`,
/// AD-22). Pure apart from reading the file through the injected reader; never writes.
///
/// Claude Code takes one `statusLine` entry, `{"type": "command", "command": "…"}`. Install:
/// - no entry: adds one running `<cli> statusline --account <id>`;
/// - the user's own command: replaces only that entry's `command` with `<cli> statusline --account <id> --then
///   '<original>'`, so their status line keeps working. Other members of the entry (`padding`, …) stay;
/// - already this build's bridge, or another Vigie build's: no change (empty plan).
/// Remove puts the wrapped command back byte for byte (decoded from the wrapper itself), or deletes an entry the
/// bridge alone made. Every other key, entry and key order is kept. A file that is not a JSON object, or a
/// `statusLine` that is not an object with a string `command`, is refused: nothing is written.
struct ClaudeStatusLinePlan {
    let settingsURL: URL
    let account: AccountID
    let inputs: IntegrationInputs
    let reader: any ConfigFileReader

    private typealias Members = [(key: String, value: OrderedJSON)]
    private static let key = "statusLine"

    private struct Current {
        let oldText: String
        let baseHash: String?
        let root: Members
    }

    func install() throws -> [ConfigDiff] {
        let current = try read()
        var root = current.root
        guard let index = root.firstIndex(where: { $0.key == Self.key }) else {
            let entry = OrderedJSON.object([
                ("type", .string("command")), ("command", .string(inputs.statusLineCommand(account: account))),
            ])
            root.append((Self.key, entry))
            return [diff(current, root: root, summaryKey: "claude.statusline.install.summary")]
        }
        var (members, command) = try entry(root[index].value)
        switch inputs.statusLineBridge(of: command, account: account) {
        case .managed, .other:
            return []
        case .notManaged:
            let wrapped = inputs.statusLineCommand(account: account, wrapping: command)
            members = replacingCommand(in: members, with: wrapped)
            root[index].value = .object(members)
            return [diff(current, root: root, summaryKey: "claude.statusline.wrap.summary")]
        }
    }

    func remove() throws -> [ConfigDiff] {
        let current = try read()
        guard current.baseHash != nil, let index = current.root.firstIndex(where: { $0.key == Self.key }) else {
            return []
        }
        var root = current.root
        var (members, command) = try entry(root[index].value)
        guard case .managed(let original) = inputs.statusLineBridge(of: command, account: account) else { return [] }
        if let original {
            members = replacingCommand(in: members, with: original)
            root[index].value = .object(members)
        } else {
            root.remove(at: index)
        }
        return [diff(current, root: root, summaryKey: "claude.statusline.remove.summary")]
    }

    // MARK: Helpers

    private var invalid: ClaudeAdapterError { .invalidSettings(path: settingsURL.path) }

    private var displayPath: String { (settingsURL.path as NSString).abbreviatingWithTildeInPath }

    /// The members and the `command` of a `statusLine` value; throws unless it is an object holding a string
    /// `command` (and no other `type` than `command`).
    private func entry(_ value: OrderedJSON) throws -> (Members, String) {
        guard case .object(let members) = value,
            let command = members.first(where: { $0.key == "command" })?.value.stringValue
        else { throw invalid }
        if let type = members.first(where: { $0.key == "type" })?.value, type.stringValue != "command" { throw invalid }
        return (members, command)
    }

    private func replacingCommand(in members: Members, with command: String) -> Members {
        members.map { $0.key == "command" ? ($0.key, .string(command)) : $0 }
    }

    private func read() throws -> Current {
        guard let data = try reader.read(settingsURL) else {
            return Current(oldText: "", baseHash: nil, root: [])
        }
        let text = String(decoding: data, as: UTF8.self)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Current(oldText: text, baseHash: hash, root: [])
        }
        guard case .object(let root) = try? OrderedJSON.parse(text) else { throw invalid }
        return Current(oldText: text, baseHash: hash, root: root)
    }

    /// Keeps the file's trailing-newline convention; a new file ends with one.
    private func diff(_ current: Current, root: Members, summaryKey: String.LocalizationValue) -> ConfigDiff {
        let trailingNewline = current.oldText.isEmpty || current.oldText.hasSuffix("\n")
        let newText = OrderedJSON.object(root).serialized() + (trailingNewline ? "\n" : "")
        let summary = String(format: String(localized: summaryKey, bundle: .module), displayPath)
        return ConfigDiff(
            path: settingsURL, baseHash: current.baseHash, oldText: current.oldText, newText: newText,
            summary: summary)
    }
}
