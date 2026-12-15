import Foundation
import ModuleKit
import Testing

@testable import VigieCore

/// Story 16.4 scope audit: keys that became machine-specific move from `config.toml` to `local.toml` once.
@MainActor @Suite struct ConfigScopeMigrationTests {
    static let adapters = ConfigKeyPath.module("agents.sessions", "adapters", scope: .local)
    static let oldAdapters = ConfigKeyPath.module("agents.sessions", "adapters")
    static let calendars = ConfigKeyPath.module("calendar", "calendars", scope: .local)

    static let manifests = [
        ModuleManifest(
            id: "agents.sessions", name: "Sessions", icon: "terminal",
            settings: [
                SettingDescriptor(
                    key: "adapters", label: "Adapters", kind: .list(of: .string, default: ["claude"]), scope: .local),
                SettingDescriptor(key: "hold_idle_sleep", label: "Hold", kind: .bool(default: false), scope: .local),
            ]),
        ModuleManifest(
            id: "calendar", name: "Calendar", icon: "calendar",
            settings: [
                SettingDescriptor(
                    key: "calendars", label: "Calendars", kind: .list(of: .string, default: []), scope: .local)
            ]),
    ]

    @Test func aSyncedValueMovesToLocalAndLeavesConfig() async throws {
        let fixture = ConfigFixture()
        let config = """
            [general]
            hide_in_fullscreen = true  # keep

            [modules."agents.sessions"]
            done_to_idle = "30m"
            adapters = ["claude", "codex"]

            [modules.calendar]
            calendars = ["abc", "def"]
            """
        let (store, _) = try await fixture.makeStore(manifests: Self.manifests, config: config)
        #expect(store.rawValue(at: Self.adapters, in: .local) == .array([.string("claude"), .string("codex")]))
        #expect(store.rawValue(at: Self.calendars, in: .local) == .array([.string("abc"), .string("def")]))
        #expect(store.value(Self.adapters, as: [String].self) == ["claude", "codex"])
        let text = try String(contentsOf: fixture.configURL, encoding: .utf8)
        #expect(!text.contains("adapters"))
        #expect(!text.contains("calendars"))
        #expect(text.contains("hide_in_fullscreen = true  # keep"))
        #expect(text.contains(#"done_to_idle = "30m""#))
    }

    @Test func aValueAlreadyInLocalWinsAndTheSyncedOneIsDropped() async throws {
        let fixture = ConfigFixture()
        let (store, _) = try await fixture.makeStore(
            manifests: Self.manifests,
            config: "[modules.\"agents.sessions\"]\nadapters = [\"claude\", \"codex\"]\n",
            local: "[modules.\"agents.sessions\".local]\nadapters = [\"claude\"]\n")
        #expect(store.value(Self.adapters, as: [String].self) == ["claude"])
        #expect(store.rawValue(at: Self.oldAdapters, in: .synced) == nil)
    }

    @Test func aConfigWithoutTheKeysIsUntouched() async throws {
        let fixture = ConfigFixture()
        let text = "[general]\nhide_in_fullscreen = true\n"
        _ = try await fixture.makeStore(manifests: Self.manifests, config: text)
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == text)
    }

    @Test func theMigrationRunsOnce() async throws {
        let fixture = ConfigFixture()
        let (first, _) = try await fixture.makeStore(
            manifests: Self.manifests, config: "[modules.calendar]\ncalendars = [\"abc\"]\n")
        first.stop()
        // The user changes the local value; a second launch must not bring the old one back.
        try fixture.writeLocal("[modules.calendar.local]\ncalendars = [\"xyz\"]\n")
        let (second, _) = try await fixture.makeStore(manifests: Self.manifests)
        #expect(second.value(Self.calendars, as: [String].self) == ["xyz"])
    }

    @Test func aBrokenConfigIsNotMigratedAndNothingCrashes() async throws {
        let fixture = ConfigFixture()
        let text = "[modules.calendar]\ncalendars = [\"abc\"]\nbroken = \n"
        let (store, _) = try await fixture.makeStore(manifests: Self.manifests, config: text)
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == text)
        #expect(store.rawValue(at: Self.calendars, in: .local) == nil)
    }

    @Test func theTableMapsSyncedPathsToLocalOnes() {
        #expect(!ConfigStore.scopeMigrations.isEmpty)
        for (from, to) in ConfigStore.scopeMigrations {
            #expect(!from.segments.contains("local"))
            #expect(to.segments.contains("local"))
            #expect(to.segments.filter { $0 != "local" } == from.segments)
        }
    }
}
