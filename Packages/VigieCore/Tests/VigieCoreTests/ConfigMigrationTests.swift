import Foundation
import ModuleKit
import Testing

@testable import VigieCore

/// Story 4.15: `[general] prevent_idle_sleep` moves to `[modules."agents.sessions"] hold_idle_sleep`, which Story 16.4 then moves to `local.toml`.
@MainActor @Suite struct ConfigMigrationTests {
    static let hold = ConfigKeyPath.module("agents.sessions", "hold_idle_sleep", scope: .local)
    static let old = ConfigKeyPath(["general", "prevent_idle_sleep"])

    @Test func theOldTrueValueIsKept() async throws {
        let fixture = ConfigFixture()
        let (store, _) = try await fixture.makeStore(
            manifests: [PowerServiceTests.sessionsManifest],
            config: "[general]\nhide_in_fullscreen = true\nprevent_idle_sleep = true\n")
        #expect(store.rawValue(at: Self.hold, in: .local) == .bool(true))
        #expect(store.rawValue(at: Self.old, in: .synced) == nil)
        #expect(store.value(Self.hold, as: Bool.self) == true)
        let text = try String(contentsOf: fixture.configURL, encoding: .utf8)
        #expect(!text.contains("prevent_idle_sleep"))
        #expect(text.contains("hide_in_fullscreen = true"))
    }

    @Test func theOldFalseValueIsKept() async throws {
        let fixture = ConfigFixture()
        let (store, _) = try await fixture.makeStore(
            manifests: [PowerServiceTests.sessionsManifest], config: "[general]\nprevent_idle_sleep = false\n")
        #expect(store.rawValue(at: Self.hold, in: .local) == .bool(false))
        #expect(store.rawValue(at: Self.old, in: .synced) == nil)
    }

    @Test func anExistingNewKeyWinsAndTheOldOneIsDropped() async throws {
        let fixture = ConfigFixture()
        let (store, _) = try await fixture.makeStore(
            manifests: [PowerServiceTests.sessionsManifest],
            config: "[general]\nprevent_idle_sleep = true\n\n[modules.\"agents.sessions\"]\nhold_idle_sleep = false\n")
        #expect(store.value(Self.hold, as: Bool.self) == false)
        #expect(store.rawValue(at: Self.old, in: .synced) == nil)
    }

    @Test func aConfigWithoutTheOldKeyIsUntouched() async throws {
        let fixture = ConfigFixture()
        let text = "[general]\nhide_in_fullscreen = true\n"
        let (store, _) = try await fixture.makeStore(manifests: [PowerServiceTests.sessionsManifest], config: text)
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == text)
        #expect(store.value(Self.hold, as: Bool.self) == false)
    }

    @Test func aBrokenFileIsNotMigratedAndNothingCrashes() async throws {
        let fixture = ConfigFixture()
        let text = "[general]\nprevent_idle_sleep = true\nbroken = \n"
        let (store, _) = try await fixture.makeStore(manifests: [PowerServiceTests.sessionsManifest], config: text)
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == text)
        #expect(store.value(Self.hold, as: Bool.self) == false)
    }

    @Test func migratedKeyIsNotPartOfTheCoreSchema() {
        #expect(CoreSettings.all.allSatisfy { $0.path != Self.old })
    }
}
