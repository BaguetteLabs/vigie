import AgentKit
import CryptoKit
import Foundation

/// Plans the `notify` edit to one Codex `config.toml` (SPEC §8.3, AD-22, A71). Pure apart from reading the file
/// through the injected reader; never writes (`IntegrationInstaller` applies the diff).
///
/// Codex allows one `notify` program. The managed argv is exactly `[<cli path>, "hook", "codex"]`. Install:
/// - no `notify` (or an empty one): add it after the last top-level key, so it stays top-level;
/// - the managed argv, or a wrapper that starts with it: nothing to do;
/// - another program: nothing is changed silently (`CodexAdapterError.notifyConflict`); with `runBoth` the plan moves
///   that program into the wrapper `[<cli>, "hook", "codex", "--chain", <original argv>…]`.
///
/// Remove: deletes the managed entry, or puts a wrapper's original argv back exactly. Every other line is kept.
struct CodexNotifyPlan {
    static let key = "notify"
    static let chainFlag = "--chain"

    let configURL: URL
    let cliPath: String
    let runBoth: Bool
    let reader: any ConfigFileReader

    var managed: [String] { [cliPath, "hook", CodexAdapter.agentID.rawValue] }
    var wrapperPrefix: [String] { managed + [Self.chainFlag] }

    enum State: Equatable {
        case absent
        case managed
        case wrapped(original: [String])
        case foreign([String])
    }

    private struct Current {
        let text: String
        let hash: String?
        let toml: TOMLTopLevel
    }

    func state() throws -> State {
        classify(try read())
    }

    func install() throws -> [ConfigDiff] {
        let current = try read()
        switch classify(current) {
        case .managed, .wrapped:
            return []
        case .absent:
            let line = Self.line(managed)
            let text: String
            if let entry = current.toml.entry(Self.key) {
                text = replacing(entry, with: line, in: current)
            } else {
                text = inserting(line, in: current)
            }
            return [diff(current, newText: text, summaryKey: "codex.plan.install.summary")]
        case .foreign(let original):
            guard runBoth else {
                throw CodexAdapterError.notifyConflict(
                    program: Self.programName(original), manualLine: Self.line(wrapperPrefix + original))
            }
            guard let entry = current.toml.entry(Self.key) else { return [] }
            let text = replacing(entry, with: Self.line(wrapperPrefix + original), in: current)
            return [diff(current, newText: text, summaryKey: "codex.plan.runBoth.summary")]
        }
    }

    func remove() throws -> [ConfigDiff] {
        let current = try read()
        guard current.hash != nil, let entry = current.toml.entry(Self.key) else { return [] }
        switch classify(current) {
        case .managed:
            return [diff(current, newText: deleting(entry, in: current), summaryKey: "codex.plan.remove.summary")]
        case .wrapped(let original):
            let text = replacing(entry, with: Self.line(original), in: current)
            return [diff(current, newText: text, summaryKey: "codex.plan.restore.summary")]
        case .absent, .foreign:
            return []
        }
    }

    // MARK: Helpers

    static func line(_ argv: [String]) -> String { "\(key) = \(TOMLTopLevel.array(argv))" }

    /// The program's file name, the only part shown to the user.
    static func programName(_ argv: [String]) -> String {
        argv.first.map { ($0 as NSString).lastPathComponent } ?? ""
    }

    private func classify(_ current: Current) -> State {
        guard let entry = current.toml.entry(Self.key) else { return .absent }
        guard let argv = current.toml.strings(in: entry) else { return .foreign([]) }
        if argv.isEmpty { return .absent }
        if argv == managed { return .managed }
        if argv.starts(with: wrapperPrefix), argv.count > wrapperPrefix.count {
            return .wrapped(original: Array(argv.dropFirst(wrapperPrefix.count)))
        }
        return .foreign(argv)
    }

    private func read() throws -> Current {
        guard let data = try reader.read(configURL) else {
            return Current(text: "", hash: nil, toml: try TOMLTopLevel(""))
        }
        let text = String(decoding: data, as: UTF8.self)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard let toml = try? TOMLTopLevel(text) else {
            throw CodexAdapterError.invalidConfig(path: configURL.path)
        }
        return Current(text: text, hash: hash, toml: toml)
    }

    private func replacing(_ entry: TOMLTopLevel.Entry, with line: String, in current: Current) -> String {
        var text = current.text
        text.replaceSubrange(entry.range, with: line)
        return text
    }

    /// Deletes the entry's whole line(s), its indentation and newline included.
    private func deleting(_ entry: TOMLTopLevel.Entry, in current: Current) -> String {
        let text = current.text
        var start = entry.range.lowerBound
        while start > text.startIndex {
            let before = text.index(before: start)
            guard text[before] == " " || text[before] == "\t" else { break }
            start = before
        }
        var end = entry.range.upperBound
        while end < text.endIndex, text[end] != "\n" { end = text.index(after: end) }
        if end < text.endIndex { end = text.index(after: end) }
        var result = text
        result.removeSubrange(start..<end)
        return result
    }

    /// Adds the line right after the last top-level key (or first in the file when there is none), so it stays
    /// a top-level key and removing it gives the original text back.
    private func inserting(_ line: String, in current: Current) -> String {
        var text = current.text
        guard let last = current.toml.entries.last else { return line + "\n" + text }
        var at = last.range.upperBound
        while at < text.endIndex, text[at] != "\n" { at = text.index(after: at) }
        if at < text.endIndex {
            at = text.index(after: at)
        } else {
            text += "\n"
            at = text.endIndex
        }
        text.insert(contentsOf: line + "\n", at: at)
        return text
    }

    private func diff(_ current: Current, newText: String, summaryKey: String.LocalizationValue) -> ConfigDiff {
        let path = (configURL.path as NSString).abbreviatingWithTildeInPath
        let summary = String(format: String(localized: summaryKey, bundle: .module), path)
        return ConfigDiff(
            path: configURL, baseHash: current.hash, oldText: current.text, newText: newText, summary: summary)
    }
}
