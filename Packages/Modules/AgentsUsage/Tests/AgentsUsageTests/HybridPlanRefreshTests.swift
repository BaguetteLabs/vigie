import AgentKit
import Foundation
import ModuleKit
import Testing
import VigieUI
import os

@testable import AgentsUsage

/// A provider on `claude_code`: records the trigger of each fetch; only `.user` "reads the Keychain".
final class HybridProvider: UsageProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _triggers: [UsageFetchTrigger] = []
    private var _fresh: UsageSnapshot?
    var bridgeMissing = false
    var background: Result<UsageSnapshot, PlanUsageError>
    let user: Result<UsageSnapshot, PlanUsageError>

    init(background: Result<UsageSnapshot, PlanUsageError>, user: Result<UsageSnapshot, PlanUsageError>) {
        self.background = background
        self.user = user
    }

    var triggers: [UsageFetchTrigger] { lock.withLock { _triggers } }
    var fresh: UsageSnapshot? {
        get { lock.withLock { _fresh } }
        set { lock.withLock { _fresh = newValue } }
    }

    var id: AgentID { "claude" }
    var name: LocalizedStringResource { "Claude" }
    var refreshInterval: Duration { .seconds(300) }
    var externalCredential: ExternalCredentialDescriptor? { externalLogin }

    func fetch(context: any AdapterContext) async throws -> UsageSnapshot {
        try await fetch(
            context: context, account: AgentAccount(id: .default, label: "", location: nil), trigger: .background)
    }

    func fetch(context: any AdapterContext, account: AgentAccount, trigger: UsageFetchTrigger) async throws
        -> UsageSnapshot
    {
        lock.withLock { _triggers.append(trigger) }
        return try (trigger == .user ? user : background).get()
    }

    func supportsManualRefresh(context: any AdapterContext, account: AgentAccount) -> Bool { true }
    func freshLocalSnapshot(context: any AdapterContext, account: AgentAccount) async -> UsageSnapshot? { fresh }
    func localSourceMissing(context: any AdapterContext, account: AgentAccount) -> Bool { bridgeMissing }
}

struct HybridAdapter: AgentAdapter {
    let provider: HybridProvider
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

@MainActor @Suite struct HybridPlanRefreshTests {
    let clock = FakeClock(Date(timeIntervalSince1970: 1_793_000_000))

    func harness(_ provider: HybridProvider) throws -> (AgentsUsageModule, FakeModuleContext) {
        let store = MemoryAdapterSettings(["usage_providers": ["local", "plan"], "plan_auth": "claude_code"])
        let adapterContext = AdapterContextBox(
            settings: ReadOnlyAdapterSettings(store), secrets: ConsentSecrets(), executables: NoExecutables(),
            http: CountingHTTP(), log: Logger(subsystem: "test", category: "claude"))
        let clock = clock
        let module = AgentsUsageModule(
            adapters: AgentAdapters([HybridAdapter(provider: provider)]), contexts: ["claude": adapterContext],
            adapterSettingsStores: ["claude": store], now: { clock.now })
        return (module, try FakeModuleContext(directory: Sandbox().storage))
    }

    @Test func launchScheduleViewOpenAndLocalJobNeverAskForAUserRead() async throws {
        let provider = HybridProvider(
            background: .failure(.manualRefreshNeeded),
            user: .success(UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now)))
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        await module.refreshPlans()
        await module.expandedViewDidAppear()
        await module.refreshLocalPlans()
        #expect(!provider.triggers.isEmpty && provider.triggers.allSatisfy { $0 == .background })
        #expect(context.recordingNotifier.posted.isEmpty)
        await module.stop()
    }

    @Test func aManualRefreshAsksForAUserReadAndUpdatesTheWindows() async throws {
        let snapshot = UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now)
        let provider = HybridProvider(background: .failure(.manualRefreshNeeded), user: .success(snapshot))
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        #expect(module.planState(for: "claude")?.isStale == true)
        #expect(module.supportsManualPlanRefresh("claude"))
        await module.refreshPlanNow("claude")
        #expect(provider.triggers.filter { $0 == .user }.count == 1)
        let state = try #require(module.planState(for: "claude"))
        #expect(state.windows == [fiveHour] && !state.isStale && state.lastError == nil)
        await module.stop()
    }

    @Test func staleValuesShowRefreshAndTheBridgeHintOnlyWhenTheBridgeNeverRan() async throws {
        let old = UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now.addingTimeInterval(-7200), isStale: true)
        let provider = HybridProvider(background: .success(old), user: .failure(.credentialDenied))
        provider.bridgeMissing = true
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        let card = try #require(module.usageTabSnapshot().providers.first)
        #expect(card.refresh == UsageCardRefresh(showsBridgeHint: true))
        #expect(card.meta.stale == "STALE · \(PlanState.timeText(old.fetchedAt))")
        provider.bridgeMissing = false
        #expect(module.usageTabSnapshot().providers.first?.refresh == UsageCardRefresh(showsBridgeHint: false))
        await module.stop()
    }

    @Test func freshValuesShowNoRefresh() async throws {
        let fresh = UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now)
        let provider = HybridProvider(background: .success(fresh), user: .success(fresh))
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        #expect(module.usageTabSnapshot().providers.first?.refresh == nil)
        await module.stop()
    }

    @Test func anOlderCaptureNeverReplacesNewerWindows() async throws {
        let recent = UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now)
        let oldCapture = UsageSnapshot(windows: [weekly], fetchedAt: clock.now.addingTimeInterval(-9000), isStale: true)
        let provider = HybridProvider(background: .success(oldCapture), user: .success(recent))
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        await module.refreshPlanNow("claude")
        #expect(module.planState(for: "claude")?.windows == [fiveHour])
        clock.advance(1800)
        await module.refreshPlans()
        let state = try #require(module.planState(for: "claude"))
        #expect(state.windows == [fiveHour] && state.isStale && state.fetchedAt == recent.fetchedAt)
        #expect(state.lastError == nil)
        await module.stop()
    }

    @Test func aFreshCaptureIsPickedUpEvery30SecondsWithoutFetching() async throws {
        let provider = HybridProvider(background: .failure(.manualRefreshNeeded), user: .failure(.credentialDenied))
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        let before = provider.triggers.count
        provider.fresh = UsageSnapshot(windows: [fiveHour, weekly], fetchedAt: clock.now)
        await module.refreshLocalPlans()
        #expect(provider.triggers.count == before)
        let state = try #require(module.planState(for: "claude"))
        #expect(state.windows == [fiveHour, weekly] && !state.isStale)
        await module.stop()
    }

    @Test func grantingConsentIsAUserRead() async throws {
        let provider = HybridProvider(
            background: .failure(.consentRequired),
            user: .success(UsageSnapshot(windows: [fiveHour], fetchedAt: clock.now)))
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        try await module.grantPlanConsent(for: "claude")
        #expect(provider.triggers.filter { $0 == .user }.count == 1)
        await module.stop()
    }

    @Test func manualRefreshNeededRaisesNoAlertAndSettingsSaysWhatToDo() async throws {
        let provider = HybridProvider(background: .failure(.manualRefreshNeeded), user: .failure(.manualRefreshNeeded))
        let (module, context) = try harness(provider)
        try await module.start(context: context)
        await module.waitForInitialPlanRefresh()
        let state = try #require(module.planState(for: "claude"))
        #expect(state.lastError == .manualRefreshNeeded && state.isStale)
        #expect(context.recordingNotifier.posted.isEmpty)
        #expect(PlanSettingsText.status(state) == "Press Refresh to update")
        await module.stop()
    }
}
