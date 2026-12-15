import Foundation
import Wire

/// Dated copies of this Mac's config files, taken before sync moves, adopts or replaces them (Story 16.4).
///
/// One folder per operation, `pre-sync-YYYYMMDD-HHMMSS`, under ``AppEnvironment/configBackupsFolderURL``. It
/// holds the `config.toml`, `themes/` and `modules/` of the folder being moved (those that exist) and, when the
/// config of the other folder is about to be replaced or adopted, that `config.toml` in `icloud/` (turning on)
/// or `local/` (turning off). The 5 newest folders are kept.
enum ConfigBackup {
    static let folderPrefix = "pre-sync-"
    static let keepCount = 5
    static let iCloudSubfolder = "icloud"
    /// Where the stale local `config.toml` goes when turning sync off with a choice.
    static let localSubfolder = "local"

    static func folderName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return folderPrefix + formatter.string(from: date)
    }

    /// Copies what exists of `thisMac`'s config items (and the `config.toml` of `otherFolder` when it is given)
    /// into a new dated folder under `root`, verifies the copies, then prunes old folders.
    ///
    /// - Returns: The new folder, or nil when there was nothing to copy (no folder is created).
    /// - Throws: ``SyncError/backupFailed(_:)``; the partial folder is removed.
    static func create(
        thisMac: URL, otherFolder: URL?, otherName: String = iCloudSubfolder, root: URL, date: Date,
        fileSystem: ConfigRelocationFileSystem
    ) throws(SyncError) -> URL? {
        let names = AppEnvironment.configFolderItemNames.filter {
            ConfigStore.itemExists(thisMac.appendingPathComponent($0))
        }
        let iCloudConfig = otherFolder?.appendingPathComponent(AppEnvironment.configFileName)
        let copiesICloud = iCloudConfig.map(ConfigStore.itemExists) ?? false
        guard !names.isEmpty || copiesICloud else { return nil }

        let fm = FileManager.default
        var folder = root.appendingPathComponent(folderName(for: date), isDirectory: true)
        var suffix = 2
        while ConfigStore.itemExists(folder) {
            folder = root.appendingPathComponent("\(folderName(for: date))-\(suffix)", isDirectory: true)
            suffix += 1
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in names {
                try copy(thisMac.appendingPathComponent(name), to: folder.appendingPathComponent(name), fileSystem)
            }
            if copiesICloud, let iCloudConfig {
                let destination = folder.appendingPathComponent(otherName, isDirectory: true)
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                try copy(
                    iCloudConfig, to: destination.appendingPathComponent(iCloudConfig.lastPathComponent), fileSystem)
            }
        } catch {
            try? fm.removeItem(at: folder)
            throw .backupFailed(error.localizedDescription)
        }
        prune(root: root, keeping: folder)
        return folder
    }

    private static func copy(_ source: URL, to destination: URL, _ fileSystem: ConfigRelocationFileSystem) throws {
        try fileSystem.copy(source, destination)
        guard ConfigStore.sameContent(source, destination) else {
            throw CocoaError(
                .fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "the copy differs from the original"])
        }
    }

    /// Removes all but the ``keepCount`` newest backup folders. "Newest" is the folder's creation date, so a clock
    /// or time zone change does not reorder them; folders with the same date (or none) compare by name, numbers
    /// numerically (`-10` after `-9`). The folder `keeping` is never removed.
    static func prune(root: URL, keeping: URL? = nil) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let keptName = keeping?.lastPathComponent
        var others: [(name: String, date: Date)] = []
        for name in names where name.hasPrefix(folderPrefix) && name != keptName {
            let values = try? root.appendingPathComponent(name).resourceValues(forKeys: [
                .creationDateKey, .contentModificationDateKey,
            ])
            others.append((name, values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast))
        }
        others.sort { (lhs: (name: String, date: Date), rhs: (name: String, date: Date)) -> Bool in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.name.compare(rhs.name, options: .numeric) == .orderedDescending
        }
        let room = max(keepCount - (keptName == nil ? 0 : 1), 0)
        for backup in others.dropFirst(room) {
            try? fm.removeItem(at: root.appendingPathComponent(backup.name))
        }
    }
}
