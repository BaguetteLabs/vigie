import AgentKit
import Foundation
import ModuleKit
import Testing
import VigieUI

@testable import AgentsSessions

/// The peek names the project as its title and the git branch of the agent's current folder on the secondary line.
@MainActor @Suite struct PeekBranchTests {
    static let repo = "/Users/me/www/vigie"
    static let worktree = "/Users/me/www/vigie/.worktrees/diagnostics"
    static let hash = "3f2a9c1d8e7b6a5f4e3d2c1b0a9f8e7d6c5b4a39"

    static let disk = FakeDisk(
        directories: ["\(repo)/.git"],
        files: [
            "\(repo)/.git/HEAD": "ref: refs/heads/master\n",
            "\(worktree)/.git": "gitdir: \(repo)/.git/worktrees/diagnostics\n",
            "\(repo)/.git/worktrees/diagnostics/HEAD": "ref: refs/heads/feat/peek-branch\n",
        ])

    static func context(_ cwd: String, at: Date) -> AgentEventContext {
        AgentEventContext(
            sessionKey: keyFake, cwd: URL(fileURLWithPath: cwd),
            projectDir: URL(fileURLWithPath: repo), at: at)
    }

    func makeModule(disk: FakeDisk = PeekBranchTests.disk) -> (AgentsSessionsModule, RecordingNotifier) {
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([FakeAdapter()]),
            terminals: TerminalAdapters([], fallback: FakeTerminal(id: "generic", program: nil, appName: "Terminal")),
            liveness: FakeLiveness(), projectFileSystem: disk)
        let notifier = RecordingNotifier()
        module.notifier = notifier
        return (module, notifier)
    }

    /// What the event task does for a batch: read HEAD off the main actor, then apply.
    func deliver(_ module: AgentsSessionsModule, _ events: [AgentEvent], now: Date) async {
        await module.refreshBranches(adding: events.compactMap { $0.context.cwd })
        module.apply(events, now: now)
    }

    @Test func blockedPeekKeepsTheProjectAsTitleAndPutsTheBranchFirstOnTheSecondaryLine() async throws {
        let (module, notifier) = makeModule()
        await deliver(
            module,
            [
                .toolStart(Self.context(Self.repo, at: t(0)), tool: "Bash"),
                .needsInput(Self.context(Self.repo, at: t(1)), reason: .permissionPrompt, message: "m"),
            ], now: t(1))
        let event = try #require(notifier.events.first)
        #expect(event.title == "vigie")
        #expect(event.body == "master · Fake wants to run Bash")
    }

    @Test func aWorktreeCwdShowsTheWorktreeBranchUnderTheLaunchProject() async throws {
        let (module, notifier) = makeModule()
        await deliver(module, [.promptSubmit(Self.context(Self.repo, at: t(0)))], now: t(0))
        await deliver(
            module,
            [.turnEnd(Self.context(Self.worktree, at: t(5)))], now: t(5))
        let event = try #require(notifier.events.first)
        #expect(event.kind == "session.done")
        #expect(event.title == "vigie", "the title keeps the pinned launch folder")
        #expect(event.body == "feat/peek-branch · Fake · Turn ended")
    }

    @Test func aDetachedHeadShowsTheShortHash() async throws {
        var disk = Self.disk
        disk.files["\(Self.repo)/.git/HEAD"] = Self.hash + "\n"
        let (module, notifier) = makeModule(disk: disk)
        await deliver(
            module, [.needsInput(Self.context(Self.repo, at: t(0)), reason: .question, message: "Why?")], now: t(0))
        #expect(notifier.events.first?.body == "3f2a9c1 · Why?")
    }

    @Test func withoutGitOrWithAnUnreadableHeadThePeekIsAsBefore() async throws {
        for disk in [FakeDisk(), FakeDisk(directories: ["\(Self.repo)/.git"])] {
            let (module, notifier) = makeModule(disk: disk)
            await deliver(
                module, [.needsInput(Self.context(Self.repo, at: t(0)), reason: .question, message: "Why?")], now: t(0))
            #expect(notifier.events.first?.title == "vigie")
            #expect(notifier.events.first?.body == "Why?")
        }
    }

    @Test func aCheckoutShowsAtTheNextBatch() async throws {
        var disk = Self.disk
        let (first, notifier) = makeModule(disk: disk)
        await deliver(first, [.promptSubmit(Self.context(Self.repo, at: t(0)))], now: t(0))
        #expect(first.branch(of: try #require(first.store.table[keyFake])) == "master")
        disk.files["\(Self.repo)/.git/HEAD"] = "ref: refs/heads/other\n"
        let (second, _) = makeModule(disk: disk)
        await deliver(second, [.promptSubmit(Self.context(Self.repo, at: t(0)))], now: t(0))
        #expect(second.branch(of: try #require(second.store.table[keyFake])) == "other")
        _ = notifier
    }

    @Test func aLongBranchNameKeepsItsStartAndEnd() {
        let long = "feature/" + String(repeating: "x", count: 60) + "-end"
        let short = AgentsSessionsModule.shortened(long)
        #expect(short.count == 32)
        #expect(short.hasPrefix("feature/") && short.hasSuffix("-end") && short.contains("…"))
        #expect(AgentsSessionsModule.shortened("main") == "main")
    }

    @Test func privacyModeMasksTheBranchLikeTheProject() async throws {
        let (module, notifier) = makeModule()
        await deliver(
            module, [.needsInput(Self.context(Self.repo, at: t(0)), reason: .question, message: "Why?")], now: t(0))
        let event = try #require(notifier.events.first)
        #expect(event.body?.contains("master") == true)
        #expect(event.$title.masked == PrivacyMask.text)
        #expect(event.$body.masked == PrivacyMask.text, "the secondary line carrying the branch is masked")
    }

    @Test func oldPersistedSessionsStillDecode() throws {
        // The branch is read at alert time and never stored: `sessions.json` is unchanged.
        let json = """
            {"key":"fake:a","status":"working","status_since":"2026-12-04T10:00:00.000Z",\
            "last_event_at":"2026-12-04T10:00:00.000Z","cwd":"/Users/me/www/vigie"}
            """
        let session = try FakeStorage.decoder.decode(Session.self, from: Data(json.utf8))
        #expect(session.projectName == "vigie")
        let encoded = String(decoding: try FakeStorage.encoder.encode(session), as: UTF8.self)
        #expect(!encoded.contains("branch"))
    }
}
