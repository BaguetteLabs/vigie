import Foundation
import ModuleKit

/// A short, plain-language reading of one agent config change, computed from its diff alone (Story 17.1 fix,
/// 2026-12-03). A long diff (Claude Code: one block per hook event) does not fit the onboarding window, so the
/// confirmation shows this summary and a button to the full diff; a short one (Codex) stays inline.
///
/// Pure: it reads only `IntegrationFileChange`, and it never carries a command, an argument or an env value, only
/// event names and counts.
struct IntegrationDiffSummary: Equatable, Sendable {
    /// A diff of at most this many changed lines (added plus removed) is shown inline, as it always was.
    static let inlineMaxChangedLines = 8

    /// `+` lines of the unified diff, headers excluded.
    let addedLines: Int
    /// `-` lines of the unified diff, headers excluded.
    let removedLines: Int
    /// Hook events whose entries changed, sorted by name. Empty when the file is not a hooks JSON file.
    let events: [String]
    /// Hook entries present in the new text and not in the old one, over `events`.
    let addedEntries: Int
    /// Hook entries present in the old text and not in the new one, over `events`.
    let removedEntries: Int
    /// Hook entries of the old text that stay. Nil when the file is not a hooks JSON file.
    let keptEntries: Int?
    /// The target does not exist yet: there is no previous file to back up.
    let createsFile: Bool

    var changedLines: Int { addedLines + removedLines }
    /// The diff fits the window as it is.
    var isShort: Bool { changedLines <= Self.inlineMaxChangedLines }

    init(file: IntegrationFileChange) {
        var added = 0
        var removed = 0
        var inHunks = false
        for line in file.unifiedDiff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") {
                inHunks = true
            } else if inHunks, line.hasPrefix("+") {
                added += 1
            } else if inHunks, line.hasPrefix("-") {
                removed += 1
            }
        }
        addedLines = added
        removedLines = removed
        createsFile = file.diff.baseHash == nil
        let hooks = Self.hookCounts(file.diff.oldText, file.diff.newText)
        if let hooks {
            events = hooks.changed.sorted()
            addedEntries = hooks.added
            removedEntries = hooks.removed
            keptEntries = hooks.kept
        } else {
            events = []
            addedEntries = 0
            removedEntries = 0
            keptEntries = nil
        }
    }

    private struct HookCounts {
        var changed: [String] = []
        var added = 0
        var removed = 0
        var kept = 0
    }

    /// Per event, how many hook entries each text holds. Nil unless a text parses as an object with a `hooks`
    /// object (the Claude Code settings shape).
    private static func hookCounts(_ oldText: String, _ newText: String) -> HookCounts? {
        let old = hooksSection(oldText)
        let new = hooksSection(newText)
        guard old != nil || new != nil else { return nil }
        let oldHooks = old ?? [:]
        let newHooks = new ?? [:]
        var counts = HookCounts()
        for event in Set(oldHooks.keys).union(newHooks.keys) {
            let before = entryCount(oldHooks[event])
            let after = entryCount(newHooks[event])
            counts.kept += min(before, after)
            guard before != after else { continue }
            counts.changed.append(event)
            counts.added += max(after - before, 0)
            counts.removed += max(before - after, 0)
        }
        return counts
    }

    private static func hooksSection(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return root["hooks"] as? [String: Any]
    }

    /// The hook entries of one event: the `hooks` members of each matcher group.
    private static func entryCount(_ groups: Any?) -> Int {
        guard let groups = groups as? [Any] else { return 0 }
        return groups.reduce(0) { total, group in
            total + (((group as? [String: Any])?["hooks"] as? [Any])?.count ?? 0)
        }
    }
}
