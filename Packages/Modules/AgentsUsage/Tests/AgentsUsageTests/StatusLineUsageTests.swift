import AgentKit
import Foundation
import ModuleKit
import Testing
import os

@testable import AgentsUsage

/// A provider whose source is a local file (`plan_auth = statusline`): answers from a script, no network.
final class LocalSourceProvider: UsageProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Result<UsageSnapshot, PlanUsageError>]
    private var _fetches = 0
    var fetches: Int { lock.withLock { _fetches } }

    init(_ script: [Result<UsageSnapshot, PlanUsageError>]) { self.script = script }

    var id: AgentID { "claude" }
    var name: LocalizedStringResource { "Claude" }
    var refreshInterval: Duration { .seconds(300) }

    func fetch(context: any AdapterContext) async throws -> UsageSnapshot {
        let next = lock.withLock {
            _fetches += 1
            return script.count > 1 ? script.removeFirst() : script[0]
        }
        return try next.get()
    }

    func usesLocalSource(context: any AdapterContext, account: AgentAccount) -> Bool {
        context.settings.value("plan_auth", as: String.self) == "statusline"
    }
}

struct LocalAdapter: AgentAdapter {
    let provider: LocalSourceProvider
    var id: AgentID { "claude" }
    var name: LocalizedStringResource { "Claude Code" }
    var capabilities: Set<AgentCapability> { [.usage] }
    var settings: [SettingDescriptor] {
        [
            SettingDescriptor(key: "usage_providers", label: "Sources", kind: .list(of: .string, default: ["local"])),
            SettingDescriptor(
                key: "plan_auth", label: "Auth",
                kind: .enumeration(options: ["token", "claude_code", "statusline"], default: "token"), scope: .local),
        ]
    }
    var usageProvider: (any UsageProvider)? { provider }
    func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] { [] }
}

@MainActor @Suite struct StatusLineUsageTests {
    let clock = FakeClock(Date(timeIntervalSince1970: 1_793_000_000))

    func harness(auth: String, _ script: [Result<UsageSnapshot, PlanUsageError>]) throws -> (
        AgentsUsageModule, LocalSourceProvider, FakeModuleContext, CountingHTTP
    ) {
        let store = MemoryAdapterSettings(["usage_providers": ["local", "plan"], "plan_auth": auth])
        let provider = LocalSourceProvider(script)
        let http = CountingHTTP()
        let adapterContext = AdapterContextBox(
            settings: ReadOnlyAdapterSettings(store), secrets: ConsentSecrets(), executables: NoExecutables(),
            http: http, log: Logger(subsystem: "test", category: "claude"))
        let clock = clock
        let module = AgentsUsageModule(
            adapters: AgentAdapters([LocalAdapter(provider: provider)]), contexts: ["claude": adapterContext],
            adapterSettingsStores: ["claude": store], now: { clock.now })
        return (module, provider, FakeModuleContext(directory: try Sandbox().storage), http)
    }

    @Test func aLocalSourceIsReadEvery30SecondsWithoutNetwork() async throws {
        let snapshot = UsageSnapshot(windows: [fiveHour, weekly], fetchedAt: clock.now)
        let (module, provider, context, http) = try harness(auth: "statusline", [.success(snapshot)])
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        #expect(context.fakeScheduler.intervals.contains(.seconds(30)))
        #expect(context.fakeScheduler.intervals.contains(.seconds(300)))
        let before = provider.fetches
        await module.refreshLocalPlans()
        #expect(provider.fetches == before + 1)
        #expect(module.planState(for: "claude")?.windows == [fiveHour, weekly])
        #expect(http.count == 0)
        await module.stop()
    }

    @Test func aRemoteSourceIsNotReadByTheLocalJob() async throws {
        let snapshot = UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now)
        let (module, provider, context, _) = try harness(auth: "token", [.success(snapshot)])
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        let before = provider.fetches
        await module.refreshLocalPlans()
        #expect(provider.fetches == before)
        await module.stop()
    }

    @Test func aStaleSnapshotIsKeptAndShownWithItsAge() async throws {
        let captured = clock.now.addingTimeInterval(-3600)
        let snapshot = UsageSnapshot(windows: [weekly], fetchedAt: captured, isStale: true)
        let (module, _, context, _) = try harness(auth: "statusline", [.success(snapshot)])
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        let state = try #require(module.planState(for: "claude"))
        #expect(state.windows == [weekly])
        #expect(state.isStale)
        #expect(state.fetchedAt == captured)
        #expect(state.lastError == nil)
        #expect(state.staleLabel == "STALE · \(PlanState.timeText(captured))")
        #expect(context.recordingNotifier.posted.isEmpty)
        await module.stop()
    }

    @Test func noDataRaisesNoAlertAndSettingsSaysWhatIsAwaited() async throws {
        let (module, _, context, _) = try harness(auth: "statusline", [.failure(.noData)])
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        let state = try #require(module.planState(for: "claude"))
        #expect(state.windows.isEmpty)
        #expect(state.lastError == .noData)
        #expect(context.recordingNotifier.posted.isEmpty)
        #expect(PlanSettingsText.status(state) == "Waiting for the first value from the agent.")
        await module.stop()
    }

    @Test func theLocalValueReplacesNoDataWhenTheFileAppears() async throws {
        let snapshot = UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now)
        let (module, _, context, _) = try harness(auth: "statusline", [.failure(.noData), .success(snapshot)])
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        #expect(module.planState(for: "claude")?.lastError == .noData)
        await module.refreshLocalPlans()
        let state = try #require(module.planState(for: "claude"))
        #expect(state.windows == [fiveHour] && state.lastError == nil && !state.isStale)
        await module.stop()
    }
}
