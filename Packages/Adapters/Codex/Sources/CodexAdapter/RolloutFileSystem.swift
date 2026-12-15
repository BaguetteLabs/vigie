import Foundation

/// One rollout file as the tail reader sees it.
public struct RolloutFileInfo: Hashable, Sendable {
    public let url: URL
    public let size: UInt64
    public let modified: Date

    public init(url: URL, size: UInt64, modified: Date) {
        self.url = url
        self.size = size
        self.modified = modified
    }
}

/// The file-system seam of ``CodexRolloutTailer``: tests replace it with an in-memory one.
public protocol RolloutFileSystem: Sendable {
    /// The regular `rollout-*.jsonl` files under `root` (`YYYY/MM/DD/`) modified at or after `since`, newest first,
    /// at most `limit`. Symbolic links and other non-regular files are not listed. A missing `root` gives `[]`.
    func rolloutFiles(under root: URL, since: Date, limit: Int) throws -> [RolloutFileInfo]
    /// Up to `maxBytes` bytes of `url` from `offset`. Empty at or past the end. Throws when the file is gone.
    func read(_ url: URL, from offset: UInt64, maxBytes: Int) throws -> Data
}

/// ``RolloutFileSystem`` on the real disk. Walks only the date folders that can hold a file newer than `since`.
public struct DiskRolloutFileSystem: RolloutFileSystem {
    private let calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    public func rolloutFiles(under root: URL, since: Date, limit: Int) throws -> [RolloutFileInfo] {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return []
        }
        // A file written after `since` lives in the folder of its first write, which is a day before `since` at
        // the earliest (a turn that runs over midnight).
        let earliest = calendar.date(byAdding: .day, value: -1, to: since) ?? since
        let from = calendar.dateComponents([.year, .month, .day], from: earliest)
        var found: [RolloutFileInfo] = []
        for year in numbered(root) where year.number >= (from.year ?? 0) {
            for month in numbered(year.url)
            where (year.number, month.number) >= (from.year ?? 0, from.month ?? 0) {
                for day in numbered(month.url)
                where (year.number, month.number, day.number) >= (from.year ?? 0, from.month ?? 0, from.day ?? 0) {
                    found += files(in: day.url, since: since)
                }
            }
        }
        found.sort { $0.modified > $1.modified }
        return Array(found.prefix(limit))
    }

    public func read(_ url: URL, from offset: UInt64, maxBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: maxBytes) ?? Data()
    }

    /// The real sub-folders whose name is a number, symbolic links excluded.
    private func numbered(_ folder: URL) -> [(url: URL, number: Int)] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        return items.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory == true, values?.isSymbolicLink != true, let number = Int(url.lastPathComponent)
            else { return nil }
            return (url, number)
        }
    }

    private func files(in day: URL, since: Date) -> [RolloutFileInfo] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: day, includingPropertiesForKeys: keys)) ?? []
        return items.compactMap { url in
            guard url.lastPathComponent.hasPrefix("rollout-"), url.pathExtension == "jsonl",
                let values = try? url.resourceValues(forKeys: Set(keys)),
                values.isRegularFile == true, values.isSymbolicLink != true,
                let modified = values.contentModificationDate, modified >= since, let size = values.fileSize
            else { return nil }
            return RolloutFileInfo(url: url, size: UInt64(size), modified: modified)
        }
    }
}
