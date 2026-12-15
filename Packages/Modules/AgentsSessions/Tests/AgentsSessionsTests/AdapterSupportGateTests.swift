import AgentKit
import Foundation
import ModuleKit
import Synchronization
import Testing

@testable import AgentsSessions

@MainActor @Suite struct AdapterSupportGateTests {
    nonisolated static let v = AgentVersion(raw: "9.9.9 (Fake)")

    struct Run {
        let module: AgentsSessionsModule
        let notifier: RecordingNotifier
    }

    /// Starts the module with a fake adapter in `support`, sends one `prompt.submit` and drains.
    func run(_ support: AdapterSupport) async throws -> Run {
        let notifier = RecordingNotifier()
        let context = FakeModuleContext(notifier: notifier)
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([FakeAdapter(supportState: support)]), terminals: TerminalAdapters([]),
            liveness: FakeLiveness())
        try await module.start(context: context)
        // Sent right after start: before the version check finishes, so the gate must buffer, not drop.
        context.fakeEvents.send(try Hook.message("prompt.submit", at: Date()))
        context.fakeEvents.finish()
        await module.eventTask?.value
        return Run(module: module, notifier: notifier)
    }

    func supportAlerts(_ notifier: RecordingNotifier) -> [NotifierEvent] {
        notifier.events.filter { $0.kind == "setup.problem" }
    }

    @Test(arguments: [AdapterSupport.supported(v), .assumed(v)])
    func supportedVersionsLetEventsThrough(_ support: AdapterSupport) async throws {
        let r = try await run(support)
        #expect(r.module.sessions.count == 1)
        #expect(r.module.adapterSupport["fake"] == support)
        #expect(supportAlerts(r.notifier).isEmpty)
    }

    @Test func unsupportedVersionDropsEventsAndAlerts() async throws {
        let r = try await run(.unsupported(Self.v))
        #expect(r.module.sessions.isEmpty)
        let alerts = supportAlerts(r.notifier)
        #expect(alerts.count == 1)
        let alert = try #require(alerts.first)
        #expect(alert.title == "Fake adapter: CLI version 9.9.9 unsupported")
        #expect(alert.category == "AGENT")
        #expect(alert.severity == .warn)
        #expect(alert.dedupeKey == "support:fake")
        #expect(alert.action == .openSettings(pane: "agents.sessions"))
        #expect(alert.body?.isEmpty == false)

        // Checking again does not re-post; a supported version resolves it.
        await r.module.refreshAdapterSupport()
        #expect(supportAlerts(r.notifier).count == 1)
        r.module.updateSupportAlert(FakeAdapter(), support: .supported(Self.v))
        #expect(r.notifier.openKinds.contains("setup.problem") == false)
        await r.module.stop()
    }

    @Test func notInstalledDropsEventsWithoutAlert() async throws {
        let r = try await run(.notInstalled)
        #expect(r.module.sessions.isEmpty)
        #expect(supportAlerts(r.notifier).isEmpty)
    }

    @Test func pipelineGatesPerAdapter() throws {
        let pipeline = HookPipeline(
            adapters: AgentAdapters([FakeAdapter()]), log: .init(subsystem: "test", category: "gate"))
        let message = try Hook.message("prompt.submit", at: Date())
        #expect(pipeline.normalize(message).isEmpty)
        pipeline.setSupport(.assumed(Self.v), for: "fake")
        #expect(pipeline.normalize(message).count == 1)
        pipeline.setSupport(.unsupported(Self.v), for: "fake")
        #expect(pipeline.normalize(message).isEmpty)
    }

    @Test func stopResolvesTheAlert() async throws {
        let r = try await run(.unsupported(Self.v))
        #expect(r.notifier.openKinds.contains("setup.problem"))
        await r.module.stop()
        #expect(r.notifier.openKinds.contains("setup.problem") == false)
    }

    @Test func unknownVersionLetsEventsThroughWithoutAlert() async throws {
        let r = try await run(.unknown)
        #expect(r.module.sessions.count == 1)
        #expect(r.module.adapterSupport["fake"] == .unknown)
        #expect(supportAlerts(r.notifier).isEmpty)
        await r.module.stop()
    }
}

/// An adapter whose version check answers from a script, then repeats the last answer.
final class ScriptedVersionAdapter: AgentAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [AgentVersion?]
    private(set) var checks = 0
    private let inner = FakeAdapter()

    init(_ answers: [AgentVersion?]) { self.answers = answers }

    var id: AgentID { inner.id }
    var name: LocalizedStringResource { inner.name }
    var capabilities: Set<AgentCapability> { inner.capabilities }
    static let matrix = VersionSupportMatrix(
        testedRanges: [AgentVersion.Semver(2, 1, 0)...AgentVersion.Semver(2, 1, 319)], assumesNewerPatches: true)

    func detectVersion(context: any AdapterContext) async -> AgentVersion? {
        lock.withLock {
            checks += 1
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
    }
    func support(for version: AgentVersion?) -> AdapterSupport { Self.matrix.support(for: version) }
    func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] { inner.normalize(hook, sentAt: sentAt) }
}

/// An adapter whose first version check waits until the test releases it; later checks answer at once.
final class GatedVersionAdapter: AgentAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private let firstAnswer: AgentVersion?
    private let inner = FakeAdapter()

    init(firstAnswer: AgentVersion?) { self.firstAnswer = firstAnswer }

    var id: AgentID { inner.id }
    var name: LocalizedStringResource { inner.name }
    var capabilities: Set<AgentCapability> { inner.capabilities }

    var isBlocked: Bool { lock.withLock { continuation != nil } }
    func release() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }

    func detectVersion(context: any AdapterContext) async -> AgentVersion? {
        let first = lock.withLock { () -> Bool in
            calls += 1
            return calls == 1
        }
        guard first else { return AgentVersion(raw: "") }
        await withCheckedContinuation { next in lock.withLock { continuation = next } }
        return firstAnswer
    }
    func support(for version: AgentVersion?) -> AdapterSupport {
        ScriptedVersionAdapter.matrix.support(for: version)
    }
    func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] { inner.normalize(hook, sentAt: sentAt) }
}

/// Records the delays the module asks to wait and lets a test release each wait.
final class RetryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var delays: [Duration] = []
    var requested: [Duration] { lock.withLock { delays } }
    func sleep(_ delay: Duration) async throws {
        lock.withLock { delays.append(delay) }
        await Task.yield()
        try Task.checkCancellation()
    }
}

@MainActor @Suite struct VersionRetryTests {
    static let timedOut = AgentVersion(raw: "")

    func start(_ adapter: ScriptedVersionAdapter, clock: RetryClock, blockAfter: Int = .max) async throws -> (
        AgentsSessionsModule, RecordingNotifier
    ) {
        let notifier = RecordingNotifier()
        let context = FakeModuleContext(notifier: notifier)
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([adapter]), terminals: TerminalAdapters([]), liveness: FakeLiveness(),
            versionRetryDelays: [.seconds(5), .seconds(15)],
            retrySleep: { delay in
                try await clock.sleep(delay)
                // Hold the loop after `blockAfter` waits so a test can observe it.
                if clock.requested.count >= blockAfter { try await Task.sleep(for: .seconds(3600)) }
            })
        try await module.start(context: context)
        // The first check runs in the event task; wait for its answer.
        while module.adapterSupport["fake"] == nil { await Task.yield() }
        return (module, notifier)
    }

    func settle(_ module: AgentsSessionsModule) async {
        while let task = module.versionRetryTasks.values.first { await task.value }
    }

    @Test func timeoutIsUnknownThenAssumedOnRetry() async throws {
        let adapter = ScriptedVersionAdapter([Self.timedOut, AgentVersion(raw: "2.1.336 (Claude Code)")])
        let clock = RetryClock()
        let (module, notifier) = try await start(adapter, clock: clock)
        await settle(module)
        #expect(module.adapterSupport["fake"] == .assumed(AgentVersion(raw: "2.1.336 (Claude Code)")))
        #expect(clock.requested == [.seconds(5)])
        #expect(notifier.events.filter { $0.kind == "setup.problem" }.isEmpty)
        #expect(adapter.checks == 2)
        await module.stop()
    }

    @Test func retryResolvesAnExistingAlert() async throws {
        let adapter = ScriptedVersionAdapter([AgentVersion(raw: "2.2.0"), Self.timedOut, AgentVersion(raw: "2.1.5")])
        let clock = RetryClock()
        let (module, notifier) = try await start(adapter, clock: clock)
        #expect(notifier.openKinds.contains("setup.problem"))
        // The setting changes: the check runs again and ends unknown, which resolves the alert and retries.
        await module.refreshAdapterSupport()
        #expect(module.adapterSupport["fake"] == .unknown)
        #expect(notifier.openKinds.contains("setup.problem") == false)
        await settle(module)
        #expect(module.adapterSupport["fake"] == .supported(AgentVersion(raw: "2.1.5")))
        await module.stop()
    }

    @Test func outOfRangeVersionsStayUnsupportedWithAlertAndNoRetry() async throws {
        for raw in ["2.2.0", "1.9.0", "command not found"] {
            let adapter = ScriptedVersionAdapter([AgentVersion(raw: raw)])
            let clock = RetryClock()
            let (module, notifier) = try await start(adapter, clock: clock)
            #expect(module.adapterSupport["fake"] == .unsupported(AgentVersion(raw: raw)))
            #expect(notifier.events.filter { $0.kind == "setup.problem" }.count == 1)
            #expect(module.versionRetryTasks.isEmpty)
            #expect(clock.requested.isEmpty)
            await module.stop()
        }
    }

    @Test func delaysGrowThenCap() async throws {
        let adapter = ScriptedVersionAdapter([
            Self.timedOut, Self.timedOut, Self.timedOut, Self.timedOut, AgentVersion(raw: "2.1.1"),
        ])
        let clock = RetryClock()
        let (module, _) = try await start(adapter, clock: clock)
        await settle(module)
        #expect(clock.requested == [.seconds(5), .seconds(15), .seconds(600), .seconds(600)])
        #expect(adapter.checks == 5)
        await module.stop()
    }

    @Test func retriesStopAfterSuccess() async throws {
        let adapter = ScriptedVersionAdapter([Self.timedOut, AgentVersion(raw: "2.1.1")])
        let clock = RetryClock()
        let (module, _) = try await start(adapter, clock: clock)
        await settle(module)
        for _ in 0..<20 { await Task.yield() }
        #expect(adapter.checks == 2)
        #expect(clock.requested.count == 1)
        #expect(module.versionRetryTasks.isEmpty)
        await module.stop()
    }

    @Test func stopCancelsPendingRetries() async throws {
        let adapter = ScriptedVersionAdapter([Self.timedOut])
        let clock = RetryClock()
        let (module, _) = try await start(adapter, clock: clock, blockAfter: 1)
        let task = try #require(module.versionRetryTasks["fake"])
        await module.stop()
        #expect(module.versionRetryTasks.isEmpty)
        await task.value
        #expect(adapter.checks == 1)
    }

    @Test func anOldRetryTaskNeverDropsANewerOne() async throws {
        let adapter = GatedVersionAdapter(firstAnswer: AgentVersion(raw: "2.1.1"))
        let sleeps = Mutex(0)
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([adapter]), terminals: TerminalAdapters([]), liveness: FakeLiveness(),
            versionRetryDelays: [.seconds(5)],
            retrySleep: { _ in
                // The first wait ends at once; the next ones last until the task is cancelled.
                let count = sleeps.withLock { count -> Int in
                    count += 1
                    return count
                }
                if count > 1 { try await Task.sleep(for: .seconds(3600)) }
            })
        module.scheduleVersionRetry(of: adapter)
        let old = try #require(module.versionRetryTasks["fake"])
        while !adapter.isBlocked { await Task.yield() }  // the old task is inside its version check

        module.scheduleVersionRetry(of: adapter)  // cancels the old task and replaces it
        let newer = try #require(module.versionRetryTasks["fake"])
        adapter.release()
        await old.value

        #expect(module.versionRetryTasks["fake"] != nil)  // the newer task is still owned, so still cancellable
        await module.stop()
        await newer.value
        #expect(module.versionRetryTasks.isEmpty)
    }

    @Test func aRefreshThatFinishesAfterStopSchedulesNoRetry() async throws {
        let adapter = GatedVersionAdapter(firstAnswer: Self.timedOut)
        let module = AgentsSessionsModule(
            adapters: AgentAdapters([adapter]), terminals: TerminalAdapters([]), liveness: FakeLiveness(),
            versionRetryDelays: [.seconds(5)], retrySleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let refresh = Task { await module.refreshAdapterSupport() }
        while !adapter.isBlocked { await Task.yield() }
        await module.stop()
        adapter.release()
        await refresh.value
        #expect(module.versionRetryTasks.isEmpty)
        module.scheduleVersionRetry(of: adapter)
        #expect(module.versionRetryTasks.isEmpty)
    }
}
