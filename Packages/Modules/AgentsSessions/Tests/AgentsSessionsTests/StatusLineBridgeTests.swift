import AgentKit
import Foundation
import ModuleKit
import Testing
import os

@testable import AgentsSessions

/// An adapter with hooks and a status line bridge, each "installed" independently.
final class BridgeFakeAdapter: AgentAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var _hooks = false
    private var _bridge = false
    private var _bridgePlans = 0
    var missingFolder = false
    var bridgeError: (any Error)?

    var id: AgentID { "fake" }
    var name: LocalizedStringResource { "Fake Agent" }
    var capabilities: Set<AgentCapability> { [.hooks, .usage] }
    var supportsStatusLineBridge: Bool { true }

    var hooks: Bool {
        get { lock.withLock { _hooks } }
        set { lock.withLock { _hooks = newValue } }
    }
    var bridge: Bool {
        get { lock.withLock { _bridge } }
        set { lock.withLock { _bridge = newValue } }
    }
    var bridgePlans: Int { lock.withLock { _bridgePlans } }

    func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] { [] }

    private func diff(_ file: String, _ new: String, _ summary: String) -> ConfigDiff {
        ConfigDiff(
            path: URL(fileURLWithPath: "/tmp/\(file)"), baseHash: nil, oldText: "{}", newText: new, summary: summary)
    }

    func integrationPlan(context: any AdapterContext, inputs: IntegrationInputs) async throws -> [ConfigDiff] {
        hooks ? [] : [diff("hooks.json", "{\"hooks\":1}", "Add hooks")]
    }
    func removalPlan(context: any AdapterContext, inputs: IntegrationInputs) async throws -> [ConfigDiff] {
        hooks ? [diff("hooks.json", "{}", "Remove hooks")] : []
    }

    func statusLinePlan(context: any AdapterContext, inputs: IntegrationInputs, account: AgentAccount)
        async throws -> [ConfigDiff]
    {
        lock.withLock { _bridgePlans += 1 }
        if let bridgeError { throw bridgeError }
        if missingFolder { throw MissingAccountLocation(account: account.id, path: "~/.fake") }
        return bridge ? [] : [diff("bridge.json", "{\"statusLine\":1}", "Add the status line")]
    }
    func statusLineRemovalPlan(context: any AdapterContext, inputs: IntegrationInputs, account: AgentAccount)
        async throws -> [ConfigDiff]
    {
        if missingFolder { return [] }
        return bridge ? [diff("bridge.json", "{}", "Remove the status line")] : []
    }
}

final class BridgeInstaller: IntegrationInstaller, @unchecked Sendable {
    let adapter: BridgeFakeAdapter
    private let lock = NSLock()
    private(set) var applied: [IntegrationPreview] = []
    init(adapter: BridgeFakeAdapter) { self.adapter = adapter }
    var cliPath: String { "/Users/test/.local/bin/vigie-dev" }

    func preview(_ diffs: [ConfigDiff], adapterID: String, action: IntegrationAction) async throws
        -> IntegrationPreview
    {
        IntegrationPreview(
            adapterID: adapterID, action: action,
            files: diffs.map { IntegrationFileChange(diff: $0, unifiedDiff: "+x", stale: false) })
    }

    func apply(_ preview: IntegrationPreview) async throws -> IntegrationResult {
        lock.withLock { applied.append(preview) }
        let isBridge = preview.adapterID.hasSuffix("-statusline")
        if isBridge { adapter.bridge = preview.action == .install } else { adapter.hooks = preview.action == .install }
        return IntegrationResult(appliedPaths: preview.diffs.map(\.path), backupPaths: [])
    }
}

@MainActor @Suite struct StatusLineBridgeTests {
    let adapter = BridgeFakeAdapter()
    let installer: BridgeInstaller
    let settings = FakeSettings(values: ["adapters": ["claude"]])

    init() { installer = BridgeInstaller(adapter: adapter) }

    func model() -> AgentIntegrationsModel {
        AgentIntegrationsModel(
            adapters: AgentAdapters([adapter]), contexts: [:], installer: installer, settings: settings,
            homeDirectory: URL(fileURLWithPath: "/Users/test"), log: Logger(subsystem: "test", category: "test"))
    }

    @Test func theBridgeIsOfferedOnlyWhenTheAdapterSupportsItAndStartsNotInstalled() async {
        let model = model()
        #expect(model.rows[0].supportsBridge)
        await model.refresh()
        #expect(model.rows[0].bridge == .notInstalled)
        #expect(model.rows[0].canInstallBridge && !model.rows[0].canRemoveBridge)
    }

    @Test func connectNeverPlansOrInstallsTheBridge() async {
        let model = model()
        await model.refresh()
        let plansAfterRefresh = adapter.bridgePlans
        await model.connect("fake")
        await model.confirm("fake")
        #expect(adapter.hooks)
        #expect(!adapter.bridge)
        #expect(adapter.bridgePlans == plansAfterRefresh + 1)  // only the status refresh after Apply
        #expect(installer.applied.map(\.adapterID) == ["fake"])
        #expect(model.rows[0].bridge == .notInstalled)
    }

    @Test func installShowsTheDiffFirstThenAppliesWithItsOwnRecord() async throws {
        let model = model()
        await model.refresh()
        await model.installStatusLine("fake")
        guard case .confirming(let preview, _) = model.rows[0].phase else {
            Issue.record("expected a diff to confirm, got \(model.rows[0].phase)")
            return
        }
        #expect(model.rows[0].kind == .statusLine)
        #expect(preview.adapterID == "fake-statusline")
        #expect(preview.diffs.first?.summary == "Add the status line")
        #expect(installer.applied.isEmpty)  // nothing written before Apply

        await model.confirm("fake")
        #expect(installer.applied.map(\.adapterID) == ["fake-statusline"])
        #expect(adapter.bridge && !adapter.hooks)
        #expect(model.rows[0].bridge == .installed)
        #expect(model.rows[0].status == .notConnected)  // hooks untouched
        #expect(settings.value("adapters", as: [String].self) == ["claude"])  // the adapter list is not changed
        #expect(model.rows[0].canRemoveBridge && !model.rows[0].canInstallBridge)
        guard case .applied(.install, let result) = model.rows[0].phase else {
            Issue.record("expected applied, got \(model.rows[0].phase)")
            return
        }
        #expect(IntegrationText.applied(.install, result, kind: .statusLine) == "Status line bridge installed.")
    }

    @Test func cancelWritesNothing() async {
        let model = model()
        await model.installStatusLine("fake")
        model.cancel("fake")
        #expect(model.rows[0].phase == .idle)
        #expect(installer.applied.isEmpty)
        #expect(!adapter.bridge)
    }

    @Test func removeRestoresAndKeepsTheHooks() async {
        adapter.hooks = true
        adapter.bridge = true
        let model = model()
        await model.refresh()
        #expect(model.rows[0].bridge == .installed && model.rows[0].status == .connected)
        await model.removeStatusLine("fake")
        guard case .confirming(let preview, _) = model.rows[0].phase else {
            Issue.record("expected a diff to confirm")
            return
        }
        #expect(preview.action == .remove)
        await model.confirm("fake")
        #expect(!adapter.bridge && adapter.hooks)
        #expect(model.rows[0].bridge == .notInstalled)
        #expect(model.rows[0].status == .connected)
    }

    @Test func aSettingsFileVigieCannotPlanLeavesTheBridgeUnavailableNotTheHooks() async {
        adapter.bridgeError = ClaudeLikeError.invalid
        let model = model()
        await model.refresh()
        #expect(model.rows[0].bridge == .unavailable)
        #expect(!model.rows[0].canInstallBridge && !model.rows[0].canRemoveBridge)
        #expect(model.rows[0].status == .notConnected)
        await model.installStatusLine("fake")
        guard case .failed = model.rows[0].phase else {
            Issue.record("expected a failure, got \(model.rows[0].phase)")
            return
        }
        #expect(installer.applied.isEmpty)
    }

    @Test func aMissingFolderIsSkippedInTheStatus() async {
        adapter.missingFolder = true
        let model = model()
        await model.refresh()
        #expect(model.rows[0].bridge == .unknown)
    }
}

enum ClaudeLikeError: Error { case invalid }
