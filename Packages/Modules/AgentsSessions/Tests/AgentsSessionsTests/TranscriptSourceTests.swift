import AgentKit
import Foundation
import ModuleKit
import Testing
import VigieUI

@testable import AgentsSessions

/// A transcript source the test feeds by hand.
final class FakeTranscriptWatcher: TranscriptWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<[AgentEvent]>.Continuation?
    private(set) var starts = 0
    private(set) var terminations = 0
    private(set) var home: URL?

    func watch(path: URL) -> AsyncStream<TranscriptLine> { AsyncStream { $0.finish() } }

    func events(home: URL, now: @escaping @Sendable () -> Date) -> AsyncStream<[AgentEvent]>? {
        AsyncStream { continuation in
            lock.withLock {
                self.starts += 1
                self.home = home
                self.continuation = continuation
            }
            continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?.terminations += 1 } }
        }
    }

    func send(_ events: [AgentEvent]) { _ = lock.withLock { continuation }?.yield(events) }
}

/// `FakeAdapter` with a transcript source.
struct TranscriptFakeAdapter: AgentAdapter {
    var inner = FakeAdapter()
    let watcher: FakeTranscriptWatcher

    var id: AgentID { inner.id }
    var name: LocalizedStringResource { inner.name }
    var capabilities: Set<AgentCapability> { [.hooks, .transcriptWatch] }
    var transcriptWatcher: (any TranscriptWatcher)? { watcher }
    func detectVersion(context: any AdapterContext) async -> AgentVersion? { inner.supportState.version }
    func support(for version: AgentVersion?) -> AdapterSupport { inner.supportState }
    func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] { inner.normalize(hook, sentAt: sentAt) }
}

@MainActor @Suite struct TranscriptSourceTests {
    static let fake: AgentID = "fake"
    static let home = URL(fileURLWithPath: "/home/test", isDirectory: true)

    struct Setup {
        let module: AgentsSessionsModule
        let context: FakeModuleContext
        let watcher: FakeTranscriptWatcher
    }

    func start(
        connected: [String] = ["fake"], support: AdapterSupport = .supported(AgentVersion(raw: "1.0.0"))
    ) async throws -> Setup {
        let watcher = FakeTranscriptWatcher()
        var adapter = TranscriptFakeAdapter(watcher: watcher)
        adapter.inner.supportState = support
        let context = FakeModuleContext(settings: ["adapters": connected])
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([adapter]), terminals: TerminalAdapters([]), liveness: FakeLiveness(),
            homeDirectory: Self.home)
        try await module.start(context: context)
        await module.refreshAdapterSupport()
        return Setup(module: module, context: context, watcher: watcher)
    }

    static func context(_ session: String, cwd: String? = "/work/p", at: Date) -> AgentEventContext {
        AgentEventContext(
            sessionKey: SessionKey(agentID: fake, sessionID: session),
            cwd: cwd.map { URL(fileURLWithPath: $0, isDirectory: true) }, at: at)
    }

    func eventually(_ what: String = "", _ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    func status(_ setup: Setup, _ session: String) -> SessionStatus? {
        setup.module.store.table[SessionKey(agentID: Self.fake, sessionID: session)]?.status
    }

    @Test func theSourceRunsOnlyForAConnectedAdapterWithASupportedVersion() async throws {
        let notConnected = try await start(connected: ["claude"])
        #expect(notConnected.watcher.starts == 0)
        await notConnected.module.stop()

        let unsupported = try await start(support: .unsupported(AgentVersion(raw: "9.9.9")))
        #expect(unsupported.watcher.starts == 0)
        await unsupported.module.stop()

        let notInstalled = try await start(support: .notInstalled)
        #expect(notInstalled.watcher.starts == 0)
        await notInstalled.module.stop()

        let running = try await start()
        #expect(running.watcher.starts == 1)
        #expect(running.watcher.home == Self.home)
        await running.module.refreshAdapterSupport()
        #expect(running.watcher.starts == 1)
        await running.module.stop()
        #expect(await eventually { running.watcher.terminations == 1 })
    }

    @Test func disconnectingTheAdapterStopsTheSource() async throws {
        let setup = try await start()
        try await setup.context.fakeSettings.set(["claude"], for: "adapters")
        await setup.module.refreshAdapterSupport()
        #expect(await eventually { setup.watcher.terminations == 1 })
        await setup.module.stop()
    }

    @Test func workingThenDoneFlowsThroughTheReducer() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([.sessionStart(Self.context("a", at: t), model: "m")])
        setup.watcher.send([.promptSubmit(Self.context("a", at: t.addingTimeInterval(1)))])
        #expect(await eventually { status(setup, "a") == .working })
        setup.watcher.send([.turnEnd(Self.context("a", at: t.addingTimeInterval(5)))])
        #expect(await eventually { status(setup, "a") == .done })
        await setup.module.stop()
    }

    @Test func twoConcurrentSessionsStaySeparate() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([
            .promptSubmit(Self.context("a", cwd: "/work/a", at: t)),
            .promptSubmit(Self.context("b", cwd: "/work/b", at: t)),
        ])
        setup.watcher.send([.turnEnd(Self.context("a", cwd: "/work/a", at: t.addingTimeInterval(2)))])
        #expect(await eventually { status(setup, "a") == .done && status(setup, "b") == .working })
        #expect(setup.module.store.table.count == 2)
        await setup.module.stop()
    }

    @Test func aResumedSessionIsOneRowNotTwo() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([.sessionStart(Self.context("a", at: t)), .turnEnd(Self.context("a", at: t))])
        setup.watcher.send([.promptSubmit(Self.context("a", at: t.addingTimeInterval(60)))])
        #expect(await eventually { status(setup, "a") == .working })
        #expect(setup.module.store.table.count == 1)
        await setup.module.stop()
    }

    @Test func aTranscriptNeverMakesASessionBlockedOrFailed() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([
            .promptSubmit(Self.context("a", at: t)),
            .needsInput(Self.context("a", at: t.addingTimeInterval(1)), reason: .permissionPrompt, message: nil),
            .sessionError(Self.context("a", at: t.addingTimeInterval(2)), message: "x"),
        ])
        #expect(await eventually { status(setup, "a") != nil })
        #expect(status(setup, "a") == .working)
        await setup.module.stop()
    }

    // MARK: Dedupe against hook events

    func hook(_ setup: Setup, _ session: String, cwd: String?, at: Date) throws {
        setup.context.fakeEvents.send(try Hook.message("turn.end", session: session, at: at, cwd: cwd))
    }

    @Test func aHookEventWithAnotherThreadIdJoinsTheTranscriptSessionOfTheSameFolder() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([.promptSubmit(Self.context("rollout-1", at: t))])
        #expect(await eventually { status(setup, "rollout-1") == .working })
        try hook(setup, "thread-9", cwd: "/work/p", at: t.addingTimeInterval(3))
        #expect(await eventually { status(setup, "rollout-1") == .done })
        #expect(status(setup, "thread-9") == nil)
        #expect(setup.module.store.table.count == 1)
        // The match is remembered: the next hook event of that id needs no folder.
        setup.watcher.send([.promptSubmit(Self.context("rollout-1", at: t.addingTimeInterval(10)))])
        #expect(await eventually { status(setup, "rollout-1") == .working })
        try hook(setup, "thread-9", cwd: nil, at: t.addingTimeInterval(12))
        #expect(await eventually { status(setup, "rollout-1") == .done })
        #expect(setup.module.store.table.count == 1)
        await setup.module.stop()
    }

    @Test func aHookEventWithTheSameIdIsLeftAlone() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([.promptSubmit(Self.context("same", at: t))])
        #expect(await eventually { status(setup, "same") == .working })
        try hook(setup, "same", cwd: "/work/p", at: t.addingTimeInterval(3))
        #expect(await eventually { status(setup, "same") == .done })
        #expect(setup.module.store.table.count == 1)
        await setup.module.stop()
    }

    @Test func theMostRecentSessionOfTheFolderTakesTheHookEvent() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([
            .promptSubmit(Self.context("old", at: t)), .promptSubmit(Self.context("new", at: t.addingTimeInterval(20))),
        ])
        #expect(await eventually { setup.module.store.table.count == 2 })
        try hook(setup, "thread-9", cwd: "/work/p", at: t.addingTimeInterval(30))
        #expect(await eventually { status(setup, "new") == .done })
        #expect(status(setup, "old") == .working)
        await setup.module.stop()
    }

    @Test func aHookEventForAnotherFolderOrTooLateMakesItsOwnSession() async throws {
        let setup = try await start()
        let t = Date()
        setup.watcher.send([.promptSubmit(Self.context("a", at: t))])
        #expect(await eventually { status(setup, "a") == .working })
        try hook(setup, "other-folder", cwd: "/work/other", at: t.addingTimeInterval(3))
        try hook(setup, "no-folder", cwd: nil, at: t.addingTimeInterval(3))
        try hook(setup, "too-late", cwd: "/work/p", at: t.addingTimeInterval(3 * 3600))
        #expect(await eventually { setup.module.store.table.count == 4 })
        #expect(status(setup, "a") == .working)
        await setup.module.stop()
    }

    @Test func withoutARunningSourceHookEventsAreUnchanged() async throws {
        let setup = try await start(connected: ["claude"])
        let t = Date()
        try hook(setup, "thread-9", cwd: "/work/p", at: t)
        #expect(await eventually { status(setup, "thread-9") == .done })
        await setup.module.stop()
    }

    @Test func theLinkerRewritesOnlyTheSessionKey() {
        let at = Date(timeIntervalSince1970: 100)
        let linker = TranscriptSessionLinker()
        linker.record([.promptSubmit(Self.context("r", at: at))], agent: Self.fake)
        let hook = AgentEvent.turnEnd(Self.context("t", at: at.addingTimeInterval(1)), backgroundTasks: 2)
        let linked = linker.relink([hook])
        #expect(linked.first?.context.sessionKey.sessionID == "r")
        #expect(linked.first?.context.at == at.addingTimeInterval(1))
        #expect(linked.first?.name == .turnEnd)
        linker.forget(agent: Self.fake)
        #expect(linker.relink([hook]) == [hook])
    }

    // MARK: Source priority (native hooks, then transcript, then notify)

    @Test func aNativeHookEventKeepsItsOwnSessionEvenWhenTheFolderMatches() {
        let at = Date(timeIntervalSince1970: 100)
        let linker = TranscriptSessionLinker()
        linker.record([.promptSubmit(Self.context("rollout-old", at: at))], agent: Self.fake)
        let native = AgentEvent.sessionStart(Self.context("hook-new", at: at.addingTimeInterval(5)))
        #expect(linker.relink([native], native: true) == [native])
        // The same event as a `notify`-style one would join the transcript session by folder.
        #expect(linker.relink([native]).first?.context.sessionKey.sessionID == "rollout-old")
    }

    @Test func aTurnEndFromNotifyOrTheTranscriptRepeatingANativeOneIsDropped() {
        let at = Date(timeIntervalSince1970: 100)
        let linker = TranscriptSessionLinker()
        let native = AgentEvent.turnEnd(Self.context("s", at: at))
        _ = linker.relink([native], native: true)
        let notify = AgentEvent.turnEnd(Self.context("s", at: at.addingTimeInterval(2)))
        #expect(linker.relink([notify]).isEmpty)
        #expect(linker.dropRepeatedTurnEnds([notify]).isEmpty)
        // Another session, or a much later turn, is not a repeat.
        let other = AgentEvent.turnEnd(Self.context("other", at: at.addingTimeInterval(2)))
        #expect(linker.dropRepeatedTurnEnds([other]) == [other])
        let later = AgentEvent.turnEnd(Self.context("s", at: at.addingTimeInterval(120)))
        #expect(linker.dropRepeatedTurnEnds([later]) == [later])
    }

    @Test func nativeWorkLiftsTheTurnEndRule() {
        let at = Date(timeIntervalSince1970: 100)
        let linker = TranscriptSessionLinker()
        _ = linker.relink([.turnEnd(Self.context("s", at: at))], native: true)
        _ = linker.relink([.promptSubmit(Self.context("s", at: at.addingTimeInterval(1)))], native: true)
        let end = AgentEvent.turnEnd(Self.context("s", at: at.addingTimeInterval(3)))
        #expect(linker.dropRepeatedTurnEnds([end]) == [end])
    }
}
