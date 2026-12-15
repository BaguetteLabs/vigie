import Foundation

/// One unresolved conflict version of `config.toml`: another Mac's edit that iCloud could not merge with this
/// Mac's file (Story 16.4, AD-12).
public struct ConfigConflictVersion: Sendable {
    /// Identifies the version to ``ConfigConflictVersionProviding/markResolved(_:of:)``.
    public let id: String
    /// When the other Mac saved it.
    public let modificationDate: Date?
    /// The Mac that saved it, when iCloud says so.
    public let deviceName: String?
    /// The version's bytes.
    public let read: @Sendable () throws -> Data

    public init(
        id: String, modificationDate: Date?, deviceName: String? = nil, read: @escaping @Sendable () throws -> Data
    ) {
        self.id = id
        self.modificationDate = modificationDate
        self.deviceName = deviceName
        self.read = read
    }
}

/// Finds and settles the iCloud conflict versions of a file. The system implementation is
/// ``SystemConfigConflictVersions``; tests pass a fake (never the real iCloud Drive).
public protocol ConfigConflictVersionProviding: Sendable {
    /// The unresolved conflict versions of the file at `url`; empty when there are none.
    func unresolvedVersions(of url: URL) -> [ConfigConflictVersion]
    /// Marks `versions` resolved and removes them, so iCloud stops reporting them. Never touches the file itself.
    func markResolved(_ versions: [ConfigConflictVersion], of url: URL) throws
}

/// `NSFileVersion.unresolvedConflictVersionsOfItem(at:)`.
public struct SystemConfigConflictVersions: ConfigConflictVersionProviding {
    public init() {}

    public func unresolvedVersions(of url: URL) -> [ConfigConflictVersion] {
        (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
            let versionURL = version.url
            return ConfigConflictVersion(
                id: versionURL.path, modificationDate: version.modificationDate,
                deviceName: version.localizedNameOfSavingComputer,
                read: { try Data(contentsOf: versionURL) })
        }
    }

    public func markResolved(_ versions: [ConfigConflictVersion], of url: URL) throws {
        let ids = Set(versions.map(\.id))
        // Only the versions that were saved are settled: one that arrived since stays unresolved.
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
        where ids.contains(version.url.path) {
            version.isResolved = true
            try version.remove()
        }
    }
}

/// What one conflict check did.
public enum ConfigConflictOutcome: Sendable, Equatable {
    /// No conflict versions.
    case none
    /// The other versions were saved next to the config (`copies`) and settled.
    case saved(copies: [URL])
    /// A copy could not be written or verified, or the versions could not be settled. Nothing was lost: the
    /// versions stay unresolved and any copy of this attempt was removed. Retried at the next reload.
    case failed(reason: String)
}

/// A conflict that was settled: the notice Vigie shows once (Story 16.4).
public struct ConfigConflictNotice: Sendable, Equatable, Identifiable {
    /// The saved copy's file name (unique per copy).
    public let id: String
    /// Where the copy is saved.
    public let copy: URL
}

extension ConfigConflictNotice {
    init(copy: URL) {
        self.init(id: copy.lastPathComponent, copy: copy)
    }
}

/// Saves the conflict versions of `config.toml` as dated copies and settles them (Story 16.4). The file that is
/// current stays as it is, so the user's settings do not change; the other versions become
/// `config.conflict-YYYYMMDD-HHMMSS.toml` in the same folder (never in `themes/`).
enum ConfigConflictResolver {
    static let copyPrefix = "config.conflict-"
    static let copySuffix = ".toml"

    static func copyName(for date: Date, attempt: Int = 1) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = attempt > 1 ? "-\(attempt)" : ""
        return copyPrefix + formatter.string(from: date) + suffix + copySuffix
    }

    /// Runs the whole check. Data is never lost: the versions are settled only after every copy was written and
    /// read back equal. A failure before the first version is settled removes the copies this attempt created; once a version
    /// is gone, every copy stays and the next run reuses them.
    static func resolve(
        configURL: URL, provider: any ConfigConflictVersionProviding, now: Date
    ) -> ConfigConflictOutcome {
        let versions = provider.unresolvedVersions(of: configURL)
        guard !versions.isEmpty else { return .none }
        let folder = configURL.deletingLastPathComponent()
        let fm = FileManager.default
        // Every copy of this attempt, and the ones this attempt created (only those may be deleted again).
        var copies: [URL] = []
        var created: [URL] = []
        func failBeforeSettling(_ reason: String) -> ConfigConflictOutcome {
            for url in created { try? fm.removeItem(at: url) }
            return .failed(reason: reason)
        }
        let ordered = versions.sorted {
            ($0.modificationDate ?? .distantFuture, $0.id) < ($1.modificationDate ?? .distantFuture, $1.id)
        }
        for version in ordered {
            do {
                let data = try version.read()
                let date = version.modificationDate ?? now
                var attempt = 1
                var url = folder.appendingPathComponent(copyName(for: date))
                var reused = false
                // A copy left by an earlier attempt that stopped half way is reused when it holds these bytes.
                while fm.fileExists(atPath: url.path) {
                    if !copies.contains(url), (try? Data(contentsOf: url)) == data {
                        reused = true
                        break
                    }
                    attempt += 1
                    url = folder.appendingPathComponent(copyName(for: date, attempt: attempt))
                }
                if !reused {
                    try data.write(to: url, options: .withoutOverwriting)
                    created.append(url)
                    guard try Data(contentsOf: url) == data else {
                        return failBeforeSettling("the saved copy differs from the conflict version")
                    }
                }
                copies.append(url)
            } catch {
                return failBeforeSettling(error.localizedDescription)
            }
        }
        // One version at a time: a version that was removed is gone for good, so from then on every copy stays.
        var settled = 0
        for version in ordered {
            do {
                try provider.markResolved([version], of: configURL)
                settled += 1
            } catch {
                if settled == 0 { return failBeforeSettling(error.localizedDescription) }
                return .failed(
                    reason:
                        "\(settled) of \(ordered.count) versions were settled and every copy was kept: \(error.localizedDescription)"
                )
            }
        }
        return .saved(copies: copies)
    }
}
