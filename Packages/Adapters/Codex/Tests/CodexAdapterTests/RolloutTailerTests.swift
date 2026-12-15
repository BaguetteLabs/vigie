import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

/// An in-memory sessions folder.
final class MemoryRolloutFiles: RolloutFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [URL: (data: Data, modified: Date)] = [:]
    private var links: Set<URL> = []
    var failListing = false

    static let root = URL(fileURLWithPath: "/sessions", isDirectory: true)

    static func url(_ name: String) -> URL {
        root.appendingPathComponent("2026/12/01/rollout-\(name).jsonl")
    }

    func set(_ name: String, _ data: Data, modified: Date = Date(timeIntervalSince1970: 1_000_000)) {
        lock.withLock { files[Self.url(name)] = (data, modified) }
    }

    func set(_ name: String, _ text: String, modified: Date = Date(timeIntervalSince1970: 1_000_000)) {
        set(name, Data(text.utf8), modified: modified)
    }

    func append(_ name: String, _ text: String) {
        lock.withLock { files[Self.url(name)]?.data.append(Data(text.utf8)) }
    }

    func remove(_ name: String) { lock.withLock { files[Self.url(name)] = nil } }

    func link(_ name: String, _ text: String) {
        set(name, text)
        _ = lock.withLock { links.insert(Self.url(name)) }
    }

    func rolloutFiles(under root: URL, since: Date, limit: Int) throws -> [RolloutFileInfo] {
        try lock.withLock {
            if failListing { throw CocoaError(.fileReadUnknown) }
            return files.filter { !links.contains($0.key) && $0.value.modified >= since }
                .map { RolloutFileInfo(url: $0.key, size: UInt64($0.value.data.count), modified: $0.value.modified) }
                .sorted { ($0.modified, $0.url.path) > ($1.modified, $1.url.path) }.prefix(limit).map { $0 }
        }
    }

    func read(_ url: URL, from offset: UInt64, maxBytes: Int) throws -> Data {
        try lock.withLock {
            guard let data = files[url]?.data else { throw CocoaError(.fileNoSuchFile) }
            guard offset < data.count else { return Data() }
            return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maxBytes))
        }
    }
}

@Suite struct RolloutTailerTests {
    static let now = Date(timeIntervalSince1970: 1_000_100)
    static let meta = #"{"type":"session_meta","payload":{"session_id":"s1","cwd":"/work/p"}}"# + "\n"
    static let start = #"{"type":"event_msg","payload":{"type":"task_started"}}"# + "\n"
    static let end = #"{"type":"event_msg","payload":{"type":"task_complete"}}"# + "\n"

    private func tailer(
        _ files: MemoryRolloutFiles, tweak: (inout CodexRolloutTailer.Limits) -> Void = { _ in }
    ) -> CodexRolloutTailer {
        var limits = CodexRolloutTailer.Limits()
        tweak(&limits)
        return CodexRolloutTailer(root: MemoryRolloutFiles.root, fileSystem: files, limits: limits)
    }

    @Test func aFileThatExistedAtStartIsNotReplayedButLaterLinesAre() async {
        let files = MemoryRolloutFiles()
        files.set("a", Self.meta + Self.start + Self.end)
        let tail = tailer(files)
        #expect(await tail.poll(now: Self.now).isEmpty)
        let rollout = await tail.rollouts.first
        #expect(rollout?.sessionID == "s1")
        #expect(rollout?.cwd?.path == "/work/p")
        files.append("a", Self.start)
        let events = await tail.poll(now: Self.now)
        #expect(events.map(\.name) == [.promptSubmit])
        #expect(events.first?.context.sessionKey.sessionID == "s1")
        #expect(await tail.rollouts.first?.turnOpen == true)
        #expect(await tail.nextPollDelay == .seconds(2))
    }

    @Test func aNewFileIsReadFromItsFirstByte() async {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        files.set("b", Self.meta + Self.start)
        let events = await tail.poll(now: Self.now)
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit])
    }

    @Test func aPartialLastLineWaitsForItsNewline() async {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        files.set("c", Self.meta + #"{"type":"event_msg","payload":{"ty"#)
        #expect(await tail.poll(now: Self.now).map(\.name) == [.sessionStart])
        files.append("c", #"pe":"task_complete"}}"# + "\n")
        #expect(await tail.poll(now: Self.now).map(\.name) == [.turnEnd])
        #expect(await tail.counts.malformed == 0)
        #expect(await tail.nextPollDelay == .seconds(10))
    }

    @Test func aTruncatedFileIsReadAgainFromTheStart() async {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        files.set("d", Self.meta + Self.start + Self.end)
        #expect(await tail.poll(now: Self.now).count == 3)
        files.set("d", Self.meta.replacingOccurrences(of: "s1", with: "s2"))
        let events = await tail.poll(now: Self.now)
        #expect(events.map(\.name) == [.sessionStart])
        #expect(events.first?.context.sessionKey.sessionID == "s2")
        #expect(await tail.counts.resets == 1)
    }

    @Test func aDeletedFileIsForgottenAndAFailingListingKeepsState() async {
        let files = MemoryRolloutFiles()
        files.set("e", Self.meta)
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        #expect(await tail.rollouts.count == 1)
        files.failListing = true
        #expect(await tail.poll(now: Self.now).isEmpty)
        #expect(await tail.rollouts.count == 1)
        files.failListing = false
        files.remove("e")
        _ = await tail.poll(now: Self.now)
        #expect(await tail.rollouts.isEmpty)
    }

    @Test func oldFilesAndLinksAreIgnored() async {
        let files = MemoryRolloutFiles()
        files.set("old", Self.meta, modified: Self.now.addingTimeInterval(-25 * 3600))
        files.link("link", Self.meta)
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        files.append("old", Self.start)
        files.append("link", Self.start)
        #expect(await tail.poll(now: Self.now).isEmpty)
        #expect(await tail.rollouts.isEmpty)
    }

    @Test func onlyTheNewestFilesAreTailed() async {
        let files = MemoryRolloutFiles()
        for index in 0..<5 {
            files.set("f\(index)", Self.meta, modified: Date(timeIntervalSince1970: 1_000_000 + Double(index)))
        }
        let tail = tailer(files) { $0.maxTailedFiles = 2 }
        _ = await tail.poll(now: Self.now)
        #expect(await tail.rollouts.count == 2)
        #expect(await tail.rollouts.map(\.url.lastPathComponent).sorted() == ["rollout-f3.jsonl", "rollout-f4.jsonl"])
    }

    @Test func aFileThatFallsOutOfTheCapAndComesBackIsNotReplayed() async {
        let files = MemoryRolloutFiles()
        files.set("x", Self.meta + Self.start + Self.end, modified: Date(timeIntervalSince1970: 1_000_000))
        files.set("y", Self.meta, modified: Date(timeIntervalSince1970: 1_000_001))
        let tail = tailer(files) { $0.maxTailedFiles = 1 }
        _ = await tail.poll(now: Self.now)
        files.set("x", Self.meta + Self.start + Self.end + Self.start, modified: Date(timeIntervalSince1970: 1_000_002))
        // x is the newest now: it is primed (session learned), not replayed.
        #expect(await tail.poll(now: Self.now).isEmpty)
        #expect(await tail.rollouts.first?.sessionID == "s1")
    }

    @Test func aLineOverTheBoundWithoutNewlineIsDroppedAndTheNextLineStillReads() async {
        let files = MemoryRolloutFiles()
        let tail = tailer(files) { $0.maxReadBytes = 1 << 19 }
        _ = await tail.poll(now: Self.now)
        files.set("g", Self.meta)
        _ = await tail.poll(now: Self.now)
        let junk = String(repeating: "a", count: CodexRolloutDecoder.maxLineBytes + 10)
        files.append("g", junk)
        for _ in 0..<5 { _ = await tail.poll(now: Self.now) }
        #expect(await tail.counts.oversize == 1)
        files.append("g", "tail-of-long-line\n" + Self.end)
        #expect(await tail.poll(now: Self.now).map(\.name) == [.turnEnd])
    }

    @Test func theStreamYieldsBatchesAndStopsOnCancel() async {
        let files = MemoryRolloutFiles()
        let tail = tailer(files) {
            $0.workingInterval = .milliseconds(5)
            $0.idleInterval = .milliseconds(5)
        }
        let stream = tail.events(now: { Self.now })
        let reader = Task { () -> [AgentEvent.Name] in
            for await batch in stream { return batch.map(\.name) }
            return []
        }
        try? await Task.sleep(for: .milliseconds(30))
        files.set("h", Self.meta)
        #expect(await reader.value == [.sessionStart])
    }
}

@Suite struct DiskRolloutFileSystemTests {
    @Test func listsRegularRolloutsOnlyAndReadsFromAnOffset() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("vigie-rollouts-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let day = root.appendingPathComponent("2026/12/01", isDirectory: true)
        let oldDay = root.appendingPathComponent("2020/01/01", isDirectory: true)
        try manager.createDirectory(at: day, withIntermediateDirectories: true)
        try manager.createDirectory(at: oldDay, withIntermediateDirectories: true)
        let good = day.appendingPathComponent("rollout-a.jsonl")
        try Data("0123456789".utf8).write(to: good)
        try Data("x".utf8).write(to: day.appendingPathComponent("notes.txt"))
        try Data("x".utf8).write(to: oldDay.appendingPathComponent("rollout-old.jsonl"))
        try manager.createSymbolicLink(at: day.appendingPathComponent("rollout-link.jsonl"), withDestinationURL: good)
        try manager.createDirectory(
            at: day.appendingPathComponent("rollout-dir.jsonl"), withIntermediateDirectories: false)

        let disk = DiskRolloutFileSystem()
        let since = try #require(ISO8601DateFormatter().date(from: "2026-11-30T00:00:00Z"))
        let files = try disk.rolloutFiles(under: root, since: since, limit: 10)
        #expect(files.map(\.url.lastPathComponent) == ["rollout-a.jsonl"])
        #expect(files.first?.size == 10)
        #expect(String(decoding: try disk.read(good, from: 4, maxBytes: 3), as: UTF8.self) == "456")
        #expect(try disk.read(good, from: 10, maxBytes: 3).isEmpty)
        #expect(try disk.rolloutFiles(under: root.appendingPathComponent("missing"), since: since, limit: 5).isEmpty)
    }
}
