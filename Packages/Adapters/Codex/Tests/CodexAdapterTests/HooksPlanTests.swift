import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

/// The hooks part of the integration plan. Shapes are documented, not live-verified.
@Suite struct HooksPlanTests {
    static let home = URL(fileURLWithPath: "/Users/romain", isDirectory: true)
    static let configPath = "/Users/romain/.codex/config.toml"
    static let hooksPath = "/Users/romain/.codex/hooks.json"
    static let cli = "/Users/romain/.local/bin/vigie"
    static let inputs = IntegrationInputs(cliPath: cli, homeDirectory: home)
    static let notifyLine = #"notify = ["/Users/romain/.local/bin/vigie", "hook", "codex"]"#
    static let foreign = #"notify = ["/Applications/SomeOtherClient.app/Contents/MacOS/notify", "x"]"#

    static func adapter(config: String? = nil, hooks: String? = nil) -> CodexAdapter {
        var files: [String: String] = [:]
        if let config { files[configPath] = config }
        if let hooks { files[hooksPath] = hooks }
        return CodexAdapter(fileReader: MemoryFiles(files: files), homeDirectory: home)
    }

    static func install(config: String? = nil, hooks: String? = nil) async throws -> [ConfigDiff] {
        try await adapter(config: config, hooks: hooks).integrationPlan(context: makeContext(), inputs: inputs)
    }

    static func remove(config: String? = nil, hooks: String? = nil) async throws -> [ConfigDiff] {
        try await adapter(config: config, hooks: hooks).removalPlan(context: makeContext(), inputs: inputs)
    }

    static func commands(_ text: String) throws -> [String: [String]] {
        let root = try OrderedJSON.parse(text)
        guard case .object(let hooks)? = root["hooks"] else { return [:] }
        var result: [String: [String]] = [:]
        for member in hooks {
            guard case .array(let groups) = member.value else { continue }
            var found: [String] = []
            for group in groups {
                guard case .array(let entries)? = group["hooks"] else { continue }
                found += entries.compactMap { $0["command"]?.stringValue }
            }
            result[member.key] = found
        }
        return result
    }

    // MARK: Install

    @Test func freshInstallAddsNotifyAndCreatesHooksJSON() async throws {
        let plan = try await Self.install()
        #expect(plan.count == 2)
        #expect(plan[0].path.path == Self.configPath)
        #expect(plan[0].newText == Self.notifyLine + "\n")
        let hooks = plan[1]
        #expect(hooks.path.path == Self.hooksPath)
        #expect(hooks.baseHash == nil)
        let commands = try Self.commands(hooks.newText)
        #expect(Set(commands.keys) == Set(CodexAdapter.hookEvents))
        for event in CodexAdapter.hookEvents { #expect(commands[event] == ["\(Self.cli) hook codex"]) }
    }

    @Test func existingHooksJSONKeepsOtherHooksAndKeys() async throws {
        let old = """
            {
              "other": 1,
              "hooks": {
                "Stop": [
                  {
                    "hooks": [
                      { "type": "command", "command": "/usr/local/bin/mine" }
                    ]
                  }
                ],
                "PreCompact": []
              }
            }
            """
        let diff = try #require(try await Self.install(config: Self.notifyLine + "\n", hooks: old).first)
        #expect(diff.path.path == Self.hooksPath)
        #expect(diff.oldText == old)
        let commands = try Self.commands(diff.newText)
        #expect(commands["Stop"] == ["/usr/local/bin/mine", "\(Self.cli) hook codex"])
        #expect(commands["PreCompact"] == [])
        #expect(diff.newText.contains("\"other\": 1"))
    }

    @Test func installIsIdempotentInJSON() async throws {
        let plan = try await Self.install()
        let again = try await Self.install(config: plan[0].newText, hooks: plan[1].newText)
        #expect(again.isEmpty)
    }

    @Test func inlineHooksTablesGetTheEntriesAppendedAndOneDiffCoversNotifyToo() async throws {
        let old = """
            model = "gpt-5"

            [[hooks.Stop]]
            [[hooks.Stop.hooks]]
            type = "command"
            command = "/usr/local/bin/mine"

            [hooks.state."abc"]
            trusted_hash = "x"

            """
        let plan = try await Self.install(config: old)
        #expect(plan.count == 1)
        let diff = plan[0]
        #expect(diff.path.path == Self.configPath)
        #expect(diff.newText.hasPrefix("model = \"gpt-5\"\n\(Self.notifyLine)\n"))
        #expect(diff.newText.contains("command = \"/usr/local/bin/mine\""))
        #expect(
            diff.newText.contains(
                "[[hooks.SessionStart.hooks]]\ntype = \"command\"\ncommand = \"\(Self.cli) hook codex\""))
        #expect(diff.newText.components(separatedBy: "[[hooks.Stop]]").count == 3)
        #expect(!plan.contains { $0.path.path == Self.hooksPath })
        let again = try await Self.install(config: diff.newText)
        #expect(again.isEmpty)
    }

    @Test func trustStateTablesAloneDoNotCountAsInlineHooks() async throws {
        let old = "model = \"x\"\n\n[hooks.state.\"abc\"]\ntrusted_hash = \"x\"\n"
        let plan = try await Self.install(config: old)
        #expect(plan.contains { $0.path.path == Self.hooksPath })
    }

    @Test func aForeignNotifyDoesNotStopTheHooksAndStaysUntouched() async throws {
        let config = "model = \"x\"\n\(Self.foreign)\n"
        let plan = try await Self.install(config: config)
        #expect(plan.count == 1)
        #expect(plan[0].path.path == Self.hooksPath)
        let installed = try await Self.install(config: config, hooks: plan[0].newText)
        #expect(installed.isEmpty)
        // Disconnect removes the hooks and leaves the foreign notify.
        let removal = try await Self.remove(config: config, hooks: plan[0].newText)
        #expect(removal.map(\.path.path) == [Self.hooksPath])
    }

    @Test func hooksInBothFilesAreRefused() async throws {
        let config = "[[hooks.Stop]]\n[[hooks.Stop.hooks]]\ntype = \"command\"\ncommand = \"a\"\n"
        let json = #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"b"}]}]}}"#
        await #expect(throws: CodexAdapterError.hooksInTwoPlaces(first: Self.hooksPath, second: Self.configPath)) {
            _ = try await Self.install(config: config, hooks: json)
        }
    }

    @Test(arguments: ["{not json", "[1,2]", #"{"hooks": []}"#, #"{"hooks": {"Stop": {}}}"#])
    func anUnreadableHooksFileIsNeverRewritten(text: String) async throws {
        await #expect(throws: CodexAdapterError.invalidHooks(path: Self.hooksPath)) {
            _ = try await Self.install(config: Self.notifyLine + "\n", hooks: text)
        }
    }

    @Test(arguments: [
        "[hooks]\nStop = []\n", "[hooks.Stop]\nx = 1\n", "hooks.Stop = []\n", "[tui]\n[hooks]\nSessionStart = 1\n",
    ])
    func anInlineFormVigieCannotAppendToIsRefused(text: String) async throws {
        await #expect(throws: CodexAdapterError.invalidHooks(path: Self.configPath)) {
            _ = try await Self.install(config: text)
        }
    }

    @Test func invalidTOMLIsRefused() async throws {
        await #expect(throws: CodexAdapterError.invalidConfig(path: Self.configPath)) {
            _ = try await Self.install(config: "model = \"unterminated\n")
        }
    }

    // MARK: Remove

    @Test func removeTakesOutOnlyVigiesEntriesFromJSON() async throws {
        let old = """
            {
              "hooks": {
                "Stop": [
                  {
                    "hooks": [
                      { "type": "command", "command": "/usr/local/bin/mine" },
                      { "type": "command", "command": "\(Self.cli) hook codex" }
                    ]
                  }
                ],
                "SessionStart": [
                  { "hooks": [ { "type": "command", "command": "\(Self.cli) hook codex" } ] }
                ]
              }
            }
            """
        let diff = try #require(try await Self.remove(config: "model = \"x\"\n", hooks: old).first)
        let commands = try Self.commands(diff.newText)
        #expect(commands == ["Stop": ["/usr/local/bin/mine"]])
        #expect(try await Self.remove(config: "model = \"x\"\n", hooks: diff.newText).isEmpty)
    }

    @Test func removeRestoresTheOriginalInlineConfig() async throws {
        let original =
            "model = \"gpt-5\"\n\n[[hooks.Stop]]\n[[hooks.Stop.hooks]]\ntype = \"command\"\ncommand = \"x\"\n"
        let installed = try #require(try await Self.install(config: original).first).newText
        let removed = try #require(try await Self.remove(config: installed).first).newText
        #expect(removed == original)
        #expect(try await Self.remove(config: removed).isEmpty)
    }

    @Test func removeFromAnEmptyInlineStartRestoresIt() async throws {
        let original = "model = \"x\"\n\n[tui]\na = 1\n"
        let first = try await Self.install(config: original, hooks: #"{"hooks":{"Stop":[]}}"#)
        // hooks.json exists without Vigie: the entries go there, config gets only notify.
        let config = try #require(first.first { $0.path.path == Self.configPath }).newText
        let json = try #require(first.first { $0.path.path == Self.hooksPath }).newText
        let removal = try await Self.remove(config: config, hooks: json)
        let restored = try #require(removal.first { $0.path.path == Self.configPath }).newText
        #expect(restored == original)
    }

    @Test func removeWithNothingInstalledIsEmpty() async throws {
        #expect(try await Self.remove().isEmpty)
        #expect(try await Self.remove(config: "model = \"x\"\n", hooks: "{}\n").isEmpty)
    }

    @Test func notesAndResultCarryTheTrustStep() {
        let note = CodexAdapter().integrationNotes.map { String(localizedEnglish: $0) }
        #expect(note.joined().contains("/hooks"))
        for item in CodexAdapter().integrationNotes {
            var french = item
            french.locale = Locale(identifier: "fr")
            #expect(String(localized: french).contains("/hooks"))
        }
    }
}
