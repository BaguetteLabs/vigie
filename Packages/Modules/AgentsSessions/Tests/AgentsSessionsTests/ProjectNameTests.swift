import AgentKit
import Foundation
import ModuleKit
import Testing
import VigieUI

@testable import AgentsSessions

/// A fake disk for the repository lookup.
struct FakeDisk: ProjectFileSystem {
    var directories: Set<String> = []
    var files: [String: String] = [:]
    func isDirectory(_ path: String) -> Bool? {
        if directories.contains(path) { return true }
        return files[path] == nil ? nil : false
    }
    func readTextFile(_ path: String) -> String? { files[path] }
}

/// The project of a session is the folder it was launched in, never the folder the agent moved to.
@MainActor @Suite struct ProjectNameTests {
    static let repo = "/Users/me/www/vigie"
    static let worktree = "/Users/me/www/vigie/.worktrees/diagnostics"

    static func context(
        _ cwd: String, at: Date, projectDir: String? = nil, id: String = "a"
    ) -> AgentEventContext {
        AgentEventContext(
            sessionKey: SessionKey(agentID: "fake", sessionID: id), cwd: URL(fileURLWithPath: cwd),
            projectDir: projectDir.map { URL(fileURLWithPath: $0) }, at: at)
    }

    static let worktreeDisk = FakeDisk(
        directories: ["\(repo)/.git"],
        files: ["\(worktree)/.git": "gitdir: \(repo)/.git/worktrees/diagnostics\n"])

    func makeModule(disk: FakeDisk = FakeDisk()) -> AgentsSessionsModule {
        AgentsSessionsModule(
            adapters: AgentAdapters([FakeAdapter()]),
            terminals: TerminalAdapters([], fallback: FakeTerminal(id: "generic", program: nil, appName: "Terminal")),
            liveness: FakeLiveness(), projectFileSystem: disk)
    }

    @Test func cdIntoAWorktreeKeepsTheLaunchProject() throws {
        let module = makeModule()
        module.apply(
            [
                .sessionStart(Self.context(Self.repo, at: t(0)), model: nil),
                .toolStart(Self.context(Self.worktree, at: t(5)), tool: "Bash"),
                .toolEnd(Self.context(Self.worktree + "/Packages", at: t(6)), tool: "Bash"),
            ], now: t(6))
        let session = try #require(module.store.table[keyFake])
        #expect(session.projectName == "vigie")
        #expect(session.launchFolder?.path == Self.repo)
        #expect(session.cwd?.path == Self.worktree + "/Packages", "the current cwd still follows the agent")
    }

    @Test func projectDirWinsOverTheSessionStartCwd() throws {
        let module = makeModule()
        module.apply(
            [.sessionStart(Self.context(Self.repo + "/Packages", at: t(0), projectDir: Self.repo), model: nil)],
            now: t(0))
        #expect(module.store.table[keyFake]?.projectName == "vigie")
    }

    @Test func projectDirPinsEvenWhenTheFirstEventIsNotSessionStart() throws {
        let module = makeModule()
        module.apply(
            [.toolStart(Self.context(Self.worktree, at: t(0), projectDir: Self.repo), tool: "Bash")], now: t(0))
        #expect(module.store.table[keyFake]?.projectName == "vigie")
        #expect(module.store.unpinnedFolders.isEmpty)
    }

    @Test func aMidwayFirstSightingInAWorktreeResolvesToTheMainRepository() async throws {
        let module = makeModule(disk: Self.worktreeDisk)
        module.apply([.toolStart(Self.context(Self.worktree, at: t(0)), tool: "Bash")], now: t(0))
        #expect(module.store.table[keyFake]?.launchFolder == nil)
        await module.resolveLaunchFolders()
        let session = try #require(module.store.table[keyFake])
        #expect(session.projectName == "vigie")
        #expect(session.cwd?.path == Self.worktree)
        // Later `cd`s do not replace it.
        module.apply([.toolStart(Self.context("/tmp/elsewhere", at: t(5)), tool: "Bash")], now: t(5))
        await module.resolveLaunchFolders()
        #expect(module.store.table[keyFake]?.projectName == "vigie")
    }

    @Test func aMidwayFirstSightingInANestedFolderResolvesToTheGitRoot() async {
        let module = makeModule(disk: FakeDisk(directories: ["/Users/me/www/weekpal/.git"]))
        module.apply(
            [.promptSubmit(Self.context("/Users/me/www/weekpal/apps/web", at: t(0)))], now: t(0))
        await module.resolveLaunchFolders()
        #expect(module.store.table[keyFake]?.projectName == "weekpal")
    }

    @Test func withoutGitTheCwdBasenameIsTheProject() async {
        let module = makeModule()
        module.apply([.promptSubmit(Self.context("/Users/me/notes", at: t(0)))], now: t(0))
        await module.resolveLaunchFolders()
        #expect(module.store.table[keyFake]?.projectName == "notes")
    }

    @Test func sessionsSavedBeforeThePinGetTheirFolderAtLaunch() async throws {
        let module = makeModule(disk: Self.worktreeDisk)
        let old = Session(
            key: keyFake, status: .working, statusSince: t(0), lastEventAt: t(0),
            cwd: URL(fileURLWithPath: Self.worktree))
        module.store.load([old])
        await module.resolveLaunchFolders()
        #expect(module.store.table[keyFake]?.projectName == "vigie")
    }

    @Test func oldPersistedSessionsDecodeAndNewOnesRoundTrip() throws {
        let json = """
            {"key":"fake:a","status":"working","status_since":"2026-12-04T10:00:00.000Z",\
            "last_event_at":"2026-12-04T10:00:00.000Z","cwd":"/Users/me/www/vigie"}
            """
        let decoder = FakeStorage.decoder
        let old = try decoder.decode(Session.self, from: Data(json.utf8))
        #expect(old.launchFolder == nil)
        #expect(old.projectName == "vigie", "falls back to the cwd until the launch folder is looked up")

        var session = old
        session.launchFolder = URL(fileURLWithPath: "/Users/me/www/other")
        let encoder = FakeStorage.encoder
        let back = try decoder.decode(Session.self, from: try encoder.encode(session))
        #expect(back.launchFolder?.path == "/Users/me/www/other")
    }

    @Test func oldEventsWithoutProjectDirDecode() throws {
        // An event written before the field existed has no `project_dir` key; one without a project directory
        // encodes the same way.
        let old = Self.context("/r", at: t(0))
        let data = try JSONEncoder().encode(old)
        #expect(!String(decoding: data, as: UTF8.self).contains("project_dir"))
        let context = try JSONDecoder().decode(AgentEventContext.self, from: data)
        #expect(context.projectDir == nil)
        #expect(context.cwd?.path == "/r")
        let withDir = Self.context("/r", at: t(0), projectDir: "/repo")
        let back = try JSONDecoder().decode(AgentEventContext.self, from: try JSONEncoder().encode(withDir))
        #expect(back.projectDir?.path == "/repo")
    }

    @Test func rowHomeCardAlertAndGlyphShareTheSameName() throws {
        let module = makeModule()
        module.apply(
            [
                .sessionStart(Self.context(Self.repo, at: t(0)), model: nil),
                .toolStart(Self.context(Self.worktree, at: t(5)), tool: "Bash"),
            ], now: t(5))
        let session = try #require(module.store.table[keyFake])
        let text = module.rowText
        let row = try #require(module.tabSnapshot(now: t(6)).rows.first)
        #expect(row.project == "vigie")
        #expect(row.project == text.project(session))
        #expect(module.alertTitle(session) == text.project(session))
        #expect(row.accessibilityLabel.hasPrefix("vigie,"))
    }

    @Test func focusStillGetsTheCurrentCwd() throws {
        let terminal = CountingTerminal(id: "iterm", program: "iTerm.app", outcomes: [.result(.exact)])
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([FakeAdapter()]),
            terminals: TerminalAdapters([terminal], fallback: terminal), liveness: FakeLiveness())
        let hint = TerminalHint(program: "iTerm.app", sessionID: nil, warpFocusURL: nil, bundleID: nil)
        func context(_ cwd: String, at: Date) -> AgentEventContext {
            AgentEventContext(
                sessionKey: keyFake, cwd: URL(fileURLWithPath: cwd), terminal: hint, at: at)
        }
        module.apply([.sessionStart(context(Self.repo, at: t(0)), model: nil)], now: t(0))
        let session = try #require(module.store.table[keyFake])
        #expect(session.cwd?.path == Self.repo)
        module.apply([.toolStart(context(Self.worktree, at: t(5)), tool: "Bash")], now: t(5))
        #expect(module.store.table[keyFake]?.cwd?.path == Self.worktree, "Focus reads the current cwd")
        #expect(module.store.table[keyFake]?.projectName == "vigie")
        #expect(terminal.capturedCwds.first??.path == Self.repo, "capture ran once, at the first event")
    }

    @Test func ignoredPathsStillMatchTheCurrentCwd() {
        let module = makeModule()
        module.settings = FakeSettings(values: ["ignored_paths": [Self.worktree]])
        module.apply([.sessionStart(Self.context(Self.repo, at: t(0)), model: nil)], now: t(0))
        #expect(module.store.table[keyFake] != nil)
        module.apply([.toolStart(Self.context(Self.worktree, at: t(5)), tool: "Bash")], now: t(5))
        #expect(module.store.table[keyFake] == nil, "an ignored cwd still drops the session")
    }
}

let keyFake = SessionKey(agentID: "fake", sessionID: "a")
