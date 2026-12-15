import Foundation
import ModuleKit
import SwiftUI
import Synchronization
import Testing
import Wire

@testable import VigieCore

/// A status provider that answers from a table (never the real iCloud Drive).
final class FakeUbiquitousStatus: UbiquitousItemStatusProviding {
    private let state = Mutex<(statuses: [String: UbiquitousItemStatus], downloads: [String])>(([:], []))

    func set(_ url: URL, _ status: UbiquitousItemStatus) {
        state.withLock { $0.statuses[url.standardizedFileURL.path] = status }
    }

    var downloads: [String] { state.withLock { $0.downloads } }

    func status(of url: URL) -> UbiquitousItemStatus {
        state.withLock { $0.statuses[url.standardizedFileURL.path] } ?? .local
    }

    func startDownloading(_ url: URL) {
        state.withLock { $0.downloads.append(url.standardizedFileURL.path) }
    }
}

/// The Notes module's `folder` setting, as Story 15.1 declares it (VigieCore cannot import the module).
let notesFolderManifest = ModuleManifest(
    id: "notes", name: "Notes", icon: "note.text",
    settings: [
        SettingDescriptor(key: "folder", label: "Folder", kind: .path(default: "~/Notes/Vigie"), scope: .local),
        SettingDescriptor(key: "token", label: "Token", kind: .secret),
    ])

/// Story 16.2: the iCloud sync toggle. A temp home with a fake iCloud Drive folder; never the real `~/Library`,
/// `~/Notes` or iCloud Drive.
@MainActor @Suite struct SyncTests {
    let fm = FileManager.default

    struct Harness {
        let environment: AppEnvironment
        let store: ConfigStore
        let watcher: ManualDirectoryWatcher
        let sync: SyncController

        var home: URL { environment.homeDirectoryURL }
        var localNotes: URL { environment.localNotesFolderURL }
        var localConfig: URL { environment.defaultConfigFolderURL }
        var root: URL { environment.iCloudSyncRootURL }
        var iCloudConfig: URL { environment.iCloudConfigFolderURL }
        var iCloudNotes: URL { environment.iCloudNotesFolderURL }
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    /// A started store in a temp home: config in the default folder, notes in `~/Notes/Vigie`, and (unless
    /// `iCloudDrive` is false) an iCloud Drive folder.
    private func harness(
        config: String = "[closed]\nslots = 2\n", notes: [String: String] = ["a.vnote": "A", "notes-key.json": "{}"],
        iCloudDrive: Bool = true, prepare: ((AppEnvironment) throws -> Void)? = nil
    ) async throws -> Harness {
        let base = makeTempDirectory()
        let environment = AppEnvironment(
            flavor: .release, applicationSupportURL: base.appendingPathComponent("support", isDirectory: true),
            homeDirectoryURL: base.appendingPathComponent("home", isDirectory: true))
        try write(config, to: environment.defaultConfigFolderURL.appendingPathComponent("config.toml"))
        try write("x", to: environment.defaultConfigFolderURL.appendingPathComponent("themes/mine.toml"))
        for (name, text) in notes { try write(text, to: environment.localNotesFolderURL.appendingPathComponent(name)) }
        if iCloudDrive {
            try fm.createDirectory(at: environment.iCloudDriveFolderURL, withIntermediateDirectories: true)
        }
        try prepare?(environment)
        let watcher = ManualDirectoryWatcher()
        let store = ConfigStore(
            environment: environment, manifests: [notesFolderManifest], watcher: watcher, debounce: .zero)
        await store.start()
        return Harness(
            environment: environment, store: store, watcher: watcher, sync: SyncController(configStore: store))
    }

    private func localText(_ h: Harness) throws -> String { try read(h.environment.localConfigURL) }

    private func notesRecord(_ h: Harness) -> String? {
        if case .string(let value) = h.store.rawValue(at: SyncController.notesFolderPath, in: .local) { return value }
        return nil
    }

    // MARK: - On and off

    @Test func turningOnMovesBothFoldersAndRecordsThem() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        let slots = StreamCounter(h.store.observe("closed.slots"))
        let folder = StreamCounter(h.store.observe(SyncController.notesFolderPath))
        #expect(!h.sync.isOn)

        let plan = try await h.sync.turnOn()

        #expect(!plan.adoptsConfig && !plan.adoptsNotes)
        #expect(try read(h.iCloudConfig.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
        #expect(try read(h.iCloudConfig.appendingPathComponent("themes/mine.toml")) == "x")
        #expect(try read(h.iCloudNotes.appendingPathComponent("a.vnote")) == "A")
        #expect(fm.fileExists(atPath: h.iCloudNotes.appendingPathComponent("notes-key.json").path))
        #expect(try fm.contentsOfDirectory(atPath: h.localNotes.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: h.localConfig.path).isEmpty)
        // Both locations recorded in local.toml (home abbreviated), sync on, still running from the new folder.
        let drive = "~/Library/" + "Mobile" + " Documents/com~apple~CloudDocs/Vigie"
        #expect(AppEnvironment.configFolderRecord(inLocalTOML: try localText(h)) == drive + "/config")
        #expect(notesRecord(h) == drive + "/Notes")
        #expect(h.store.value(SyncController.notesFolderPath, as: String.self) == drive + "/Notes")
        #expect(h.store.value(SyncController.icloudPath, as: Bool.self) == true)
        #expect(h.sync.isOn)
        #expect(h.store.configFolderURL.path == h.iCloudConfig.path)
        #expect(h.store.value("closed.slots", as: Int.self) == 2)
        // The Notes module hears about `folder`; config values did not change.
        #expect(await eventually { folder.count >= 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(slots.count == 0)
        // Writes keep working in the new folder, without a restart.
        try await h.store.set("closed.slots", to: .int(3))
        #expect(try read(h.iCloudConfig.appendingPathComponent("config.toml")).contains("slots = 3"))
    }

    @Test func turningOffMovesBothBackAndRemovesTheRecords() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        try await h.sync.turnOn()

        let plan = try await h.sync.turnOff()

        #expect(!plan.turnsOn)
        #expect(try read(h.localConfig.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
        #expect(try read(h.localNotes.appendingPathComponent("a.vnote")) == "A")
        #expect(!fm.fileExists(atPath: h.iCloudConfig.appendingPathComponent("config.toml").path))
        #expect(try fm.contentsOfDirectory(atPath: h.iCloudNotes.path).isEmpty)
        #expect(AppEnvironment.configFolderRecord(inLocalTOML: try localText(h)) == nil)
        #expect(notesRecord(h) == nil)
        #expect(h.store.value(SyncController.notesFolderPath, as: String.self) == "~/Notes/Vigie")
        #expect(h.store.value(SyncController.icloudPath, as: Bool.self) == false)
        #expect(h.store.isUsingDefaultFolder)
    }

    @Test func turningOffWaitsForDatalessFiles() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        try await h.sync.turnOn()
        let status = FakeUbiquitousStatus()
        h.store.fileReader = CoordinatedFileReader(status: status)
        status.set(h.iCloudNotes.appendingPathComponent("a.vnote"), .notDownloaded)

        await #expect(throws: SyncError.notes(.downloadsPending(1))) { try await h.sync.turnOff() }

        #expect(status.downloads.contains(h.iCloudNotes.appendingPathComponent("a.vnote").standardizedFileURL.path))
        // Rolled back: config is in iCloud again and sync stays on.
        #expect(h.store.configFolderURL.path == h.iCloudConfig.path)
        #expect(h.sync.isOn)
        #expect(fm.fileExists(atPath: h.iCloudNotes.appendingPathComponent("a.vnote").path))
    }

    @Test func unavailableICloudDriveIsRefusedAndNothingMoves() async throws {
        let h = try await harness(iCloudDrive: false)
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        #expect(model.status == .unavailable)
        #expect(!model.canToggle)

        await #expect(throws: SyncError.iCloudDriveUnavailable) { try await h.sync.turnOn() }

        #expect(fm.fileExists(atPath: h.localConfig.appendingPathComponent("config.toml").path))
        #expect(fm.fileExists(atPath: h.localNotes.appendingPathComponent("a.vnote").path))
        #expect(!fm.fileExists(atPath: h.root.path))
        #expect(AppEnvironment.configFolderRecord(inLocalTOML: try localText(h)) == nil)
        #expect(notesRecord(h) == nil)
        #expect(!h.sync.isOn)
        #expect(SyncError.iCloudDriveUnavailable.errorDescription?.contains("iCloud Drive is off") == true)
    }

    @Test func secondMacAdoptsWhatIsAlreadyInICloud() async throws {
        let h = try await harness(notes: ["mine.vnote": "M"]) { environment in
            try self.write(
                "[closed]\nslots = 4\n", to: environment.iCloudConfigFolderURL.appendingPathComponent("config.toml"))
            try self.write("T", to: environment.iCloudNotesFolderURL.appendingPathComponent("theirs.vnote"))
        }
        defer { h.store.stop() }
        let slots = StreamCounter(h.store.observe("closed.slots"))

        let plan = try await h.sync.turnOn(resolution: .useICloud)

        #expect(plan.adoptsConfig && plan.adoptsNotes)
        #expect(h.store.value("closed.slots", as: Int.self) == 4)
        #expect(await eventually { slots.count >= 1 })
        // This Mac's own folders are left untouched; iCloud's are not overwritten.
        #expect(try read(h.localConfig.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
        #expect(try read(h.localNotes.appendingPathComponent("mine.vnote")) == "M")
        #expect(!fm.fileExists(atPath: h.iCloudNotes.appendingPathComponent("mine.vnote").path))
        #expect(try read(h.iCloudConfig.appendingPathComponent("config.toml")) == "[closed]\nslots = 4\n")
        #expect(notesRecord(h)?.hasSuffix("/Vigie/Notes") == true)
        #expect(h.sync.isOn)
    }

    @Test func aFailingNotesMoveRollsTheConfigBack() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        let notesFolder = h.localNotes.path
        h.store.relocationFileSystem = ConfigRelocationFileSystem(
            copy: { from, to in
                if from.path.hasPrefix(notesFolder) { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.copyItem(at: from, to: to)
            },
            remove: { try FileManager.default.removeItem(at: $0) })

        await #expect {
            try await h.sync.turnOn()
        } throws: { error in
            guard case SyncError.notes(.moveFailed) = error else { return false }
            return true
        }

        #expect(h.store.isUsingDefaultFolder)
        #expect(try read(h.localConfig.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
        #expect(try read(h.localConfig.appendingPathComponent("themes/mine.toml")) == "x")
        #expect(!fm.fileExists(atPath: h.iCloudConfig.appendingPathComponent("config.toml").path))
        #expect(!fm.fileExists(atPath: h.iCloudNotes.appendingPathComponent("a.vnote").path))
        #expect(try read(h.localNotes.appendingPathComponent("a.vnote")) == "A")
        #expect(AppEnvironment.configFolderRecord(inLocalTOML: try localText(h)) == nil)
        #expect(notesRecord(h) == nil)
        #expect(!h.sync.isOn)
    }

    @Test func aMissingNotesFolderIsOnlyRecorded() async throws {
        let h = try await harness(notes: [:])
        defer { h.store.stop() }
        try await h.sync.turnOn()
        #expect(notesRecord(h)?.hasSuffix("/Vigie/Notes") == true)
        #expect(!fm.fileExists(atPath: h.localNotes.path))
        #expect(h.sync.isOn)
    }

    // MARK: - Backup before changing files (Story 16.4)

    private func backups(_ h: Harness) throws -> [String] {
        guard fm.fileExists(atPath: h.environment.configBackupsFolderURL.path) else { return [] }
        return try fm.contentsOfDirectory(atPath: h.environment.configBackupsFolderURL.path).sorted()
    }

    /// A clock that moves one second per call.
    private func tickingClock() -> @Sendable () -> Date {
        let ticks = Mutex(0)
        return {
            let tick = ticks.withLock { value -> Int in
                value += 1
                return value
            }
            return Date(timeIntervalSince1970: 1_800_000_000 + Double(tick))
        }
    }

    @Test func movingToICloudBacksUpThisMacFirst() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        h.sync.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        let plan = try await h.sync.planTurnOn()
        #expect(plan.backsUpConfig)
        #expect(plan.backupsFolder == h.environment.configBackupsFolderURL)

        try await h.sync.apply(plan)

        let folder = try #require(h.sync.lastBackupFolder)
        #expect(folder.deletingLastPathComponent().path == h.environment.configBackupsFolderURL.path)
        #expect(folder.lastPathComponent.hasPrefix("pre-sync-"))
        #expect(try read(folder.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
        #expect(try read(folder.appendingPathComponent("themes/mine.toml")) == "x")
        // The model reports where, and the backup is not inside the synced or the local config folder.
        let model = SyncPaneModel(controller: h.sync)
        #expect(model.result == nil)
        #expect(!folder.path.hasPrefix(h.root.path + "/"))
        #expect(!folder.path.hasPrefix(h.localConfig.path + "/"))
    }

    @Test func adoptingBacksUpTheFilesItLeavesUnused() async throws {
        let h = try await harness { environment in
            try self.write(
                "[closed]\nslots = 4\n", to: environment.iCloudConfigFolderURL.appendingPathComponent("config.toml"))
        }
        defer { h.store.stop() }

        let plan = try await h.sync.turnOn(resolution: .useICloud)

        #expect(plan.adoptsConfig)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
        #expect(try read(folder.appendingPathComponent("themes/mine.toml")) == "x")
        #expect(try read(h.localConfig.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
    }

    @Test func turningOffBacksUpTheICloudFilesFirst() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        h.sync.now = tickingClock()
        try await h.sync.turnOn()
        try await h.sync.turnOff()

        let names = try backups(h)
        #expect(names.count == 2)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(folder.lastPathComponent == names.last)
        #expect(try read(folder.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
    }

    @Test func aFailedBackupChangesNothing() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        let backupsPath = h.environment.configBackupsFolderURL.path
        h.store.relocationFileSystem = ConfigRelocationFileSystem(
            copy: { from, to in
                if to.path.hasPrefix(backupsPath) { throw CocoaError(.fileWriteOutOfSpace) }
                try FileManager.default.copyItem(at: from, to: to)
            },
            remove: { try FileManager.default.removeItem(at: $0) })

        await #expect {
            try await h.sync.turnOn()
        } throws: { error in
            guard case SyncError.backupFailed = error else { return false }
            return true
        }

        #expect(try read(h.localConfig.appendingPathComponent("config.toml")) == "[closed]\nslots = 2\n")
        #expect(try read(h.localNotes.appendingPathComponent("a.vnote")) == "A")
        #expect(!fm.fileExists(atPath: h.iCloudConfig.appendingPathComponent("config.toml").path))
        #expect(h.store.isUsingDefaultFolder)
        #expect(!h.sync.isOn)
        #expect(AppEnvironment.configFolderRecord(inLocalTOML: try localText(h)) == nil)
        #expect(try backups(h).isEmpty)
        #expect(h.sync.lastBackupFolder == nil)
        let model = SyncPaneModel(controller: h.sync)
        await model.request(true)
        await model.confirm()
        #expect(model.error?.contains("nothing changed") == true)
    }

    @Test func onlyTheFiveNewestBackupsAreKept() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        h.sync.now = tickingClock()
        for _ in 0..<4 {
            try await h.sync.turnOn()
            try await h.sync.turnOff()
        }

        let names = try backups(h)
        #expect(names.count == 5)
        // The five newest of eight, by their one-second steps.
        let newest = try #require(h.sync.lastBackupFolder).lastPathComponent
        #expect(names.last == newest)
        #expect(Set(names).count == 5)
    }

    @Test func twoBackupsInTheSameSecondDoNotCollide() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        h.sync.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        try await h.sync.turnOn()
        try await h.sync.turnOff()
        #expect(try backups(h).count == 2)
    }

    @Test func backupsNeverReachTheICloudFolder() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        try await h.sync.turnOn()
        #expect(try backups(h).count == 1)
        let walker = try #require(fm.enumerator(at: h.root, includingPropertiesForKeys: nil))
        while let url = walker.nextObject() as? URL {
            #expect(!url.path.contains("pre-sync-") && !url.path.contains("config-backups"))
        }
        #expect(!AppEnvironment.configFolderItemNames.contains("config-backups"))
    }

    @Test func theConfirmationNamesTheBackupsFolder() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        await model.request(true)
        let folder = h.environment.abbreviatingHome(h.environment.configBackupsFolderURL)
        #expect(model.confirmationText?.contains(folder) == true)
        await model.confirm()
        let backup = try #require(h.sync.lastBackupFolder)
        #expect(model.result == "Settings backed up to " + h.environment.abbreviatingHome(backup) + ".")
    }

    // MARK: - Choice between this Mac's and iCloud's settings (Story 16.4)

    private static let thisMacConfig = "[closed]\nslots = 2\nmax_side_width = 100\n[general]\nopen_on_hover = true\n"
    private static let iCloudConfig =
        "# keep me\n[closed]\nslots = 4\nmax_side_width = 100\n[appearance]\ntheme = \"twin-metal-tactical\"\n"

    /// A Mac with its own settings and an iCloud folder that already holds another Mac's.
    private func twoMacHarness(
        local: String = SyncTests.thisMacConfig, iCloud: String = SyncTests.iCloudConfig
    ) async throws -> Harness {
        try await harness(config: local) { environment in
            try self.write(iCloud, to: environment.iCloudConfigFolderURL.appendingPathComponent("config.toml"))
        }
    }

    private func iCloudText(_ h: Harness) throws -> String {
        try read(h.iCloudConfig.appendingPathComponent("config.toml"))
    }

    @Test func identicalConfigsNeedNoChoice() async throws {
        // Same settings, different comments, spacing and order.
        let h = try await twoMacHarness(
            local: "[closed]\nslots = 4\n[general]\nopen_on_hover = true\n",
            iCloud: "# other Mac\n[general]\nopen_on_hover   = true # x\n\n[closed]\nslots=4\n")
        defer { h.store.stop() }

        let plan = try await h.sync.planTurnOn()
        #expect(plan.adoptsConfig && !plan.needsChoice && plan.difference == nil)

        try await h.sync.apply(plan)
        #expect(h.sync.isOn)
        #expect(h.store.value("closed.slots", as: Int.self) == 4)
    }

    @Test func aDefaultThisMacNeedsNoChoice() async throws {
        let fresh = try await twoMacHarness(local: ConfigStore.defaultConfigText ?? "")
        defer { fresh.store.stop() }
        let plan = try await fresh.sync.planTurnOn()
        #expect(plan.needsChoice == false && plan.defaultResolution == nil)
        try await fresh.sync.apply(plan)
        #expect(fresh.store.value("closed.slots", as: Int.self) == 4)
    }

    @Test func anEmptyOrDefaultICloudNextToACustomizedMacAsksAndSuggestsUploading() async throws {
        for iCloud in ["# nothing here yet\n", ConfigStore.defaultConfigText ?? ""] {
            let h = try await twoMacHarness(iCloud: iCloud)
            defer { h.store.stop() }

            let plan = try await h.sync.planTurnOn()

            #expect(plan.needsChoice && plan.iCloudIsDefault)
            #expect(plan.defaultResolution == .uploadThisMac)
            await #expect(throws: SyncError.choiceRequired) { try await h.sync.apply(plan) }
            #expect(try iCloudText(h) == iCloud)
            #expect(!h.sync.isOn)
            #expect(try backups(h).isEmpty)
        }
    }

    @Test func uploadingOverADefaultICloudKeepsThisMacsSettingsAndBacksUpBothCopies() async throws {
        let h = try await twoMacHarness(iCloud: "# nothing here yet\n")
        defer { h.store.stop() }

        try await h.sync.turnOn(resolution: .uploadThisMac)

        #expect(try iCloudText(h) == SyncTests.thisMacConfig)
        #expect(h.store.value("closed.slots", as: Int.self) == 2)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("config.toml")) == SyncTests.thisMacConfig)
        #expect(try read(folder.appendingPathComponent("icloud/config.toml")) == "# nothing here yet\n")
    }

    @Test func choosingICloudOverADefaultICloudStillBacksUpThisMacsFile() async throws {
        let h = try await twoMacHarness(iCloud: "# nothing here yet\n")
        defer { h.store.stop() }

        try await h.sync.turnOn(resolution: .useICloud)

        #expect(h.store.value("closed.slots", as: Int.self) == 3)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("config.toml")) == SyncTests.thisMacConfig)
    }

    @Test func differingConfigsNeedAChoiceAndChangeNothingWithoutOne() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }

        let plan = try await h.sync.planTurnOn()

        #expect(plan.needsChoice)
        let paths = try #require(plan.difference).entries.map(\.path.description)
        #expect(paths == ["appearance.theme", "closed.slots", "general.open_on_hover"])
        let slots = try #require(plan.difference?.entries.first { $0.path == "closed.slots" })
        #expect(slots.thisMacText == "2" && slots.iCloudText == "4")
        await #expect(throws: SyncError.choiceRequired) { try await h.sync.apply(plan) }
        await #expect(throws: SyncError.choiceRequired) { try await h.sync.turnOn() }
        #expect(h.store.isUsingDefaultFolder && !h.sync.isOn)
        #expect(try backups(h).isEmpty)
    }

    @Test func useICloudAdoptsAndKeepsThisMacsFilesInTheBackup() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }

        try await h.sync.turnOn(resolution: .useICloud)

        #expect(h.store.value("closed.slots", as: Int.self) == 4)
        #expect(try iCloudText(h) == SyncTests.iCloudConfig)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("config.toml")) == SyncTests.thisMacConfig)
        #expect(!fm.fileExists(atPath: folder.appendingPathComponent("icloud").path))
    }

    @Test func uploadReplacesICloudAndBacksUpTheOldCopy() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }

        try await h.sync.turnOn(resolution: .uploadThisMac)

        #expect(try iCloudText(h) == SyncTests.thisMacConfig)
        #expect(h.store.value("closed.slots", as: Int.self) == 2)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("config.toml")) == SyncTests.thisMacConfig)
        #expect(try read(folder.appendingPathComponent("icloud/config.toml")) == SyncTests.iCloudConfig)
        #expect(h.sync.isOn)
    }

    @Test func mergeWritesTheChosenKeysAndKeepsTheRestOfICloudsFile() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }

        try await h.sync.turnOn(
            resolution: .merge([
                "closed.slots": .thisMac, "general.open_on_hover": .thisMac, "appearance.theme": .iCloud,
            ]))

        let merged = try ConfigDocument.parse(iCloudText(h))
        #expect(merged.value(at: "closed.slots") == .int(2))
        #expect(merged.value(at: "general.open_on_hover") == .bool(true))
        #expect(merged.value(at: "appearance.theme") == .string("twin-metal-tactical"))
        #expect(merged.value(at: "closed.max_side_width") == .int(100))
        #expect(try iCloudText(h).hasPrefix("# keep me\n"))
        #expect(h.store.value("closed.slots", as: Int.self) == 2)
        #expect(h.store.value("appearance.theme", as: String.self) == "twin-metal-tactical")
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("icloud/config.toml")) == SyncTests.iCloudConfig)
        #expect(try read(folder.appendingPathComponent("config.toml")) == SyncTests.thisMacConfig)
    }

    @Test func aMergeThatCannotBeWrittenLeavesICloudAsItWas() async throws {
        let h = try await twoMacHarness(iCloud: "closed = { slots = 4, peek = false }\n")
        defer { h.store.stop() }

        await #expect {
            try await h.sync.turnOn(resolution: .merge(["closed.slots": .thisMac]))
        } throws: { error in
            guard case SyncError.mergeFailed = error else { return false }
            return true
        }

        #expect(try iCloudText(h) == "closed = { slots = 4, peek = false }\n")
        #expect(!h.sync.isOn)
        #expect(h.store.isUsingDefaultFolder)
        #expect(try read(h.localConfig.appendingPathComponent("config.toml")) == SyncTests.thisMacConfig)
    }

    @Test func aFailedMoveAfterAnUploadPutsICloudsFileBack() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }
        let notesFolder = h.localNotes.path
        h.store.relocationFileSystem = ConfigRelocationFileSystem(
            copy: { from, to in
                if from.path.hasPrefix(notesFolder) { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.copyItem(at: from, to: to)
            },
            remove: { try FileManager.default.removeItem(at: $0) })

        await #expect {
            try await h.sync.turnOn(resolution: .uploadThisMac)
        } throws: { error in
            guard case SyncError.notes = error else { return false }
            return true
        }

        #expect(try iCloudText(h) == SyncTests.iCloudConfig)
        #expect(!h.sync.isOn)
    }

    @Test func aMoveThatFailsWithoutAWayBackNamesTheBackupFolder() async throws {
        let h = try await twoMacHarness()
        defer {
            h.store.stop()
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: h.iCloudConfig.path)
        }
        let notesFolder = h.localNotes.path
        let iCloudFolder = h.iCloudConfig.path
        h.store.relocationFileSystem = ConfigRelocationFileSystem(
            copy: { from, to in
                if from.path.hasPrefix(notesFolder) {
                    // The upload already replaced iCloud's file; now it cannot be written back.
                    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: iCloudFolder)
                    throw CocoaError(.fileWriteNoPermission)
                }
                try FileManager.default.copyItem(at: from, to: to)
            },
            remove: { try FileManager.default.removeItem(at: $0) })

        var caught: SyncError?
        do { try await h.sync.turnOn(resolution: .uploadThisMac) } catch { caught = error }

        let backup = try #require(h.sync.lastBackupFolder)
        #expect(caught == .restoreFailed(backup: backup.path))
        #expect(caught?.errorDescription?.contains(backup.path) == true)
        #expect(fm.fileExists(atPath: backup.appendingPathComponent("config.toml").path))  // the backup is kept
    }

    @Test func aPendingICloudConfigIsNotComparedUntilItDownloads() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }
        let status = FakeUbiquitousStatus()
        h.store.fileReader = CoordinatedFileReader(status: status)
        status.set(h.iCloudConfig.appendingPathComponent("config.toml"), .notDownloaded)

        await #expect(throws: SyncError.downloadsPending(1)) { try await h.sync.planTurnOn() }

        #expect(!h.sync.isOn)
        #expect(try backups(h).isEmpty)
    }

    @Test func aConflictingThemesFolderIsStillRefused() async throws {
        let h = try await harness { environment in
            try self.write("y", to: environment.iCloudConfigFolderURL.appendingPathComponent("themes/theirs.toml"))
        }
        defer { h.store.stop() }

        await #expect(throws: SyncError.config(.conflict("themes"))) { try await h.sync.turnOn() }

        #expect(try backups(h).isEmpty)
        #expect(try read(h.localConfig.appendingPathComponent("themes/mine.toml")) == "x")
    }

    // MARK: - No secrets, no local settings

    @Test func syncedFilesHoldNoLocalSettingsAndNoSecrets() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        // Every `.local` core key set on this Mac (except the two that sync itself manages).
        let managed: Set<ConfigKeyPath> = [ConfigStore.folderRecordPath, SyncController.icloudPath]
        let localKeys = CoreSettings.all.filter { $0.descriptor.scope == .local && !managed.contains($0.path) }
        #expect(!localKeys.isEmpty)
        for setting in localKeys {
            let value = try #require(h.store.resolvedValue(setting.path))
            try await h.store.set(setting.path, to: value)
        }
        // A secret setting is refused by ConfigStore (Keychain only, AD-9).
        let secret = "s3cr3t-token-value"
        let secretPath = ConfigKeyPath.module("notes", "token")
        await #expect(throws: ConfigError.secretKey(secretPath.description)) {
            try await h.store.set(secretPath, to: .string(secret))
        }

        try await h.sync.turnOn()

        let synced = try ConfigDocument.parse(read(h.iCloudConfig.appendingPathComponent("config.toml")))
        for setting in localKeys + [
            CoreSetting(path: SyncController.notesFolderPath, descriptor: notesFolderManifest.settings[0])
        ] {
            #expect(synced.value(at: setting.path) == nil, "\(setting.path)")
        }
        #expect(synced.value(at: ConfigStore.folderRecordPath) == nil)
        #expect(synced.value(at: SyncController.icloudPath) == nil)
        // Nothing under the iCloud root holds the secret, a local.toml, or a `.local` table.
        let walker = try #require(fm.enumerator(at: h.root, includingPropertiesForKeys: nil))
        while let url = walker.nextObject() as? URL {
            #expect(url.lastPathComponent != "local.toml")
            if let text = try? read(url) {
                #expect(!text.contains(secret))
                #expect(!text.contains("[display]") && !text.contains("[virtual_notch]") && !text.contains("[privacy]"))
            }
        }
        let rootPath = h.root.standardizedFileURL.path + "/"
        #expect(!h.store.localURL.standardizedFileURL.path.hasPrefix(rootPath))
        #expect(!h.environment.localConfigURL.standardizedFileURL.path.hasPrefix(rootPath))
        // The local values are still in effect, from local.toml.
        let local = try ConfigDocument.parse(localText(h))
        for setting in localKeys { #expect(local.value(at: setting.path) != nil, "\(setting.path)") }
    }

    // MARK: - Dataless reads

    @Test func coordinatedReaderDownloadsDatalessFilesAndReadsLocalOnes() async throws {
        let folder = makeTempDirectory()
        let file = folder.appendingPathComponent("config.toml")
        try write("a = 1\n", to: file)
        let status = FakeUbiquitousStatus()
        let reader = CoordinatedFileReader(status: status)

        status.set(file, .notDownloaded)
        #expect(try await reader.read(file) == nil)
        #expect(await reader.readResult(file) == .pending)
        #expect(status.downloads.count == 2)
        #expect(status.downloads.allSatisfy { $0 == file.standardizedFileURL.path })

        status.set(file, .downloaded)
        #expect(try await reader.read(file) == Data("a = 1\n".utf8))
        status.set(file, .local)
        #expect(await reader.readResult(file) == .data(Data("a = 1\n".utf8)))
        #expect(await reader.readResult(folder.appendingPathComponent("missing.toml")) == .missing)
        await #expect(throws: CocoaError.self) { try await reader.read(folder.appendingPathComponent("missing.toml")) }
        #expect(status.downloads.count == 2)
    }

    @Test func systemStatusTreatsAnOldPlaceholderAsDataless() throws {
        let folder = makeTempDirectory()
        try write("", to: folder.appendingPathComponent(".config.toml.icloud"))
        #expect(SystemUbiquitousItemStatus().status(of: folder.appendingPathComponent("config.toml")) == .notDownloaded)
        try write("a = 1\n", to: folder.appendingPathComponent("plain.toml"))
        #expect(SystemUbiquitousItemStatus().status(of: folder.appendingPathComponent("plain.toml")) == .local)
    }

    @Test func configStoreKeepsTheLastValuesWhileADownloadIsPending() async throws {
        let fixture = ConfigFixture()
        let (store, watcher) = try await fixture.makeStore(config: "[closed]\nslots = 2\n")
        defer { store.stop() }
        let status = FakeUbiquitousStatus()
        store.fileReader = CoordinatedFileReader(status: status)
        store.pendingRetryInterval = .seconds(60)
        let slots = StreamCounter(store.observe("closed.slots"))

        // A newer version arrives as a dataless file: not read, a download is requested, values stay.
        try fixture.writeConfig("[closed]\nslots = 3\n")
        status.set(fixture.configURL, .notDownloaded)
        await store.fireAndSettle(watcher)
        #expect(store.value("closed.slots", as: Int.self) == 2)
        #expect(store.problems.isEmpty)
        #expect(status.downloads.contains(fixture.configURL.standardizedFileURL.path))
        #expect(slots.count == 0)

        // The download lands: the watcher's reload applies it.
        status.set(fixture.configURL, .downloaded)
        await store.fireAndSettle(watcher)
        #expect(store.value("closed.slots", as: Int.self) == 3)
        #expect(await eventually { slots.count == 1 })
    }

    @Test func aPendingDownloadIsRetriedWithoutAWatcherEvent() async throws {
        let fixture = ConfigFixture()
        let (store, _) = try await fixture.makeStore(config: "[closed]\nslots = 2\n")
        defer { store.stop() }
        let status = FakeUbiquitousStatus()
        store.fileReader = CoordinatedFileReader(status: status)
        store.pendingRetryInterval = .milliseconds(20)
        try fixture.writeConfig("[closed]\nslots = 4\n")
        status.set(fixture.configURL, .notDownloaded)
        await store.reload()
        #expect(store.value("closed.slots", as: Int.self) == 2)
        status.set(fixture.configURL, .downloaded)
        #expect(await eventually { store.value("closed.slots", as: Int.self) == 4 })
    }

    // MARK: - Settings › Sync

    @Test func paneConfirmsBeforeTurningOnAndOff() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        var revealed: [URL] = []
        model.reveal = { revealed.append($0) }
        #expect(model.status == .off)
        #expect(model.statusText == SettingsText.string("settings.sync.status.off"))

        await model.request(true)
        #expect(model.pending?.turnsOn == true)
        #expect(model.confirmationText?.hasPrefix(SettingsText.string("settings.sync.confirm.on")) == true)
        #expect(model.confirmationText?.contains("iCloud Drive › Vigie") == true)
        #expect(!h.sync.isOn)
        model.cancel()
        #expect(model.pending == nil)

        await model.request(true)
        await model.confirm()
        #expect(model.error == nil)
        #expect(h.sync.isOn)
        let drive = "~/Library/" + "Mobile" + " Documents/com~apple~CloudDocs/Vigie"
        #expect(model.status == .on(drive))
        #expect(model.statusText == "ON · " + drive)
        model.revealInFinder()
        #expect(revealed.map(\.path) == [h.root.path])

        await model.request(false)
        #expect(model.confirmationText?.hasPrefix(SettingsText.string("settings.sync.confirm.off")) == true)
        #expect(model.confirmationText?.contains("back to this Mac") == true)
        await model.confirm()
        #expect(!h.sync.isOn)
        #expect(model.status == .off)
    }

    @Test func paneShowsAdoptAndErrorsInline() async throws {
        let h = try await harness { environment in
            try self.write(
                "[closed]\nslots = 2\n", to: environment.iCloudConfigFolderURL.appendingPathComponent("config.toml"))
        }
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        await model.request(true)
        #expect(model.confirmationText?.contains(SettingsText.string("settings.sync.confirm.adopt")) == true)
        // iCloud Drive turned off meanwhile: the confirmation fails inline, nothing moves.
        try fm.removeItem(at: h.environment.iCloudDriveFolderURL)
        await model.confirm()
        #expect(model.error == SyncError.iCloudDriveUnavailable.errorDescription)
        #expect(model.status == .unavailable)
        #expect(!h.sync.isOn)
    }

    @Test func paneAsksForAChoiceWhenTheSettingsDiffer() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)

        await model.request(true)

        #expect(model.pending?.needsChoice == true)
        #expect(model.confirmationText?.contains("3 differences") == true)
        #expect(model.confirmationText?.contains("copied to") == true)
        #expect(!model.isReviewing)
        // Confirming without a choice is refused and changes nothing.
        await model.confirm()
        #expect(model.error == SyncError.choiceRequired.errorDescription)
        #expect(!h.sync.isOn)
    }

    // MARK: - Turning off next to a stale local config (Story 16.4)

    /// A Mac that adopted iCloud's config (its own, older `config.toml` stayed in the default folder), sync on.
    private func adoptedHarness(
        local: String = SyncTests.thisMacConfig, iCloud: String = SyncTests.iCloudConfig
    ) async throws -> Harness {
        let h = try await twoMacHarness(local: local, iCloud: iCloud)
        h.sync.now = tickingClock()
        try await h.sync.turnOn(resolution: .useICloud)
        return h
    }

    private func staleText(_ h: Harness) throws -> String {
        try read(h.localConfig.appendingPathComponent("config.toml"))
    }

    @Test func turningOffNextToADifferingStaleLocalConfigNeedsAChoiceAndChangesNothingWithoutOne() async throws {
        let h = try await adoptedHarness()
        defer { h.store.stop() }

        let plan = try await h.sync.planTurnOff()

        #expect(plan.adoptsConfig && plan.needsChoice && !plan.iCloudIsDefault)
        #expect(plan.defaultResolution == .useICloud)
        let slots = try #require(plan.difference?.entries.first { $0.path == "closed.slots" })
        #expect(slots.thisMacText == "2" && slots.iCloudText == "4")
        await #expect(throws: SyncError.choiceRequired) { try await h.sync.apply(plan) }
        await #expect(throws: SyncError.choiceRequired) { try await h.sync.turnOff() }
        #expect(h.sync.isOn)
        #expect(try staleText(h) == SyncTests.thisMacConfig)
        #expect(try iCloudText(h) == SyncTests.iCloudConfig)
    }

    @Test func keepingTheICloudSettingsReplacesTheStaleCopyAndBacksItUp() async throws {
        let h = try await adoptedHarness()
        defer { h.store.stop() }

        try await h.sync.turnOff(resolution: .useICloud)

        #expect(!h.sync.isOn)
        #expect(try staleText(h) == SyncTests.iCloudConfig)
        #expect(h.store.value("closed.slots", as: Int.self) == 4)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("config.toml")) == SyncTests.iCloudConfig)
        #expect(try read(folder.appendingPathComponent("local/config.toml")) == SyncTests.thisMacConfig)
        // The iCloud folder stays as it was for the other Macs.
        #expect(try iCloudText(h) == SyncTests.iCloudConfig)
    }

    @Test func keepingThisMacsOldSettingsAdoptsTheStaleCopyAndBacksBothUp() async throws {
        let h = try await adoptedHarness()
        defer { h.store.stop() }

        try await h.sync.turnOff(resolution: .uploadThisMac)

        #expect(!h.sync.isOn)
        #expect(try staleText(h) == SyncTests.thisMacConfig)
        #expect(h.store.value("closed.slots", as: Int.self) == 2)
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("config.toml")) == SyncTests.iCloudConfig)
        #expect(try read(folder.appendingPathComponent("local/config.toml")) == SyncTests.thisMacConfig)
    }

    @Test func reviewingWhenTurningOffStartsFromICloudAndTakesTheKeysSetToThisMac() async throws {
        let h = try await adoptedHarness()
        defer { h.store.stop() }

        try await h.sync.turnOff(
            resolution: .merge(["closed.slots": .thisMac, "general.open_on_hover": .iCloud]))

        let kept = try ConfigDocument.parse(staleText(h))
        #expect(kept.value(at: "closed.slots") == .int(2))
        #expect(kept.value(at: "appearance.theme") == .string("twin-metal-tactical"))
        #expect(kept.value(at: "general.open_on_hover") == nil)
        #expect(kept.value(at: "closed.max_side_width") == .int(100))
        let folder = try #require(h.sync.lastBackupFolder)
        #expect(try read(folder.appendingPathComponent("local/config.toml")) == SyncTests.thisMacConfig)
    }

    @Test func turningOffNextToAnIdenticalStaleCopyAsksNothing() async throws {
        let same = "[closed]\nslots = 4\n"
        let h = try await adoptedHarness(local: same, iCloud: same)
        defer { h.store.stop() }

        let plan = try await h.sync.planTurnOff()
        #expect(plan.adoptsConfig && !plan.needsChoice)
        try await h.sync.apply(plan)
        #expect(!h.sync.isOn)
        #expect(try staleText(h) == same)
    }

    @Test func aDefaultStaleCopyNextToCustomizedICloudSettingsStillAsks() async throws {
        let h = try await adoptedHarness(local: ConfigStore.defaultConfigText ?? "")
        defer { h.store.stop() }

        let plan = try await h.sync.planTurnOff()

        #expect(plan.needsChoice && plan.defaultResolution == .useICloud)
        try await h.sync.apply(plan, resolution: .useICloud)
        #expect(h.store.value("closed.slots", as: Int.self) == 4)
    }

    @Test func turningOffWithNoLocalConfigAsksNothing() async throws {
        let h = try await harness()
        defer { h.store.stop() }
        try await h.sync.turnOn()

        let plan = try await h.sync.planTurnOff()

        #expect(!plan.adoptsConfig && !plan.needsChoice)
    }

    @Test func aFailedMoveWhenKeepingICloudPutsTheStaleCopyBack() async throws {
        let h = try await adoptedHarness()
        defer { h.store.stop() }
        // Notes move back out of iCloud; make that copy fail.
        let iCloudNotes = h.iCloudNotes.path
        h.store.relocationFileSystem = ConfigRelocationFileSystem(
            copy: { from, to in
                if from.path.hasPrefix(iCloudNotes) { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.copyItem(at: from, to: to)
            },
            remove: { try FileManager.default.removeItem(at: $0) })

        await #expect {
            try await h.sync.turnOff(resolution: .useICloud)
        } throws: { error in
            guard case SyncError.notes = error else { return false }
            return true
        }

        #expect(h.sync.isOn)
        #expect(try staleText(h) == SyncTests.thisMacConfig)
        #expect(try iCloudText(h) == SyncTests.iCloudConfig)
    }

    @Test func paneAsksWhenTurningOffAndAppliesTheChoice() async throws {
        let h = try await adoptedHarness()
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)

        await model.request(false)

        #expect(model.pending?.needsChoice == true)
        #expect(model.confirmationText?.contains("already has its own settings file") == true)
        #expect(model.confirmationText?.contains("3 differences") == true)
        await model.confirm()
        #expect(model.error == SyncError.choiceRequired.errorDescription)
        #expect(h.sync.isOn)
        await model.request(false)
        await model.resolve(.useICloud)
        #expect(model.error == nil && !h.sync.isOn)
        #expect(try staleText(h) == SyncTests.iCloudConfig)
    }

    @Test func paneExplainsADefaultICloudAndSuggestsUploading() async throws {
        let h = try await twoMacHarness(iCloud: "# nothing here yet\n")
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)

        await model.request(true)

        #expect(model.pending?.defaultResolution == .uploadThisMac)
        #expect(model.confirmationText?.contains("only default settings") == true)
        await model.resolve(.uploadThisMac)
        #expect(try iCloudText(h) == SyncTests.thisMacConfig)
    }

    @Test func paneUseICloudAdoptsAndReportsTheBackup() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        await model.request(true)

        await model.resolve(.useICloud)

        #expect(model.error == nil && model.pending == nil)
        #expect(h.sync.isOn && h.store.value("closed.slots", as: Int.self) == 4)
        #expect(model.result?.hasPrefix("Settings backed up to ") == true)
    }

    @Test func paneUploadReplacesICloud() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        await model.request(true)

        await model.resolve(.uploadThisMac)

        #expect(try iCloudText(h) == SyncTests.thisMacConfig)
        #expect(h.sync.isOn)
    }

    @Test func paneReviewListsKeysAndMergesTheChosenOnes() async throws {
        let h = try await twoMacHarness(
            local: SyncTests.thisMacConfig + "[modules.notes]\nclipboard_clear = \"10s\"\n",
            iCloud: SyncTests.iCloudConfig + "[modules.github]\napi_token = \"their-secret\"\n")
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        await model.request(true)
        model.startReview()
        #expect(model.isReviewing)

        let rows = Dictionary(uniqueKeysWithValues: model.reviewRows.map { ($0.path.description, $0) })
        #expect(rows["closed.slots"]?.thisMac == "2" && rows["closed.slots"]?.iCloud == "4")
        #expect(rows["modules.notes.clipboard_clear"]?.iCloud == "Not set")
        // A sensitive value is never shown, and cannot be chosen.
        let secret = try #require(rows["modules.github.api_token"])
        #expect(secret.iCloud == "Hidden" && secret.thisMac == "Hidden" && !secret.canChoose)
        #expect(!String(describing: model.reviewRows).contains("their-secret"))
        // Default is iCloud; a choice sticks; an unchoosable key ignores it.
        #expect(model.side(for: "closed.slots") == .iCloud)
        model.choose(.thisMac, for: "closed.slots")
        model.choose(.thisMac, for: "modules.github.api_token")
        #expect(model.side(for: "closed.slots") == .thisMac)
        #expect(model.side(for: "modules.github.api_token") == .iCloud)

        await model.applyReview()

        #expect(model.error == nil && h.sync.isOn)
        let merged = try ConfigDocument.parse(iCloudText(h))
        #expect(merged.value(at: "closed.slots") == .int(2))
        #expect(merged.value(at: "general.open_on_hover") == nil)
        #expect(merged.value(at: "modules.github.api_token") == .string("their-secret"))
        #expect(!model.isReviewing && model.selections.isEmpty)
    }

    @Test func paneCancelDuringReviewChangesNothing() async throws {
        let h = try await twoMacHarness()
        defer { h.store.stop() }
        let model = SyncPaneModel(controller: h.sync)
        await model.request(true)
        model.startReview()
        model.choose(.thisMac, for: "closed.slots")

        model.cancel()

        #expect(model.pending == nil && !model.isReviewing && model.selections.isEmpty)
        #expect(!h.sync.isOn && h.store.isUsingDefaultFolder)
        #expect(try iCloudText(h) == SyncTests.iCloudConfig)
        #expect(try backups(h).isEmpty)
    }

    @Test func paneRendersInAllThreeStates() async throws {
        let on = try await harness()
        defer { on.store.stop() }
        try await on.sync.turnOn()
        let off = try await harness()
        defer { off.store.stop() }
        let unavailable = try await harness(iCloudDrive: false)
        defer { unavailable.store.stop() }
        for (name, h) in [("on", on), ("off", off), ("unavailable", unavailable)] {
            let model = SyncPaneModel(controller: h.sync)
            if name == "off" { await model.request(true) }
            let (window, view) = hostOffscreen(
                Form { SyncSection(model: model) }.formStyle(.grouped), size: CGSize(width: 560, height: 300))
            defer { window.close() }
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            #expect(rep.pixelsWide > 0, "\(name)")
            if let dir = ProcessInfo.processInfo.environment["VIGIE_SETTINGS_SNAPSHOT_DIR"],
                let png = rep.representation(using: .png, properties: [:])
            {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("settings-sync-\(name).png"))
            }
        }
    }

    @Test func syncCatalogKeysResolve() {
        let keys = [
            "settings.sync.status.off", "settings.sync.status.on", "settings.sync.status.unavailable",
            "settings.sync.confirm.on", "settings.sync.confirm.adopt", "settings.sync.confirm.off",
            "settings.sync.confirm.onButton", "settings.sync.confirm.offButton", "settings.sync.cancel",
            "settings.sync.reveal", "settings.sync.note", "settings.sync.error.unavailable",
            "settings.sync.error.config", "settings.sync.error.notes", "settings.sync.error.record",
            "settings.sync.confirm.backup", "settings.sync.result.backup", "settings.sync.error.backup",
            "settings.sync.error.choiceRequired", "settings.sync.error.merge", "settings.sync.error.unreadable",
            "settings.sync.choice.text", "settings.sync.choice.useICloud", "settings.sync.choice.upload",
            "settings.sync.choice.review", "settings.sync.review.thisMac", "settings.sync.review.iCloud",
            "settings.sync.review.hidden", "settings.sync.review.notSet", "settings.sync.review.pick",
            "settings.sync.review.back", "settings.sync.review.apply",
            "settings.userFolder.error.sameFolder", "settings.userFolder.error.insideCurrent",
            "settings.userFolder.error.containsCurrent", "settings.userFolder.error.notAFolder",
            "settings.userFolder.error.notWritable", "settings.userFolder.error.downloadsPending",
            "settings.userFolder.error.moveFailed", "settings.userFolder.error.recordFailed",
        ]
        for key in keys { #expect(SettingsText.string(key) != key, "\(key)") }
        #expect(SettingsText.string("settings.sync.status.unavailable") == "UNAVAILABLE · iCloud Drive is off")
        #expect(SyncError.notes(.downloadsPending(2)).errorDescription?.contains("2 files") == true)
        #expect(SyncError.config(.notWritable).errorDescription?.hasPrefix("Config folder: ") == true)
    }
}
