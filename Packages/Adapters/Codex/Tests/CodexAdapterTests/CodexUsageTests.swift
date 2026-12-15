import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

/// A file system that counts reads and listings.
final class CountingFiles: RolloutFileSystem, @unchecked Sendable {
    let inner: MemoryRolloutFiles
    private let lock = NSLock()
    private var _reads = 0
    init(_ inner: MemoryRolloutFiles) { self.inner = inner }
    var reads: Int { lock.withLock { _reads } }
    func rolloutFiles(under root: URL, since: Date, limit: Int) throws -> [RolloutFileInfo] {
        try inner.rolloutFiles(under: root, since: since, limit: limit)
    }
    func read(_ url: URL, from offset: UInt64, maxBytes: Int) throws -> Data {
        lock.withLock { _reads += 1 }
        return try inner.read(url, from: offset, maxBytes: maxBytes)
    }
}

@Suite struct UsageProviderTests {
    static let modified = UsageFixture.now.addingTimeInterval(-600)

    func provider(
        _ files: any RolloutFileSystem, clock: @escaping @Sendable () -> Date = { UsageFixture.now },
        tailBytes: Int = 512 << 10
    ) -> CodexUsageProvider {
        CodexUsageProvider(
            sessionsRoot: MemoryRolloutFiles.root, fileSystem: files, tailBytes: tailBytes, now: clock)
    }

    @Test func fiveHourAndWeeklyMapToTheExistingWindowModel() async throws {
        let files = MemoryRolloutFiles()
        files.set("a", try UsageFixture.text("usage-5h-weekly"), modified: Self.modified)
        let snapshot = try await provider(files).fetch(context: makeContext())
        #expect(snapshot.windows.map(\.name) == ["5h", "weekly"])
        #expect(snapshot.windows.map(\.used) == [42.5, 21])
        #expect(snapshot.windows.allSatisfy { $0.limit == nil })
        #expect(snapshot.windows.first?.resetsAt == UsageFixture.now.addingTimeInterval(3000))
        #expect(snapshot.fetchedAt == WireDate.date(from: "2026-12-01T10:20:00.000Z"))
        #expect(!snapshot.isStale)
    }

    @Test func aSnapshotOlderThanFifteenMinutesIsStale() async throws {
        let files = MemoryRolloutFiles()
        files.set("a", try UsageFixture.text("usage-5h-weekly"), modified: Self.modified)
        let later = UsageFixture.now.addingTimeInterval(20 * 60)
        let snapshot = try await provider(files, clock: { later }).fetch(context: makeContext())
        #expect(snapshot.isStale)
        #expect(snapshot.windows.count == 2)
    }

    @Test func weeklyOnlyAndMonthlyPlansWork() async throws {
        let weekly = MemoryRolloutFiles()
        weekly.set("a", try UsageFixture.text("usage-weekly-only"), modified: Self.modified)
        #expect(try await provider(weekly).fetch(context: makeContext()).windows.map(\.name) == ["weekly"])
        let monthly = MemoryRolloutFiles()
        monthly.set("a", try UsageFixture.text("usage-monthly"), modified: Self.modified)
        let snapshot = try await provider(monthly).fetch(context: makeContext())
        #expect(snapshot.windows.map(\.name) == ["720 h"])
        #expect(snapshot.windows.first?.used == 7)
    }

    @Test func noWindowMeansNoRing() async throws {
        let files = MemoryRolloutFiles()
        files.set("a", try UsageFixture.text("usage-no-rate-limits"), modified: Self.modified)
        let snapshot = try await provider(files).fetch(context: makeContext())
        #expect(snapshot.windows.isEmpty)
        #expect(snapshot.isStale)
    }

    @Test func aRolledOverWindowIsUnknownNotTheOldPercent() async throws {
        let files = MemoryRolloutFiles()
        files.set("a", try UsageFixture.text("usage-rolled-over"), modified: Self.modified)
        let snapshot = try await provider(files).fetch(context: makeContext())
        #expect(snapshot.windows.map(\.name) == ["weekly"])
    }

    @Test func nothingToReadIsNoData() async throws {
        let files = MemoryRolloutFiles()
        await #expect(throws: PlanUsageError.noData) { try await provider(files).fetch(context: makeContext()) }
        files.set("a", "not json\n", modified: Self.modified)
        await #expect(throws: PlanUsageError.noData) { try await provider(files).fetch(context: makeContext()) }
        files.failListing = true
        await #expect(throws: PlanUsageError.noData) { try await provider(files).fetch(context: makeContext()) }
    }

    @Test func theNewestSnapshotAcrossFilesWins() async throws {
        let files = MemoryRolloutFiles()
        files.set("old", try UsageFixture.text("usage-weekly-only"), modified: Self.modified.addingTimeInterval(-3600))
        files.set("new", try UsageFixture.text("usage-5h-weekly"), modified: Self.modified)
        let snapshot = try await provider(files).fetch(context: makeContext())
        #expect(snapshot.windows.map(\.name) == ["5h", "weekly"])
    }

    @Test func onlyTheTailOfAFileIsRead() async throws {
        let files = MemoryRolloutFiles()
        let filler = String(repeating: #"{"type":"response_item","payload":{"type":"message"}}"# + "\n", count: 400)
        let body = try UsageFixture.text("usage-5h-weekly")
        files.set("big", filler + body, modified: Self.modified)
        let counting = CountingFiles(files)
        let snapshot = try await provider(counting, tailBytes: 4096).fetch(context: makeContext())
        #expect(snapshot.windows.map(\.name) == ["5h", "weekly"])
        #expect(counting.reads == 1)
    }

    @Test func unchangedFilesAreNotReadAgainAndNewDataIs() async throws {
        let files = MemoryRolloutFiles()
        files.set("a", try UsageFixture.text("usage-weekly-only"), modified: Self.modified)
        let counting = CountingFiles(files)
        let usage = provider(counting)
        _ = try await usage.fetch(context: makeContext())
        let first = counting.reads
        let again = try await usage.fetch(context: makeContext())
        #expect(counting.reads == first)
        #expect(again.windows.map(\.name) == ["weekly"])
        files.append("a", try UsageFixture.text("usage-5h-weekly").split(separator: "\n").last.map { $0 + "\n" } ?? "")
        let updated = try await usage.fetch(context: makeContext())
        #expect(counting.reads > first)
        #expect(updated.windows.map(\.name) == ["5h", "weekly"])
    }

    @Test func theProviderNeedsNoCredentialAndRefreshesLocally() throws {
        let usage = provider(MemoryRolloutFiles())
        #expect(usage.id == "codex")
        #expect(usage.externalCredential == nil)
        #expect(
            usage.usesLocalSource(context: makeContext(), account: AgentAccount(id: .default, label: "", location: nil))
        )
        #expect(usage.refreshInterval == .seconds(300))
        #expect(String(localizedEnglish: usage.name) == "Codex")
        #expect(usage.localSourceNote != nil)
    }

    @Test func theAdapterRegistersTheProviderTheLogReaderAndTheSetting() throws {
        let adapter = CodexAdapter()
        #expect(adapter.capabilities == [.hooks, .transcriptWatch, .logReader, .usage])
        #expect(adapter.usageProvider?.id == "codex")
        #expect(adapter.logReader != nil)
        let setting = try #require(adapter.settings.first { $0.key == "usage_providers" })
        guard case .list(_, let defaults) = setting.kind else {
            Issue.record("not a list")
            return
        }
        #expect(defaults == ["local"])
        #expect(String(localizedEnglish: setting.label) == "Usage sources")
        #expect(adapter.priceProviderID == "codex")
    }
}

@Suite struct LogReaderTests {
    func reader(_ files: any RolloutFileSystem) -> CodexLogReader {
        CodexLogReader(sessionsRoot: MemoryRolloutFiles.root, fileSystem: files, now: { UsageFixture.now })
    }

    @Test func eachTokenCountBecomesOneRecordWithCachedTokensSplitOut() async throws {
        let files = MemoryRolloutFiles()
        files.set("a", try UsageFixture.text("usage-5h-weekly"), modified: UsageFixture.now)
        let url = MemoryRolloutFiles.url("a")
        #expect(try await reader(files).logFiles() == [url])
        let chunk = try await reader(files).readUsage(from: url, offset: 0)
        #expect(chunk.records.count == 2)
        let first = try #require(chunk.records.first)
        #expect(first.inputTokens == 60 && first.cacheReadTokens == 40 && first.outputTokens == 20)
        #expect(first.cacheCreationTokens == 0)
        #expect(first.messageID == "t60" && first.model == "sample-model")
        #expect(first.project == "/work/sample-project")
        #expect(first.sessionID == "00000000-0000-4000-8000-00000000c001")
        #expect(chunk.records.last?.messageID == "t410")
        #expect(chunk.records.last?.inputTokens == 200)
        #expect(chunk.nextOffset == UInt64(try UsageFixture.text("usage-5h-weekly").utf8.count))
        #expect(chunk.skippedLines == 2)
    }

    @Test func aReadFromTheMiddleLearnsTheSessionFromWhatCameBefore() async throws {
        let files = MemoryRolloutFiles()
        let text = try UsageFixture.text("usage-5h-weekly")
        files.set("a", text, modified: UsageFixture.now)
        let url = MemoryRolloutFiles.url("a")
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let upToFirstCount = lines.prefix(3).map { $0.utf8.count + 1 }.reduce(0, +)
        let chunk = try await reader(files).readUsage(from: url, offset: UInt64(upToFirstCount))
        #expect(chunk.records.map(\.messageID) == ["t410"])
        #expect(chunk.records.first?.model == "sample-model")
        #expect(chunk.records.first?.sessionID == "00000000-0000-4000-8000-00000000c001")
    }

    @Test func aRecordRepeatedWithTheSameTotalIsTheSameMessage() async throws {
        let files = MemoryRolloutFiles()
        let text = try UsageFixture.text("usage-no-rate-limits")
        files.set("a", text + (text.split(separator: "\n").last.map { $0 + "\n" } ?? ""), modified: UsageFixture.now)
        let chunk = try await reader(files).readUsage(from: MemoryRolloutFiles.url("a"), offset: 0)
        #expect(chunk.records.count == 2)
        #expect(Set(chunk.records.map(\.messageID)).count == 1)
    }

    @Test func recordsWithoutInfoOrSessionAreSkippedAndBadLinesCounted() async throws {
        let files = MemoryRolloutFiles()
        let orphan = try UsageFixture.text("usage-no-rate-limits").split(separator: "\n").last.map(String.init) ?? ""
        files.set("a", orphan + "\n" + "not json\n", modified: UsageFixture.now)
        let chunk = try await reader(files).readUsage(from: MemoryRolloutFiles.url("a"), offset: 0)
        #expect(chunk.records.isEmpty)
        #expect(chunk.skippedLines == 2)
    }

    @Test func anIncompleteLastLineIsNotConsumed() async throws {
        let files = MemoryRolloutFiles()
        let text = try UsageFixture.text("usage-no-rate-limits")
        files.set("a", text + #"{"type":"event_msg","pay"#, modified: UsageFixture.now)
        let chunk = try await reader(files).readUsage(from: MemoryRolloutFiles.url("a"), offset: 0)
        #expect(chunk.records.count == 1)
        #expect(chunk.nextOffset == UInt64(text.utf8.count))
    }
}
