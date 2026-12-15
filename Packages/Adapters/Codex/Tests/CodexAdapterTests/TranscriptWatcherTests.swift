import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

/// The adapter's transcript source (Story 8.2): fixtures through the tailer and the watcher, fake file system.
@Suite struct TranscriptWatcherTests {
    static let now = Date(timeIntervalSince1970: 1_000_100)

    static func fixture(_ name: String) throws -> String {
        String(decoding: try RolloutFixture.data(name), as: UTF8.self)
    }

    private func tailer(_ files: MemoryRolloutFiles) -> CodexRolloutTailer {
        CodexRolloutTailer(root: MemoryRolloutFiles.root, fileSystem: files)
    }

    @Test func theAdapterOffersTheWatcherAndTheCapability() {
        let adapter = CodexAdapter()
        #expect(adapter.capabilities.contains(.transcriptWatch))
        #expect(adapter.transcriptWatcher != nil)
    }

    @Test func aFixtureTurnFlowsWorkingThenDone() async throws {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        files.set("turn", try Self.fixture("normal-turn"))
        let events = await tail.poll(now: Self.now)
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit, .turnEnd])
        #expect(Set(events.map(\.context.sessionKey)).count == 1)
        #expect(events.first?.context.cwd?.path == "/work/sample-project")
    }

    @Test func aTurnThatIsOpenShowsAsWorkingUntilItsEndArrives() async throws {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        let lines = RolloutFixture.completeLines(try RolloutFixture.data("normal-turn"))
        let upToStart = lines.prefix(3).map { String(decoding: $0, as: UTF8.self) + "\n" }.joined()
        files.set("turn", upToStart)
        #expect(await tail.poll(now: Self.now).map(\.name) == [.sessionStart, .promptSubmit])
        #expect(await tail.rollouts.first?.turnOpen == true)
        files.append("turn", String(decoding: lines.last ?? Data(), as: UTF8.self) + "\n")
        #expect(await tail.poll(now: Self.now).map(\.name) == [.turnEnd])
    }

    @Test func twoConcurrentSessionsKeepTheirOwnKeys() async throws {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        let first = try Self.fixture("normal-turn")
        let second = first.replacingOccurrences(of: "a001", with: "b002").replacingOccurrences(
            of: "/work/sample-project", with: "/work/other")
        files.set("one", first)
        files.set("two", second, modified: Date(timeIntervalSince1970: 1_000_001))
        let events = await tail.poll(now: Self.now)
        let ids = Set(events.map(\.context.sessionKey.sessionID))
        #expect(ids.count == 2)
        #expect(Set(events.compactMap(\.context.cwd?.path)) == ["/work/sample-project", "/work/other"])
        #expect(events.count == 6)
    }

    @Test func aResumedFileIsOneSessionWithASecondTurn() async throws {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        files.set("resumed", try Self.fixture("resumed"))
        let events = await tail.poll(now: Self.now)
        #expect(events.filter { $0.name == .sessionStart }.count == 1)
        #expect(Set(events.map(\.context.sessionKey)).count == 1)
    }

    @Test func aTruncatedFileStartsOverWithoutADuplicateSessionRow() async throws {
        let files = MemoryRolloutFiles()
        let tail = tailer(files)
        _ = await tail.poll(now: Self.now)
        files.set("turn", try Self.fixture("normal-turn"))
        let before = await tail.poll(now: Self.now)
        files.set("turn", String(try Self.fixture("normal-turn").prefix(300)))
        let after = await tail.poll(now: Self.now)
        #expect(await tail.counts.resets == 1)
        #expect(Set((before + after).map(\.context.sessionKey)).count == 1)
        #expect(await tail.rollouts.count == 1)
    }

    @Test func theWatcherStreamYieldsTheFixtureEventsAndStopsOnCancel() async throws {
        let files = MemoryRolloutFiles()
        var limits = CodexRolloutTailer.Limits()
        limits.workingInterval = .milliseconds(5)
        limits.idleInterval = .milliseconds(5)
        let watcher = CodexTranscriptWatcher(fileSystem: files, limits: limits)
        let optionalStream = watcher.events(home: URL(fileURLWithPath: "/home/x"), now: { Self.now })
        let stream = try #require(optionalStream)
        let text = try Self.fixture("normal-turn")
        let reader = Task { () -> [AgentEvent.Name] in
            var names: [AgentEvent.Name] = []
            for await batch in stream {
                names += batch.map(\.name)
                if names.count >= 3 { break }
            }
            return names
        }
        try await Task.sleep(for: .milliseconds(40))
        files.set("turn", text)
        #expect(await reader.value == [.sessionStart, .promptSubmit, .turnEnd])
        var lines = 0
        for await _ in watcher.watch(path: MemoryRolloutFiles.url("turn")) { lines += 1 }
        #expect(lines == 0)
    }

    @Test func noEventTheReducerCouldReadAsBlockedOrFailedComesFromAFixture() async throws {
        for name in RolloutFixture.names {
            let (events, _) = try RolloutFixture.replay(name)
            #expect(events.allSatisfy { $0.name != .needsInput && $0.name != .sessionError })
        }
    }
}
