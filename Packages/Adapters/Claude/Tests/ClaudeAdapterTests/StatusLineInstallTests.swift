import AgentKit
import Foundation
import Testing

@testable import ClaudeAdapter

/// The status line bridge plans (`docs/decisions/plan-usage-statusline.md`): real temp folders stand in for the
/// Accounts' config folders; applying a plan writes its `newText` the way `IntegrationInstaller` would.
@Suite struct StatusLineInstallTests {
    let home: URL
    let inputs: IntegrationInputs
    let adapter: ClaudeAdapter
    let work = AgentAccount(id: "work", label: "Work", location: .configDirectory("~/.claude-work"))
    var personal: AgentAccount { AgentAccount(id: .default, label: "", location: adapter.defaultAccountLocation) }

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-statusline-\(UUID().uuidString)", isDirectory: true)
        for folder in [".claude", ".claude-work"] {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }
        inputs = IntegrationInputs(cliPath: home.appendingPathComponent(".local/bin/vigie").path, homeDirectory: home)
        adapter = ClaudeAdapter(homeDirectory: home)
    }

    func url(_ account: AgentAccount) -> URL {
        account.isDefault
            ? home.appendingPathComponent(".claude/settings.json")
            : account.location!.url(home: home).appendingPathComponent("settings.json")
    }

    func text(_ account: AgentAccount) -> String? { try? String(contentsOf: url(account), encoding: .utf8) }
    func write(_ text: String, _ account: AgentAccount) throws { try Data(text.utf8).write(to: url(account)) }

    func apply(_ diffs: [ConfigDiff]) throws {
        for diff in diffs { try Data(diff.newText.utf8).write(to: diff.path) }
    }

    func install(_ account: AgentAccount) async throws -> [ConfigDiff] {
        try await adapter.statusLinePlan(context: makeContext(), inputs: inputs, account: account)
    }

    func remove(_ account: AgentAccount) async throws -> [ConfigDiff] {
        try await adapter.statusLineRemovalPlan(context: makeContext(), inputs: inputs, account: account)
    }

    func parse(_ text: String) throws -> [(key: String, value: OrderedJSON)] {
        guard case .object(let members) = try OrderedJSON.parse(text) else {
            throw ClaudeAdapterError.noProjectDirectory
        }
        return members
    }

    func members(of account: AgentAccount) throws -> [(key: String, value: OrderedJSON)] {
        try parse(text(account) ?? "")
    }

    func bridge(_ account: AgentAccount, wrapping original: String? = nil) -> String {
        inputs.statusLineCommand(account: account.id, wrapping: original)
    }

    @Test func freshInstallAddsAStatusLineEntryToANewFile() async throws {
        let plan = try await install(personal)
        #expect(plan.count == 1)
        let diff = try #require(plan.first)
        #expect(diff.path == url(personal))
        #expect(diff.baseHash == nil)
        #expect(diff.newText.contains(#""statusLine""#))
        #expect(diff.newText.hasSuffix("\n"))
        try apply(plan)
        let root = try members(of: personal)
        let entry = try #require(root.first { $0.key == "statusLine" }?.value)
        #expect(entry["type"]?.stringValue == "command")
        #expect(entry["command"]?.stringValue == bridge(personal))
        #expect(bridge(personal).hasSuffix(" statusline --account default"))
        #expect(!diff.summary.isEmpty && diff.summary.contains("settings.json"))
    }

    @Test func otherKeysAreKeptInOrder() async throws {
        let original = """
            {
              "model": "opus",
              "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "x"}]}]},
              "permissions": {"allow": ["Bash(ls)"]}
            }
            """
        try write(original, personal)
        try apply(try await install(personal))
        let after = try #require(text(personal))
        _ = after
        let root = try members(of: personal)
        #expect(root.map(\.key) == ["model", "hooks", "permissions", "statusLine"])
        // Everything before the new entry is unchanged in value.
        let before = try parse(original)
        #expect(Array(root.prefix(3)).map(\.value) == before.map(\.value))
    }

    @Test func wrapsAnExistingStatusLineAndKeepsItsOtherMembers() async throws {
        try write(
            #"{"statusLine":{"type":"command","command":"~/bin/my-status --fancy","padding":2},"model":"opus"}"#,
            personal)
        let plan = try await install(personal)
        try apply(plan)
        let root = try members(of: personal)
        #expect(root.map(\.key) == ["statusLine", "model"])
        let entry = try #require(root[0].value["command"]?.stringValue)
        #expect(entry == bridge(personal, wrapping: "~/bin/my-status --fancy"))
        #expect(entry.contains(" --then '~/bin/my-status --fancy'"))
        #expect(root[0].value["padding"] != nil && root[0].value["type"]?.stringValue == "command")
        #expect(plan.first?.summary.contains("settings.json") == true)
    }

    @Test func uninstallRestoresTheWrappedCommandByteForByte() async throws {
        let commands = [
            "~/bin/my-status --fancy",
            "echo \"it's $HOME\" | sed 's/a/b/g'  # trailing  spaces  ",
            "",
            "'",
            "'\\''",
            "printf '%s\\n' \"é ü 日本\"",
        ]
        for command in commands {
            let original = OrderedJSON.object([
                (
                    "statusLine",
                    .object([("type", .string("command")), ("command", .string(command)), ("padding", .number("1"))])
                )
            ])
            let source = original.serialized() + "\n"
            try write(source, personal)
            try apply(try await install(personal))
            #expect(text(personal) != source)
            try apply(try await remove(personal))
            #expect(text(personal) == source, "command: \(command)")
        }
    }

    @Test func uninstallDeletesAnEntryTheBridgeCreated() async throws {
        try write(#"{"model":"opus"}"# + "\n", personal)
        try apply(try await install(personal))
        let removal = try await remove(personal)
        try apply(removal)
        let root = try members(of: personal)
        #expect(root.map(\.key) == ["model"])
        // Nothing left to remove.
        #expect(try await remove(personal).isEmpty)
    }

    @Test func installIsIdempotent() async throws {
        try apply(try await install(personal))
        let once = text(personal)
        #expect(try await install(personal).isEmpty)
        try write(#"{"statusLine":{"type":"command","command":"my-status"}}"#, personal)
        try apply(try await install(personal))
        #expect(try await install(personal).isEmpty)
        #expect(once != nil)
    }

    @Test func aBridgeOfAnotherBuildOrAccountIsLeftAlone() async throws {
        let other = IntegrationInputs(
            cliPath: home.appendingPathComponent(".local/bin/vigie-dev").path, homeDirectory: home)
        let foreign = other.statusLineCommand(account: .default, wrapping: "my-status")
        try write(
            #"{"statusLine":{"type":"command","command":\#(OrderedJSON.string(foreign).serialized())}}"#, personal)
        #expect(try await install(personal).isEmpty)
        #expect(try await remove(personal).isEmpty)
        // This build's bridge of another Account is not this Account's either.
        let workBridge = inputs.statusLineCommand(account: "work")
        try write(
            #"{"statusLine":{"type":"command","command":\#(OrderedJSON.string(workBridge).serialized())}}"#, personal)
        #expect(try await install(personal).isEmpty)
        #expect(try await remove(personal).isEmpty)
    }

    @Test func accountsHaveTheirOwnFileAndBridge() async throws {
        let plan = try await install(work)
        #expect(plan.first?.path == url(work))
        try apply(plan)
        #expect(text(work)?.contains("--account work") == true)
        #expect(text(personal) == nil)
        try apply(try await install(personal))
        #expect(text(personal)?.contains("--account default") == true)
        try apply(try await remove(work))
        #expect(text(work)?.contains("statusLine") == false)
        #expect(text(personal)?.contains("statusLine") == true)
    }

    @Test func aMissingAccountFolderThrowsForInstallAndHasNothingToRemove() async throws {
        let ghost = AgentAccount(id: "ghost", label: "", location: .configDirectory("~/.claude-ghost"))
        await #expect(throws: MissingAccountLocation.self) { try await install(ghost) }
        #expect(try await remove(ghost).isEmpty)
    }

    @Test func invalidSettingsAreRefused() async throws {
        for source in [
            "not json", "[1]", #"{"statusLine":"my-status"}"#, #"{"statusLine":{"type":"command"}}"#,
            #"{"statusLine":{"type":"command","command":5}}"#, #"{"statusLine":{"type":"static","command":"x"}}"#,
        ] {
            try write(source, personal)
            await #expect(throws: ClaudeAdapterError.self) { try await install(personal) }
            if source != "not json", source != "[1]" {
                await #expect(throws: ClaudeAdapterError.self) { try await remove(personal) }
            }
            #expect(text(personal) == source)
        }
    }

    @Test func theHookPlanDoesNotTouchTheStatusLineAndTheBridgeLeavesHooksAlone() async throws {
        let hooks = try await adapter.integrationPlan(context: makeContext(), inputs: inputs, account: personal)
        #expect(!hooks.contains { $0.newText.contains("statusLine") })
        try apply(hooks)
        let before = text(personal)
        try apply(try await install(personal))
        #expect(text(personal)?.contains(inputs.hookCommand(for: ClaudeAdapter.agentID)) == true)
        try apply(try await remove(personal))
        #expect(text(personal) == before)
        // The hook plan reports "installed" with the bridge present too.
        try apply(try await install(personal))
        #expect(try await adapter.integrationPlan(context: makeContext(), inputs: inputs, account: personal).isEmpty)
    }

    @Test func commandParsingRoundTripsAndRejectsLookalikes() {
        let wrapped = inputs.statusLineCommand(account: .default, wrapping: "a 'b' c")
        #expect(inputs.statusLineBridge(of: wrapped, account: .default) == .managed(original: "a 'b' c"))
        #expect(
            inputs.statusLineBridge(of: inputs.statusLineCommand(account: .default), account: .default)
                == .managed(original: nil))
        #expect(inputs.statusLineBridge(of: "my-status", account: .default) == .notManaged)
        #expect(inputs.statusLineBridge(of: bridge(personal) + " --then oops", account: .default) == .other)
        #expect(inputs.statusLineBridge(of: bridge(personal) + " --then 'unterminated", account: .default) == .other)
    }

    @Test func aCLIPathWithSpacesIsQuoted() {
        let spaced = IntegrationInputs(cliPath: "/Users/a b/.local/bin/vigie", homeDirectory: home)
        let command = spaced.statusLineCommand(account: "work", wrapping: "x")
        #expect(command == "'/Users/a b/.local/bin/vigie' statusline --account work --then 'x'")
        #expect(spaced.statusLineBridge(of: command, account: "work") == .managed(original: "x"))
    }

    @Test func onlyTheAdapterThatImplementsItOffersTheBridge() {
        #expect(adapter.supportsStatusLineBridge)
    }
}
