import AgentKit
import CryptoKit
import Foundation
import Testing

@testable import CodexAdapter

@Suite struct IntegrationPlanTests {
    static let home = URL(fileURLWithPath: "/Users/romain", isDirectory: true)
    static let configPath = "/Users/romain/.codex/config.toml"
    static let cli = "/Users/romain/.local/bin/vigie"
    static let inputs = IntegrationInputs(cliPath: cli, homeDirectory: home)
    static let managedLine = #"notify = ["/Users/romain/.local/bin/vigie", "hook", "codex"]"#
    static let wrapperLine =
        #"notify = ["/Users/romain/.local/bin/vigie", "hook", "codex", "--chain", "python3", "/x/notify.py"]"#

    static func adapter(_ text: String?) -> CodexAdapter {
        CodexAdapter(fileReader: MemoryFiles(files: text.map { [configPath: $0] } ?? [:]))
    }

    static func install(_ text: String?, runBoth: Bool = false) async throws -> [ConfigDiff] {
        let context = makeContext(settings: ["notify_conflict": runBoth ? "run_both" : "ask"])
        return try adapter(text).notifyIntegrationPlan(context: context, inputs: inputs)
    }

    static func remove(_ text: String?) async throws -> [ConfigDiff] {
        try adapter(text).notifyRemovalPlan(context: makeContext(), inputs: inputs)
    }

    static func sha(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Install

    @Test func missingFileGetsTheNotifyLine() async throws {
        let plan = try await Self.install(nil)
        let diff = try #require(plan.first)
        #expect(plan.count == 1)
        #expect(diff.path.path == Self.configPath)
        #expect(diff.baseHash == nil)
        #expect(diff.oldText.isEmpty)
        #expect(diff.newText == Self.managedLine + "\n")
        #expect(diff.summary.contains(".codex/config.toml"))
    }

    @Test func existingKeysAndTablesAreKeptAndNotifyStaysTopLevel() async throws {
        let old = """
            # my config
            model = "gpt-5"
            approval_policy = "on-request"

            [tui]
            notifications = true

            [projects."/Users/romain/p"]
            trust_level = "trusted"

            """
        let diff = try #require(try await Self.install(old).first)
        #expect(diff.baseHash == Self.sha(old))
        #expect(diff.oldText == old)
        let expected = old.replacingOccurrences(
            of: "approval_policy = \"on-request\"\n", with: "approval_policy = \"on-request\"\n\(Self.managedLine)\n")
        #expect(diff.newText == expected)
    }

    @Test func aFileWithOnlyTablesGetsNotifyFirst() async throws {
        let old = "[tui]\nnotifications = true\n"
        let diff = try #require(try await Self.install(old).first)
        #expect(diff.newText == Self.managedLine + "\n" + old)
    }

    @Test func aNotifyInsideATableIsNotTheTopLevelOne() async throws {
        let old = "model = \"x\"\n\n[other]\nnotify = [\"keep-me\"]\n"
        let diff = try #require(try await Self.install(old).first)
        #expect(diff.newText.hasPrefix("model = \"x\"\n\(Self.managedLine)\n\n[other]\nnotify = [\"keep-me\"]\n"))
    }

    @Test func aFileWithoutTrailingNewlineStillGetsAWholeLine() async throws {
        let diff = try #require(try await Self.install("model = \"x\"").first)
        #expect(diff.newText == "model = \"x\"\n\(Self.managedLine)\n")
    }

    @Test func anEmptyNotifyArrayIsReplaced() async throws {
        let diff = try #require(try await Self.install("notify = []\nmodel = \"x\"\n").first)
        #expect(diff.newText == "\(Self.managedLine)\nmodel = \"x\"\n")
    }

    @Test func installIsIdempotent() async throws {
        #expect(try await Self.install(Self.managedLine + "\n").isEmpty)
        let first = try #require(try await Self.install("model = \"x\"\n").first)
        #expect(try await Self.install(first.newText).isEmpty)
        // The wrapper form counts as installed too.
        #expect(try await Self.install(Self.wrapperLine + "\n").isEmpty)
    }

    @Test func commentsAndMultilineArraysAreRead() async throws {
        let managed =
            "notify = [\n  \"/Users/romain/.local/bin/vigie\", # the CLI\n  'hook',\n  \"codex\",\n]  # done\n"
        #expect(try await Self.install(managed).isEmpty)
    }

    // MARK: Conflict (A71)

    @Test func anotherNotifyProgramIsNeverChangedSilently() async throws {
        let old = "notify = [\"python3\", \"/x/notify.py\"]\n"
        do {
            _ = try await Self.install(old)
            Issue.record("expected a conflict")
        } catch let error as CodexAdapterError {
            guard case .notifyConflict(let program, let manualLine) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(program == "python3")
            #expect(manualLine == Self.wrapperLine)
            let text = try #require(error.errorDescription)
            #expect(text.contains("python3") && text.contains("changed nothing") && text.contains(Self.wrapperLine))
        }
    }

    @Test func runBothMovesTheOriginalIntoTheWrapperWithADiff() async throws {
        let old = "model = \"x\"\nnotify = [\"python3\", \"/x/notify.py\"]\n[tui]\na = 1\n"
        let diff = try #require(try await Self.install(old, runBoth: true).first)
        #expect(diff.oldText == old)
        #expect(diff.baseHash == Self.sha(old))
        #expect(diff.newText == "model = \"x\"\n\(Self.wrapperLine)\n[tui]\na = 1\n")
        #expect(diff.summary.contains("together"))
        // Installed now: nothing more to plan.
        #expect(try await Self.install(diff.newText, runBoth: true).isEmpty)
    }

    /// A71: a `notify` owned by another app (the first element's file name is `SomeOtherClient`).
    private static let foreign =
        "model = \"x\"\nnotify = [\"/Applications/Some Other.app/Contents/MacOS/SomeOtherClient\", \"--event\", \"codex\"]\n"

    @Test func aForeignNotifyIsReportedAndNoDiffIsPlanned() async throws {
        do {
            let plan = try await Self.install(Self.foreign)
            Issue.record("expected a conflict, got a plan of \(plan.count) diff(s)")
        } catch let error as CodexAdapterError {
            guard case .notifyConflict(let program, let manualLine) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(program == "SomeOtherClient")
            #expect(manualLine.contains("\"--chain\", \"/Applications/Some Other.app/Contents/MacOS/SomeOtherClient\""))
            let text = try #require(error.errorDescription)
            #expect(text.contains("SomeOtherClient") && text.contains("changed nothing"))
            #expect(text.contains("Run both") && text.contains(Self.wrapperPrefixLine))
        }
    }

    @Test func leavingAForeignNotifyAloneWritesNothingAtAnyStage() async throws {
        // Install refuses, Disconnect has nothing to remove: the foreign argv stays as it is.
        await #expect(throws: CodexAdapterError.self) { _ = try await Self.install(Self.foreign) }
        #expect(try await Self.remove(Self.foreign).isEmpty)
    }

    @Test func chainingAForeignNotifyKeepsItsArgvAndRestoresItExactly() async throws {
        let diff = try #require(try await Self.install(Self.foreign, runBoth: true).first)
        #expect(diff.oldText == Self.foreign)
        #expect(diff.newText.contains("\"hook\", \"codex\", \"--chain\", "))
        let restored = try #require(try await Self.remove(diff.newText).first)
        #expect(restored.newText == Self.foreign)
    }

    private static let wrapperPrefixLine = #"notify = ["/Users/romain/.local/bin/vigie", "hook", "codex", "--chain""#

    @Test func theOtherBuildsEntryIsForeignToo() async throws {
        let old = "notify = [\"/Users/romain/.local/bin/vigie-dev\", \"hook\", \"codex\"]\n"
        await #expect(throws: CodexAdapterError.self) { _ = try await Self.install(old) }
        let diff = try #require(try await Self.install(old, runBoth: true).first)
        #expect(diff.newText.contains("\"--chain\", \"/Users/romain/.local/bin/vigie-dev\", \"hook\", \"codex\""))
    }

    @Test func aNotifyThatIsNotAStringArrayIsAConflictNotAnOverwrite() async throws {
        await #expect(throws: CodexAdapterError.self) { _ = try await Self.install("notify = \"oops\"\n") }
    }

    // MARK: Remove

    @Test func removalDeletesOnlyTheManagedLine() async throws {
        let old = "model = \"x\"\n\(Self.managedLine)\n\n[tui]\na = 1\n"
        let diff = try #require(try await Self.remove(old).first)
        #expect(diff.newText == "model = \"x\"\n\n[tui]\na = 1\n")
        #expect(diff.summary.contains("Remove"))
    }

    @Test func removalRestoresTheOriginalArgvExactly() async throws {
        let original = "model = \"x\"\nnotify = [\"python3\", \"/x/notify.py\"]\n"
        let wrapped = try #require(try await Self.install(original, runBoth: true).first).newText
        let restored = try #require(try await Self.remove(wrapped).first)
        #expect(restored.newText == original)
        #expect(restored.summary.contains("Restore"))
    }

    @Test func installThenRemoveGivesTheFileBack() async throws {
        let original = "# hi\nmodel = \"x\"\n\n[tui]\na = 1\n"
        let installed = try #require(try await Self.install(original).first).newText
        let removed = try #require(try await Self.remove(installed).first).newText
        #expect(removed == original)
    }

    @Test func removalWithNothingManagedIsEmpty() async throws {
        #expect(try await Self.remove(nil).isEmpty)
        #expect(try await Self.remove("model = \"x\"\n").isEmpty)
        #expect(try await Self.remove("notify = [\"python3\", \"/x/notify.py\"]\n").isEmpty)
    }

    @Test func removalIsIdempotent() async throws {
        let diff = try #require(try await Self.remove(Self.managedLine + "\n").first)
        #expect(diff.newText.isEmpty)
        #expect(try await Self.remove(diff.newText).isEmpty)
    }

    // MARK: Unreadable files

    @Test(arguments: [
        "notify = [\"a\"\n", "notify = [\"a\", \n[tui]\n", "model = \"unterminated\n", "= 3\n", "notify [\"a\"]\n",
        "notify = [\"a\"]] \n",
    ])
    func aFileItCannotReadIsNeverRewritten(text: String) async throws {
        await #expect(throws: CodexAdapterError.invalidConfig(path: Self.configPath)) {
            _ = try await Self.install(text)
        }
        await #expect(throws: CodexAdapterError.invalidConfig(path: Self.configPath)) {
            _ = try await Self.remove(text)
        }
    }

    // MARK: Real files, in a temp folder (never ~/.codex)

    @Test func appliedDiffsRoundTripThroughTheFileSystem() async throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-\(UUID().uuidString)")
        let codex = folder.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = codex.appendingPathComponent("config.toml")
        let original = "model = \"x\"\n[tui]\na = 1\n"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let inputs = IntegrationInputs(cliPath: "/tmp/vigie", homeDirectory: folder)
        let adapter = CodexAdapter()
        let context = makeContext()

        let install = try #require(try adapter.notifyIntegrationPlan(context: context, inputs: inputs).first)
        #expect(install.path == file)
        #expect(install.baseHash == Self.sha(original))
        try install.newText.write(to: file, atomically: true, encoding: .utf8)
        #expect(try adapter.notifyIntegrationPlan(context: context, inputs: inputs).isEmpty)

        let remove = try #require(try adapter.notifyRemovalPlan(context: context, inputs: inputs).first)
        try remove.newText.write(to: file, atomically: true, encoding: .utf8)
        #expect(try String(contentsOf: file, encoding: .utf8) == original)
    }

    @Test func aCliPathWithSpecialCharactersIsEscaped() async throws {
        let inputs = IntegrationInputs(cliPath: "/Users/a \"b\"/vigie", homeDirectory: Self.home)
        let diff = try #require(
            try CodexAdapter(fileReader: MemoryFiles(files: [:])).notifyIntegrationPlan(
                context: makeContext(), inputs: inputs
            ).first)
        #expect(diff.newText == "notify = [\"/Users/a \\\"b\\\"/vigie\", \"hook\", \"codex\"]\n")
        let again = CodexAdapter(fileReader: MemoryFiles(files: [Self.configPath: diff.newText]))
        #expect(try again.notifyIntegrationPlan(context: makeContext(), inputs: inputs).isEmpty)
    }

    @Test func nonDefaultAccountsHaveNoPlanYet() async throws {
        let account = AgentAccount(
            id: AccountID("work"), label: "Work", location: .configDirectory("/Users/romain/.codex-work"))
        let plan = try await Self.adapter(nil).integrationPlan(
            context: makeContext(), inputs: Self.inputs, account: account)
        #expect(plan.isEmpty)
    }
}
