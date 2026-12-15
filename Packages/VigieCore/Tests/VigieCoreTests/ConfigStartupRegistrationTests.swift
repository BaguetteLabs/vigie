import Foundation
import ModuleKit
import Testing

@testable import VigieCore

/// Adapter keys registered before `start()` are never reported as unknown, not even for a moment.
@MainActor
struct ConfigStartupRegistrationTests {
    let fixture = ConfigFixture()
    let adapterSettings = [
        SettingDescriptor(key: "usage_providers", label: "Usage providers", kind: .list(of: .string, default: [])),
        SettingDescriptor(key: "plan_auth", label: "Plan auth", kind: .string(default: "auto")),
    ]

    func makeStore(config: String, registerFirst: Bool) async throws -> ConfigStore {
        try fixture.writeConfig(config)
        let store = ConfigStore(
            environment: fixture.environment, manifests: [testManifest], watcher: ManualDirectoryWatcher(),
            debounce: .zero)
        if registerFirst {
            store.registerAdapter("claude", module: "agents.sessions", settings: adapterSettings)
        }
        await store.start()
        return store
    }

    let config = """
        [modules."agents.sessions".adapter.claude]
        usage_providers = ["a"]
        plan_auth = "keychain"
        """

    @Test func adapterKeysAreNotReportedWhenRegisteredBeforeStart() async throws {
        let store = try await makeStore(config: config, registerFirst: true)
        defer { store.stop() }
        #expect(store.problems.isEmpty)
        #expect(
            store.value(
                CoreSettings.adapterPath(module: "agents.sessions", adapter: "claude", "plan_auth"), as: String.self)
                == "keychain")
    }

    @Test func registeringAfterStartLeavesTheProblemsForNow() async throws {
        let store = try await makeStore(config: config, registerFirst: false)
        defer { store.stop() }
        #expect(store.problems.count == 2)
    }

    @Test func aTypoInAnAdapterTableIsStillReported() async throws {
        let store = try await makeStore(
            config: config + "\nplan_oauth = \"x\"\n", registerFirst: true)
        defer { store.stop() }
        #expect(store.problems.map(\.kind) == [.unknownKey])
        #expect(store.problems.first?.key?.hasSuffix("adapter.claude.plan_oauth") == true)
    }

    @Test func noSetupProblemIsPostedForRegisteredAdapterKeys() async throws {
        let store = try await makeStore(config: config, registerFirst: true)
        defer { store.stop() }
        let notifier = SetupRecordingNotifier()
        let reporter = SetupProblemReporter(
            configStore: store, hotkeys: HotkeyCenter(binding: FakeHotkeyBinding()), notifier: notifier)
        reporter.start()
        defer { reporter.stop() }
        #expect(notifier.events.isEmpty)
    }
}
