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
    /// The settings that differ between this Mac's `config.toml` and iCloud's, when the move would adopt a
    /// config already in the target folder; nil when there is nothing to choose (Story 16.4). Turning on: this
    /// Mac's files against the iCloud config it would adopt. Turning off: the iCloud config against the stale
    /// copy the local default folder already holds.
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
    /// Only when turning on.
    public var iCloudIsDefault: Bool { turnsOn && (difference?.iCloudIsDefault ?? false) }

    /// The action the choice offers first. Turning on: uploading this Mac's settings when iCloud holds only
    /// defaults, otherwise using iCloud's. Turning off: keeping the iCloud settings, which are the ones the user
    /// sees now. Nil when no choice is needed.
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
///
/// Turning sync off reads them from the other side: "this Mac" is the stale `config.toml` the local default folder
/// already holds, and the move would adopt it.
public enum SyncResolution: Sendable, Equatable {
    /// Turning on: adopt iCloud's config; this Mac's files are kept in the backup. Turning off: keep the iCloud
    /// settings on this Mac: they replace the local copy, which is kept in the backup.
    case useICloud
    /// Turning on: replace iCloud's `config.toml` with this Mac's; iCloud's is kept in the backup. Turning off:
    /// keep this Mac's old settings: the stale local copy is adopted as it is.
    case uploadThisMac
    /// Write the chosen keys of this Mac into the config that is kept (keys not listed keep iCloud's value).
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
    /// A failed change could not be undone: the path is the folder that holds a copy of this Mac's config from
    /// before (Story 16.4).
    case restoreFailed(backup: String)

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
        case .restoreFailed(let backup): SettingsText.format("settings.sync.error.restore", backup)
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
        return try await comparing(base, config)
    }

    /// Reads both `config.toml` files of an adopting move and attaches what differs to the plan.
    private func comparing(_ base: SyncPlan, _ config: ConfigRelocationPlan) async throws(SyncError) -> SyncPlan {
        let file = AppEnvironment.configFileName
        let thisMacFolder = base.turnsOn ? config.current : config.target
        let iCloudFolder = base.turnsOn ? config.target : config.current
        switch await configStore.readConfigDocument(at: iCloudFolder.appendingPathComponent(file)) {
        case .pending: throw .downloadsPending(1)
        case .missing, .invalid: return base
        case .document(let iCloud):
            guard
                case .document(let thisMac) = await configStore.readConfigDocument(
                    at: thisMacFolder.appendingPathComponent(file))
            else { return base }
            // Turning off, a default local copy is not "nothing to lose": adopting it would drop the iCloud
            // settings the user sees now.
            let difference = configStore.difference(
                thisMac: thisMac, iCloud: iCloud, adoptsWhenThisMacIsDefault: base.turnsOn)
            logger.info("Sync plan: \(difference?.entries.count ?? 0, privacy: .public) differing setting(s)")
            return base.with(difference: difference)
        }
    }

    /// Checks turning sync off (back to the local defaults).
    ///
    /// When the local default folder already holds a `config.toml` that differs from the synced one, the plan
    /// carries the ``SyncPlan/difference`` and ``SyncPlan/needsChoice`` is true (Story 16.4).
    public func planTurnOff() async throws(SyncError) -> SyncPlan {
        let base = try plan(
            turnsOn: false, configTarget: environment.defaultConfigFolderURL,
            notesTarget: environment.localNotesFolderURL)
        guard let config = base.config, config.adopts else { return base }
        return try await comparing(base, config)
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
    public func turnOff(resolution: SyncResolution? = nil) async throws(SyncError) -> SyncPlan {
        let plan = try await planTurnOff()
        try await apply(plan, resolution: resolution)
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
            // Turning on, the config that may be replaced is iCloud's (the target); turning off it is the stale
            // local copy (the target too). The one that is not kept is replaced; the other one stays as it is.
            let keptResolution: SyncResolution = plan.turnsOn ? .useICloud : .uploadThisMac
            let replacesTarget = plan.needsChoice && resolution != keptResolution
            // The stale local copy is always backed up when turning off with a choice: it is what the user
            // may be giving up, or adopting.
            let backsUpTarget = plan.turnsOn ? replacesTarget : plan.needsChoice
            backup = try await backUp(
                config.current, replacing: backsUpTarget ? config.target : nil,
                otherName: plan.turnsOn ? ConfigBackup.iCloudSubfolder : ConfigBackup.localSubfolder,
                in: plan.backupsFolder)
            if replacesTarget, let resolution {
                overwritten = try await overwriteTargetConfig(
                    config, turnsOn: plan.turnsOn, difference: plan.difference, resolution: resolution, backup: backup)
            }
        }
        do throws(SyncError) {
            try await move(plan)
        } catch {
            if let overwritten, let config = plan.config {
                let file = config.target.appendingPathComponent(AppEnvironment.configFileName)
                do throws(ConfigError) {
                    try await configStore.replaceConfigFile(at: file, with: overwritten)
                } catch {
                    // The backup folder stays: it holds the files from before. Never silent.
                    logger.error(
                        "Could not put the config back after a failed move: \(String(describing: error), privacy: .public)"
                    )
                    lastBackupFolder = backup
                    throw .restoreFailed(backup: backup?.path ?? "")
                }
            }
            throw error
        }
        lastBackupFolder = backup
        logger.info(
            "iCloud sync is \(plan.turnsOn ? "on" : "off", privacy: .public); config backup \(backup == nil ? "skipped" : "made", privacy: .public)"
        )
    }

    /// Replaces or merges the target folder's `config.toml` (iCloud's when turning on, the stale local copy when
    /// turning off). Returns its previous bytes (to put back if the move fails).
    private func overwriteTargetConfig(
        _ config: ConfigRelocationPlan, turnsOn: Bool, difference: ConfigDifference?, resolution: SyncResolution,
        backup: URL?
    ) async throws(SyncError) -> Data? {
        var restoreFailed = false
        let file = AppEnvironment.configFileName
        let target = config.target.appendingPathComponent(file)
        guard let previous = await configStore.readConfigData(at: target) else {
            throw .mergeFailed(SettingsText.string("settings.sync.error.unreadable"))
        }
        do throws(ConfigError) {
            let source = config.current.appendingPathComponent(file)
            switch (turnsOn, resolution) {
            case (true, .useICloud), (false, .uploadThisMac): return nil
            case (true, .uploadThisMac), (false, .useICloud):
                // Turning on: this Mac's file replaces iCloud's. Turning off: iCloud's replaces the local copy.
                guard let bytes = await configStore.readConfigData(at: source) else {
                    throw .fileUnavailable(file: file, reason: "cannot be read")
                }
                try await configStore.replaceConfigFile(at: target, with: bytes)
                logger.info("Replaced the \(turnsOn ? "iCloud" : "local", privacy: .public) config")
            case (_, .merge(let selections)):
                let changes = difference?.changes(choosing: selections) ?? []
                if changes.isEmpty, turnsOn { return nil }
                if !turnsOn {
                    // The merge starts from iCloud's settings; the keys set to "This Mac" come from the local copy.
                    guard let bytes = await configStore.readConfigData(at: source) else {
                        throw .fileUnavailable(file: file, reason: "cannot be read")
                    }
                    try await configStore.replaceConfigFile(at: target, with: bytes)
                }
                if !changes.isEmpty {
                    do throws(ConfigError) {
                        try await configStore.applyConfigChanges(changes, to: target)
                    } catch {
                        if !turnsOn {
                            do throws(ConfigError) {
                                try await configStore.replaceConfigFile(at: target, with: previous)
                            } catch {
                                restoreFailed = true
                                logger.error(
                                    "Could not restore the local config after a failed merge: \(String(describing: error), privacy: .public)"
                                )
                            }
                        }
                        throw error
                    }
                }
            }
        } catch {
            if restoreFailed {
                lastBackupFolder = backup
                throw .restoreFailed(backup: backup?.path ?? "")
            }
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
    private func backUp(_ folder: URL, replacing otherFolder: URL?, otherName: String, in root: URL)
        async throws(SyncError) -> URL?
    {
        let fileSystem = configStore.relocationFileSystem
        let date = now()
        let result: Result<URL?, SyncError> = await Task.detached {
            do throws(SyncError) {
                return .success(
                    try ConfigBackup.create(
                        thisMac: folder, otherFolder: otherFolder, otherName: otherName, root: root, date: date,
                        fileSystem: fileSystem))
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
