import Foundation
import Testing
import Wire

@testable import VigieCore

/// Story 16.4: backup retention in a temp folder (never the real Application Support).
@Suite struct ConfigBackupTests {
    let fm = FileManager.default

    func makeRoot() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent("vigie-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func makeFolder(_ name: String, in root: URL, created: Date) throws {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try fm.setAttributes([.creationDate: created], ofItemAtPath: url.path)
    }

    func names(_ root: URL) throws -> Set<String> {
        Set(try fm.contentsOfDirectory(atPath: root.path))
    }

    @Test func aClockThatWentBackwardsDoesNotDeleteTheNewBackup() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<5 {
            // Named with a later local time than the new folder, but created earlier.
            try makeFolder("pre-sync-20261215-1\(index)0000", in: root, created: base.addingTimeInterval(Double(index)))
        }
        let fresh = "pre-sync-20261215-090000"  // the clock moved back: its name sorts first
        try makeFolder(fresh, in: root, created: base.addingTimeInterval(100))

        ConfigBackup.prune(root: root, keeping: root.appendingPathComponent(fresh))

        let left = try names(root)
        #expect(left.count == 5)
        #expect(left.contains(fresh))
        #expect(!left.contains("pre-sync-20261215-100000"))  // the oldest by creation date goes
    }

    @Test func theFolderJustCreatedIsKeptEvenWhenItIsTheOldest() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 1...5 {
            try makeFolder("pre-sync-2026121\(index)-000000", in: root, created: base.addingTimeInterval(Double(index)))
        }
        try makeFolder("pre-sync-20261201-000000", in: root, created: base)
        ConfigBackup.prune(
            root: root, keeping: root.appendingPathComponent("pre-sync-20261201-000000", isDirectory: true))
        let left = try names(root)
        #expect(left.count == 5)
        #expect(left.contains("pre-sync-20261201-000000"))
    }

    @Test func suffixesSortNumericallyWhenDatesTie() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let same = Date(timeIntervalSince1970: 1_800_000_000)
        let base = "pre-sync-20261215-100000"
        for name in [base] + (2...10).map({ "\(base)-\($0)" }) {
            try makeFolder(name, in: root, created: same)
        }
        ConfigBackup.prune(root: root)
        let left = try names(root)
        #expect(left == ["\(base)-10", "\(base)-9", "\(base)-8", "\(base)-7", "\(base)-6"])
    }

    @Test func createKeepsTheNewFolderAfterABackwardsClock() throws {
        let root = try makeRoot()
        let mac = try makeRoot()
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: mac)
        }
        try Data("x".utf8).write(to: mac.appendingPathComponent(AppEnvironment.configFileName))
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<5 {
            try makeFolder("pre-sync-20261215-1\(index)0000", in: root, created: base.addingTimeInterval(Double(index)))
        }
        let folder = try #require(
            try ConfigBackup.create(
                thisMac: mac, otherFolder: nil, root: root, date: base.addingTimeInterval(-86_400 * 30),
                fileSystem: .standard))
        #expect(fm.fileExists(atPath: folder.path))
        #expect(try names(root).count == 5)
    }
}
