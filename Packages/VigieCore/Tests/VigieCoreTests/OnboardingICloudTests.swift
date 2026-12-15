import Foundation
import ModuleKit
import Testing
import VigieUI
import Wire

@testable import VigieCore

/// Story 16.4 (part B): the onboarding row "Use the settings from iCloud". A temp home with a fake iCloud Drive
/// folder; never the real `~/Library` or iCloud Drive.
@MainActor @Suite struct OnboardingICloudTests {
    let fm = FileManager.default

    struct Rig {
        let environment: AppEnvironment
        let store: ConfigStore
        let sync: SyncController
        let themes: ThemeController
        let model: OnboardingModel
        let suite: String
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func rig(
        firstRun: Bool = true, iCloudDrive: Bool = true,
        iCloudConfig: String? = "[appearance]\ntheme = \"twin-metal-tactical\"\n",
        iCloudFolderName: String? = nil
    ) async throws -> Rig {
        let base = makeTempDirectory()
        let environment = AppEnvironment(
            flavor: .release, applicationSupportURL: base.appendingPathComponent("support", isDirectory: true),
            homeDirectoryURL: base.appendingPathComponent("home", isDirectory: true))
        try write("[closed]\nslots = 2\n", to: environment.defaultConfigFolderURL.appendingPathComponent("config.toml"))
        if iCloudDrive {
            try fm.createDirectory(at: environment.iCloudDriveFolderURL, withIntermediateDirectories: true)
        }
        if let iCloudConfig {
            let root =
                iCloudFolderName.map { environment.iCloudDriveFolderURL.appendingPathComponent($0) }
                ?? environment.iCloudSyncRootURL
            try write(iCloudConfig, to: root.appendingPathComponent("config/config.toml"))
        }
        let store = ConfigStore(
            environment: environment, manifests: [], watcher: ManualDirectoryWatcher(), debounce: .zero)
        await store.start()
        let sync = SyncController(configStore: store)
        let suite = "vigie.tests.onboardingicloud.\(UUID().uuidString)"
        let (stream, _) = AsyncStream.makeStream(of: Void.self)
        let themes = ThemeController(library: try ThemeLoader.loadBundled())
        let model = OnboardingModel(
            configStore: store,
            permissions: PermissionsCoordinator(checker: FakePermissionChecker(), activationNotifications: stream),
            themes: themes, displayPrompt: DisplayPromptRecord(suiteName: suite), isFirstRun: firstRun,
            setLaunchAtLogin: { _ in }, displays: { [] }, sync: sync)
        return Rig(environment: environment, store: store, sync: sync, themes: themes, model: model, suite: suite)
    }

    @Test func theRowShowsOnlyWhenICloudHoldsAConfigOnAFirstRun() async throws {
        let shown = try await rig()
        defer { shown.store.stop() }
        #expect(shown.model.offersICloudImport)

        let noConfig = try await rig(iCloudConfig: nil)
        defer { noConfig.store.stop() }
        #expect(!noConfig.model.offersICloudImport)

        let noDrive = try await rig(iCloudDrive: false, iCloudConfig: nil)
        defer { noDrive.store.stop() }
        #expect(!noDrive.model.offersICloudImport)

        let notFirst = try await rig(firstRun: false)
        defer { notFirst.store.stop() }
        #expect(!notFirst.model.offersICloudImport)
    }

    @Test func aConfigOfTheOtherBuildFlavorDoesNotCount() async throws {
        // The release build looks in `Vigie`, never in `Vigie Dev`.
        let other = try await rig(iCloudFolderName: "Vigie Dev")
        defer { other.store.stop() }
        #expect(!other.model.offersICloudImport)
    }

    @Test func nothingHappensUntilTheUserChoosesIt() async throws {
        let h = try await rig()
        defer { h.store.stop() }
        #expect(h.model.iCloudImport == .idle)
        #expect(!h.sync.isOn)
        #expect(h.store.isUsingDefaultFolder)
        #expect(!fm.fileExists(atPath: h.environment.configBackupsFolderURL.path))
    }

    @Test func choosingItAdoptsTheICloudConfigBacksUpThisMacAndMovesOn() async throws {
        let h = try await rig()
        defer { h.store.stop() }

        await h.model.importICloudSettings()

        #expect(h.model.iCloudImport == .imported)
        #expect(h.sync.isOn)
        #expect(h.store.configFolderURL.path == h.environment.iCloudConfigFolderURL.path)
        #expect(h.store.value(CoreSettings.path("appearance", "theme"), as: String.self) == "twin-metal-tactical")
        #expect(h.model.currentIndex == 1)
        #expect(h.model.themeChoice == h.themes.variantID)
        let backup = try #require(h.sync.lastBackupFolder)
        #expect(
            try String(contentsOf: backup.appendingPathComponent("config.toml"), encoding: .utf8)
                == "[closed]\nslots = 2\n")
        // Asking again does nothing.
        await h.model.importICloudSettings()
        #expect(h.model.currentIndex == 1)
    }

    @Test func aFailureIsShownAndChangesNothing() async throws {
        let h = try await rig()
        defer { h.store.stop() }
        let status = FakeUbiquitousStatus()
        h.store.fileReader = CoordinatedFileReader(status: status)
        status.set(h.environment.iCloudConfigFolderURL.appendingPathComponent("config.toml"), .notDownloaded)

        await h.model.importICloudSettings()

        guard case .failed(let reason) = h.model.iCloudImport else {
            Issue.record("expected a failure")
            return
        }
        #expect(!reason.isEmpty)
        #expect(!h.sync.isOn && h.model.currentIndex == 0 && h.store.isUsingDefaultFolder)
        #expect(!fm.fileExists(atPath: h.environment.configBackupsFolderURL.path))
    }

    @Test func theRowStringsExist() {
        for key in [
            "onboarding.icloud.title", "onboarding.icloud.detail", "onboarding.icloud.use", "onboarding.icloud.done",
        ] {
            #expect(OnboardingText.string(key) != key, "\(key)")
        }
    }
}
