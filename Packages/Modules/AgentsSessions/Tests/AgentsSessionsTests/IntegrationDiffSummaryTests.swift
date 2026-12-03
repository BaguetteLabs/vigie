import Foundation
import ModuleKit
import Testing

@testable import AgentsSessions

@Suite("Integration diff summary")
struct IntegrationDiffSummaryTests {
    private static let events = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "SubagentStop",
        "SessionEnd",
    ]

    private static func hook(_ command: String) -> String {
        #"{ "hooks": [{ "type": "command", "command": "\#(command)" }] }"#
    }

    /// A Claude Code-like settings file: one user hook on `Stop`, and Vigie's hook on every event when `managed`.
    private static func settings(managed: Bool) -> String {
        var members: [String] = []
        for event in events.sorted() {
            var groups: [String] = []
            if event == "Stop" { groups.append(hook("/usr/bin/say secret-token-123")) }
            if managed { groups.append(hook("/Users/test/.local/bin/vigie hook claude")) }
            if !groups.isEmpty { members.append(#""\#(event)": [\#(groups.joined(separator: ", "))]"#) }
        }
        return #"{"model": "opus", "hooks": {\#(members.joined(separator: ", "))}}"#
    }

    private static func change(
        old: String, new: String, unified: String, existed: Bool = true
    ) -> IntegrationFileChange {
        let diff = ConfigDiff(
            path: URL(fileURLWithPath: "/Users/test/.claude/settings.json"), baseHash: existed ? "x" : nil,
            oldText: old, newText: new, summary: "Add Vigie hooks")
        return IntegrationFileChange(diff: diff, unifiedDiff: unified, stale: false)
    }

    private static func unified(added: Int, removed: Int) -> String {
        var lines = ["--- a/settings.json", "+++ b/settings.json", "@@ -1,3 +1,3 @@", " context"]
        lines += (0..<removed).map { "-old \($0)" }
        lines += (0..<added).map { "+new \($0)" }
        return lines.joined(separator: "\n")
    }

    @Test("A long Claude Code-like diff gets a summary: events, kept entries, line counts")
    func longDiff() {
        let file = Self.change(
            old: Self.settings(managed: false), new: Self.settings(managed: true),
            unified: Self.unified(added: 60, removed: 0))
        let summary = IntegrationDiffSummary(file: file)
        #expect(!summary.isShort)
        #expect(summary.events == Self.events.sorted())
        #expect(summary.addedEntries == 8)
        #expect(summary.removedEntries == 0)
        #expect(summary.keptEntries == 1)
        #expect(summary.addedLines == 60)
        #expect(summary.removedLines == 0)
        #expect(!summary.createsFile)
    }

    @Test("Only the events whose entries changed are named")
    func onlyChangedEvents() {
        let old = #"{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "a"}]}]}}"#
        let new =
            #"{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "a"}]}], "SessionStart": [{"hooks": [{"type": "command", "command": "b"}]}]}}"#
        let summary = IntegrationDiffSummary(
            file: Self.change(old: old, new: new, unified: Self.unified(added: 3, removed: 0)))
        #expect(summary.events == ["SessionStart"])
        #expect(summary.keptEntries == 1)
    }

    @Test("A removal counts removed entries and keeps the user's")
    func removal() {
        let summary = IntegrationDiffSummary(
            file: Self.change(
                old: Self.settings(managed: true), new: Self.settings(managed: false),
                unified: Self.unified(added: 0, removed: 40)))
        #expect(summary.addedEntries == 0)
        #expect(summary.removedEntries == 8)
        #expect(summary.keptEntries == 1)
    }

    @Test("The summary carries no command and no value from the file")
    func noSecrets() {
        let summary = IntegrationDiffSummary(
            file: Self.change(
                old: Self.settings(managed: false), new: Self.settings(managed: true),
                unified: Self.unified(added: 60, removed: 0)))
        let printed = String(describing: summary)
        #expect(!printed.contains("secret-token-123"))
        #expect(!printed.contains("vigie hook"))
    }

    @Test("A short diff stays inline, a diff of exactly the limit too, one more line does not")
    func inlineThreshold() {
        let limit = IntegrationDiffSummary.inlineMaxChangedLines
        let atLimit = IntegrationDiffSummary(
            file: Self.change(old: "a", new: "b", unified: Self.unified(added: limit - 2, removed: 2)))
        #expect(atLimit.changedLines == limit)
        #expect(atLimit.isShort)
        let over = IntegrationDiffSummary(
            file: Self.change(old: "a", new: "b", unified: Self.unified(added: limit - 1, removed: 2)))
        #expect(!over.isShort)
        let codex = IntegrationDiffSummary(
            file: Self.change(old: "", new: "notify = [\"vigie\"]\n", unified: Self.unified(added: 2, removed: 0)))
        #expect(codex.isShort)
    }

    @Test("Header lines are not counted, and a text that is not hooks JSON has no events")
    func headersAndPlainText() {
        let summary = IntegrationDiffSummary(
            file: Self.change(
                old: "a = 1\n", new: "a = 1\nnotify = []\n",
                unified: "--- /dev/null\n+++ b/config.toml\n@@ -1 +1,2 @@\n a = 1\n+notify = []", existed: false))
        #expect(summary.addedLines == 1)
        #expect(summary.removedLines == 0)
        #expect(summary.events.isEmpty)
        #expect(summary.keptEntries == nil)
        #expect(summary.createsFile)
    }

    @Test("An empty diff has no changed line")
    func emptyDiff() {
        let summary = IntegrationDiffSummary(file: Self.change(old: "", new: "", unified: ""))
        #expect(summary.changedLines == 0)
        #expect(summary.isShort)
    }
}
