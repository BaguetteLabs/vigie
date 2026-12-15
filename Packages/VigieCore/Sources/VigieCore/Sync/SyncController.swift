import Foundation
import ModuleKit
import Observation
import Wire
import os

/// What turning sync on or off will do, checked before anything is touched (Settings shows it before confirming).
public struct SyncPlan: Sendable, Equatable {
    /// True to turn sync on, false to turn it off.
    public let turnsOn: Bool
    /// The config folder move; nil when the config folder is already in place.
    public let config: ConfigRelocationPlan?
    /// The notes folder move; nil when it is already in place or the Notes module is not registered.
    public let notes: UserFolderRelocationPlan?
    /// `[modules.notes] folder` in `local.toml` before the change (restored by a rollback).
    public let previousNotesRecord: String?
    /// Where this Mac's config files are backed up before they move, are adopted or replaced (Story 16.4).
    public let backupsFolder: URL
    /// The settings that differ between this Mac and the iCloud config this Mac would adopt; nil when there is
    /// nothing to choose (Story 16.4). Set only when turning sync on.
    public let difference: ConfigDifference?

    /// This Mac's config files are backed up when the config folder changes.
    public var backsUpConfig: Bool { config != nil }

    /// The target already holds a config (another Mac turned sync on first, Story 16.3).
    public var adoptsConfig: Bool { config?.adopts ?? false }
    /// The target already holds notes.
    public var adoptsNotes: Bool { notes?.adopts ?? false }
    /// The user must choose between this Mac's settings and iCloud's before the plan can be applied.
    public var needsChoice: Bool { difference != nil }

    /// iCloud's config holds only defaults while this Mac's is customized (Story 16.4).
    public var iCloudIsDefault: Bool { difference?.iCloudIsDefault ?? false }

    /// The action the choice offers first: uploading this Mac's settings when iCloud holds only defaults,
    /// otherwise using iCloud's. Nil when no choice is needed.
    public var defaultResolution: SyncResolution? {
        guard needsChoice else { return nil }
        return iCloudIsDefault ? .uploadThisMac : .useICloud
    }

    func with(difference: ConfigDifference?) -> SyncPlan {
        SyncPlan(
            turnsOn: turnsOn, config: config, notes: notes, previousNotesRecord: previousNotesRecord,
            backupsFolder: backupsFolder, difference: difference)
    }
}

/// How the user settled a config that differs from iCloud's (Story 16.4).
public enum SyncResolution: Sendable, Equatable {
    /// Adopt iCloud's config; this Mac's files are kept in the backup.
    case useICloud
    /// Replace iCloud's `config.toml` with this Mac's; iCloud's is kept in the backup.
    case uploadThisMac
    /// Write the chosen keys of this Mac into iCloud's `config.toml` (keys not listed keep iCloud's value).
    case merge([ConfigKeyPath: ConfigDifference.Side])
}

/// Why turning sync on or off was refused or failed. On every error the folders and records are as they were.
public enum SyncError: Error, Sendable, Equatable, LocalizedError {
    /// iCloud Drive is off on this Mac (its folder is missing).
    case iCloudDriveUnavailable
    case config(ConfigRelocationError)
    case notes(UserFolderRelocationError)
    /// Items of the config folder are still downloading from iCloud (downloads were started).
    case downloadsPending(Int)
    /// `[sync] icloud` could not be written; the folders were moved back.
    case recordFailed(String)
    /// The backup of this Mac's config files failed; nothing was changed (Story 16.4).
    case backupFailed(String)
    /// This Mac's and iCloud's settings differ: a ``SyncResolution`` is required.
    case choiceRequired
    /// iCloud's `config.toml` could not be replaced or merged; it is as it was.
    case mergeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .iCloudDriveUnavailable: SettingsText.string("settings.sync.error.unavailable")
        case .config(let error): SettingsText.format("settings.sync.error.config", error.errorDescription ?? "")
        case .notes(let error): SettingsText.format("settings.sync.error.notes", error.errorDescription ?? "")
        case .downloadsPending(let count): SettingsText.format("settings.userFolder.error.downloadsPending", count)
        case .recordFailed(let reason): SettingsText.format("settings.sync.error.record", reason)
        case .backupFailed(let reason): SettingsText.format("settings.sync.error.backup", reason)
        case .choiceRequired: SettingsText.string("settings.sync.error.choiceRequired")
        case .mergeFailed(let reason): SettingsText.format("settings.sync.error.merge", reason)
        }
    }
}

/// iCloud sync (Story 16.2, FR102, SPEC §11.1): one switch that moves the config folder and the notes folder into
/// `iCloud Drive/Vigie/` (``AppEnvironment/iCloudSyncRootURL``) and back.
///
/// Turning on: both moves are planned first (any refusal changes nothing); the config folder moves through
/// ``ConfigStore/relocate(to:)`` (16.1), then the notes folder through ``ConfigStore/relocateUserFolder(_:)``,
/// which records `[modules.notes] folder` in `local.toml` (the Notes module follows its `folder` setting); if the
/// notes step fails the config folder is moved back; `[sync] icloud = true` is written last, only when both
/// succeeded (if it cannot be, both are moved back). A target that already has a `config.toml` / notes is
/// **adopted** (the second Mac, Story 16.3): this Mac's own folders stay where they are.
///
/// Turning off moves both back to their local defaults (the default config folder, ``AppEnvironment/localNotesFolderURL``)
/// and removes the records, then writes `icloud = false`; it refuses while files are still downloading. No restart
/// either way: ConfigStore re-arms its watchers and the Notes module observes its setting.
///
/// `local.toml` and secrets never move: the first lives in `AppEnvironment.applicationSupportURL`, the second in the
/// Keychain.
@MainActor @Observable
public final class SyncController {
    /// `[sync] icloud` (local).
    public nonisolated static let icloudPath = CoreSettings.path("sync", "icloud")
    /// `[modules.notes] folder` (a `.local` path setting of the Notes module, Story 15.1).
    public nonisolated static let notesFolderPath = ConfigKeyPath.module(
        "notes", "folder", scope: .local)

    @ObservationIgnored public let configStore: ConfigStore
    @ObservationIgnored private let logger: Logger
    /// The clock that names backup folders. Tests replace it.
    @ObservationIgnored var now: @Sendable () -> Date = { Date() }

    /// The backup folder made by the last successful ``apply(_:)`` (nil when it had nothing to back up).
    public private(set) var lastBackupFolder: URL?

    public init(configStore: ConfigStore) {
        self.configStore = configStore
        logger = Logger(subsystem: configStore.environment.bundleID, category: "sync")
    }

    public var environment: AppEnvironment { configStore.environment }

    /// Mirrors `[sync] icloud`.
    public var isOn: Bool { configStore.value(Self.icloudPath, as: Bool.self) ?? false }

    /// iCloud Drive is on for this Mac (checked on each call).
    public var isAvailable: Bool { environment.isICloudDriveAvailable }

    /// `iCloud Drive/Vigie` (`Vigie Dev` for the dev build).
    public var rootURL: URL { environment.iCloudSyncRootURL }

    /// The notes folder in use as this controller sees it: the recorded `folder`, or this build's local default
    /// while `folder` keeps its declared default; nil when the Notes module is not registered.
    public var currentNotesFolder: URL? {
        guard let declared = notesDefault else { return nil }
        guard let value = configStore.value(Self.notesFolderPath, as: String.self), !value.isEmpty,
            value != declared, let url = environment.expandingHome(value)
        else { return environment.localNotesFolderURL }
        return url
    }

    /// The Notes module's declared default for `folder` (`~/Notes/Vigie`); nil when it is not registered.
    private var notesDefault: String? {
        guard case .path(let value) = configStore.schema.entries[Self.notesFolderPath]?.descriptor.kind else {
            return nil
        }
        return value ?? ""
    }

    // MARK: - Plans

    /// Checks turning sync on. Throws ``SyncError/iCloudDriveUnavailable`` or the first refusal.
    ///
    /// When iCloud already holds a `config.toml` and it differs from this Mac's, the plan carries the
    /// ``SyncPlan/difference`` and ``SyncPlan/needsChoice`` is true (Story 16.4).
    public func planTurnOn() async throws(SyncError) -> SyncPlan {
        guard isAvailable else { throw .iCloudDriveUnavailable }
        let base = try plan(
            turnsOn: true, configTarget: environment.iCloudConfigFolderURL,
            notesTarget: environment.iCloudNotesFolderURL)
        guard let config = base.config, config.adopts else { return base }
        let file = AppEnvironment.configFileName
        switch await configStore.readConfigDocument(at: config.target.appendingPathComponent(file)) {
        case .pending: throw .downloadsPending(1)
        case .missing, .invalid: return base
        case .document(let iCloud):
            guard
                case .document(let thisMac) = await configStore.readConfigDocument(
                    at: config.current.appendingPathComponent(file))
            else { return base }
            let difference = configStore.difference(thisMac: thisMac, iCloud: iCloud)
            logger.info("Sync plan: \(difference?.entries.count ?? 0, privacy: .public) differing setting(s)")
            return base.with(difference: difference)
        }
    }

    /// Checks turning sync off (back to the local defaults).
    public func planTurnOff() throws(SyncError) -> SyncPlan {
        try plan(
            turnsOn: false, configTarget: environment.defaultConfigFolderURL,
            notesTarget: environment.localNotesFolderURL)
    }

    private func plan(turnsOn: Bool, configTarget: URL, notesTarget: URL) throws(SyncError) -> SyncPlan {
        var config: ConfigRelocationPlan?
        do throws(ConfigRelocationError) {
            config = try configStore.planRelocation(to: configTarget)
        } catch .sameFolder {
            config = nil
        } catch {
            throw .config(error)
        }
        var notes: UserFolderRelocationPlan?
        let previous = configStore.rawValue(at: Self.notesFolderPath, in: .local).flatMap { value -> String? in
            if case .string(let string) = value { return string }
            return nil
        }
        if let current = currentNotesFolder {
            let abbreviated = environment.abbreviatingHome(notesTarget)
            let record: String? = abbreviated == notesDefault ? nil : abbreviated
            do throws(UserFolderRelocationError) {
                notes = try configStore.planUserFolderRelocation(
                    setting: Self.notesFolderPath, from: current, to: notesTarget, record: record)
            } catch .sameFolder {
                notes = nil
            } catch {
                throw .notes(error)
            }
        } else {
            logger.notice("The Notes module is not registered; sync moves the config folder only")
        }
        return SyncPlan(
            turnsOn: turnsOn, config: config, notes: notes, previousNotesRecord: previous,
            backupsFolder: environment.configBackupsFolderURL, difference: nil)
    }

    // MARK: - Turning on and off

    /// Turns sync on: plans, then moves the config folder, then the notes folder, then writes `icloud = true`.
    @discardableResult
    public func turnOn(resolution: SyncResolution? = nil) async throws(SyncError) -> SyncPlan {
        let plan = try await planTurnOn()
        try await apply(plan, resolution: resolution)
        return plan
    }

    /// Turns sync off: moves both folders back to their local defaults, then writes `icloud = false`.
    @discardableResult
    public func turnOff() async throws(SyncError) -> SyncPlan {
        let plan = try planTurnOff()
        try await apply(plan)
        return plan
    }

    /// Applies a plan from ``planTurnOn()`` / ``planTurnOff()``. Re-checks iCloud Drive when turning on.
    ///
    /// Order (Story 16.4): the plan must have its choice (``SyncError/choiceRequired``); this Mac's config files
    /// are backed up (iCloud's `config.toml` too when it will be replaced), a failure changing nothing; then
    /// iCloud's `config.toml` is replaced or merged when the user chose so; then the folders move.
    public func apply(_ plan: SyncPlan, resolution: SyncResolution? = nil) async throws(SyncError) {
        if plan.turnsOn, !isAvailable { throw .iCloudDriveUnavailable }
        if plan.needsChoice, resolution == nil { throw .choiceRequired }
        // Out of iCloud: every file must be local before anything moves (their downloads are started).
        if !plan.turnsOn {
            // Adopting too: the iCloud files are copied to the backup first, so they must be local.
            if let config = plan.config {
                let pending = await configStore.pendingDownloads(in: config.current)
                if pending > 0 { throw .downloadsPending(pending) }
            }
            if let notes = plan.notes, !notes.adopts {
                let pending = await configStore.pendingDownloads(in: notes.current)
                if pending > 0 { throw .notes(.downloadsPending(pending)) }
            }
        }
        // The safety net comes first: if this Mac's files cannot be copied, nothing changes.
        lastBackupFolder = nil
        var backup: URL?
        var overwritten: Data?
        if let config = plan.config {
            let replacesICloud = plan.needsChoice && resolution != .useICloud
            backup = try await backUp(
                config.current, replacing: replacesICloud ? config.target : nil, in: plan.backupsFolder)
            if replacesICloud, let resolution {
                overwritten = try await overwriteICloudConfig(
                    config, difference: plan.difference, resolution: resolution)
            }
        }
        do throws(SyncError) {
            try await move(plan)
        } catch {
            if let overwritten, let config = plan.config {
                let file = config.target.appendingPathComponent(AppEnvironment.configFileName)
                try? await configStore.replaceConfigFile(at: file, with: overwritten)
            }
            throw error
        }
        lastBackupFolder = backup
        logger.info(
            "iCloud sync is \(plan.turnsOn ? "on" : "off", privacy: .public); config backup \(backup == nil ? "skipped" : "made", privacy: .public)"
        )
    }

    /// Replaces or merges iCloud's `config.toml`. Returns its previous bytes (to put back if the move fails).
    private func overwriteICloudConfig(
        _ config: ConfigRelocationPlan, difference: ConfigDifference?, resolution: SyncResolution
    ) async throws(SyncError) -> Data? {
        let file = AppEnvironment.configFileName
        let target = config.target.appendingPathComponent(file)
        guard let previous = await configStore.readConfigData(at: target) else {
            throw .mergeFailed(SettingsText.string("settings.sync.error.unreadable"))
        }
        do throws(ConfigError) {
            switch resolution {
            case .useICloud: return nil
            case .uploadThisMac:
                guard let mine = await configStore.readConfigData(at: config.current.appendingPathComponent(file))
                else {
                    throw .fileUnavailable(file: file, reason: "cannot be read")
                }
                try await configStore.replaceConfigFile(at: target, with: mine)
                logger.info("Uploaded this Mac's config to iCloud")
            case .merge(let selections):
                let changes = difference?.changes(choosing: selections) ?? []
                if changes.isEmpty { return nil }
                try await configStore.applyConfigChanges(changes, to: target)
            }
        } catch {
            throw .mergeFailed(String(describing: error))
        }
        return previous
    }

    /// Moves the config and notes folders and writes `[sync] icloud`, rolling back on failure.
    private func move(_ plan: SyncPlan) async throws(SyncError) {
        if let config = plan.config {
            do throws(ConfigRelocationError) {
                try await configStore.relocate(to: config.target)
            } catch {
                throw .config(error)
            }
        }
        if let notes = plan.notes {
            do throws(UserFolderRelocationError) {
                try await configStore.relocateUserFolder(notes)
            } catch {
                await rollBackConfig(plan)
                throw .notes(error)
            }
        }
        do throws(ConfigError) {
            try await configStore.set(Self.icloudPath, to: .bool(plan.turnsOn))
        } catch {
            await rollBackNotes(plan)
            await rollBackConfig(plan)
            throw .recordFailed(String(describing: error))
        }
    }

    /// Copies the config files of `folder` (and `iCloudFolder`'s `config.toml`) into a new dated folder under
    /// `root`, off the main actor.
    private func backUp(_ folder: URL, replacing iCloudFolder: URL?, in root: URL) async throws(SyncError) -> URL? {
        let fileSystem = configStore.relocationFileSystem
        let date = now()
        let result: Result<URL?, SyncError> = await Task.detached {
            do throws(SyncError) {
                return .success(
                    try ConfigBackup.create(
                        thisMac: folder, iCloudFolder: iCloudFolder, root: root, date: date, fileSystem: fileSystem))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let url): return url
        case .failure(let error):
            logger.error("Config backup failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    private func rollBackConfig(_ plan: SyncPlan) async {
        guard let config = plan.config else { return }
        do throws(ConfigRelocationError) {
            try await configStore.relocate(to: config.current)
        } catch {
            logger.error("Could not move the config folder back: \(String(describing: error), privacy: .public)")
        }
    }

    private func rollBackNotes(_ plan: SyncPlan) async {
        guard let notes = plan.notes else { return }
        do throws(UserFolderRelocationError) {
            let back = try configStore.planUserFolderRelocation(
                setting: notes.setting, from: notes.target, to: notes.current, record: plan.previousNotesRecord)
            // An adopted target stays as it was: only the setting goes back.
            let restore =
                notes.adopts
                ? UserFolderRelocationPlan(
                    setting: back.setting, current: back.current, target: back.target, adopts: true,
                    record: back.record)
                : back
            try await configStore.relocateUserFolder(restore)
        } catch {
            logger.error("Could not move the notes folder back: \(String(describing: error), privacy: .public)")
        }
    }
}
