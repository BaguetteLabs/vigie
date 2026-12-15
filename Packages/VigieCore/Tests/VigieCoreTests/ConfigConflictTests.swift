import Foundation
import ModuleKit
import Synchronization
import Testing

@testable import VigieCore

/// iCloud conflict versions that the tests control (never the real iCloud Drive).
final class FakeConflictVersions: ConfigConflictVersionProviding {
    struct Item {
        var id: String
        var date: Date?
        var data: Data?  // nil: reading fails
    }

    private let state = Mutex<(items: [Item], resolved: [String], failResolve: Bool, failAfter: Int?)>(
        ([], [], false, nil))

    func set(_ items: [Item]) { state.withLock { $0.items = items } }
    /// The remove of version number `count + 1` throws (earlier ones succeed).
    func setFailAfter(_ count: Int?) { state.withLock { $0.failAfter = count } }
    func setFailResolve(_ fail: Bool) { state.withLock { $0.failResolve = fail } }
    var resolved: [String] { state.withLock { $0.resolved } }
    var unresolvedCount: Int { state.withLock { $0.items.count } }

    func unresolvedVersions(of url: URL) -> [ConfigConflictVersion] {
        state.withLock { $0.items }.map { item in
            ConfigConflictVersion(
                id: item.id, modificationDate: item.date,
                read: {
                    guard let data = item.data else { throw CocoaError(.fileReadUnknown) }
                    return data
                })
        }
    }

    func markResolved(_ versions: [ConfigConflictVersion], of url: URL) throws {
        try state.withLock { state in
            if state.failResolve { throw CocoaError(.fileWriteUnknown) }
            if let limit = state.failAfter, state.resolved.count >= limit { throw CocoaError(.fileWriteUnknown) }
            let ids = Set(versions.map(\.id))
            state.resolved += versions.map(\.id)
            state.items.removeAll { ids.contains($0.id) }
        }
    }
}

/// Story 16.4: conflicting iCloud versions of `config.toml` are saved as dated copies, never lost.
@MainActor @Suite struct ConfigConflictTests {
    let fixture = ConfigFixture()
    let versions = FakeConflictVersions()
    nonisolated static let first = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated static let second = Date(timeIntervalSince1970: 1_800_000_500)

    func makeStore(config: String = "[closed]\nslots = 2\n") async throws -> (ConfigStore, ManualDirectoryWatcher) {
        try fixture.writeConfig(config)
        let watcher = ManualDirectoryWatcher()
        let store = ConfigStore(environment: fixture.environment, watcher: watcher, debounce: .zero)
        store.conflictVersions = versions
        store.conflictClock = { Self.first }
        await store.start()
        return (store, watcher)
    }

    func copies() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: fixture.configFolder.path)
            .filter { $0.hasPrefix("config.conflict-") }.sorted()
    }

    @Test func noConflictsChangeNothing() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        await store.fireAndSettle(watcher)
        #expect(try copies().isEmpty)
        #expect(store.conflictNotices.isEmpty)
        #expect(store.problems.isEmpty)
        #expect(versions.resolved.isEmpty)
    }

    @Test func twoVersionsAreSavedAsDatedCopiesNextToTheConfigAndResolved() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        versions.set([
            .init(id: "b", date: Self.second, data: Data("[closed]\nslots = 4\n".utf8)),
            .init(id: "a", date: Self.first, data: Data("[closed]\nslots = 3\n".utf8)),
        ])

        await store.fireAndSettle(watcher)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let names = [Self.first, Self.second].map { "config.conflict-\(formatter.string(from: $0)).toml" }
        #expect(try copies() == names)
        #expect(
            try String(contentsOf: fixture.configFolder.appendingPathComponent(names[0]), encoding: .utf8)
                == "[closed]\nslots = 3\n")
        #expect(
            try String(contentsOf: fixture.configFolder.appendingPathComponent(names[1]), encoding: .utf8)
                == "[closed]\nslots = 4\n")
        #expect(versions.resolved.sorted() == ["a", "b"])
        #expect(store.conflictNotices.map(\.id) == names)
        // The current file and its values are untouched.
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == "[closed]\nslots = 2\n")
        #expect(store.value("closed.slots", as: Int.self) == 2)
        // Nothing lands in themes/.
        #expect(!FileManager.default.fileExists(atPath: fixture.configFolder.appendingPathComponent("themes").path))
        #expect(store.problems.isEmpty)

        // A later reload finds nothing more: no second copy, no second notice.
        await store.fireAndSettle(watcher)
        #expect(try copies() == names)
        #expect(store.conflictNotices.count == 2)
    }

    @Test func versionsWithTheSameDateGetDistinctNames() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        versions.set([
            .init(id: "a", date: Self.first, data: Data("a".utf8)),
            .init(id: "b", date: Self.first, data: Data("b".utf8)),
        ])

        await store.fireAndSettle(watcher)

        #expect(try copies().count == 2)
        #expect(Set(store.conflictNotices.map(\.id)).count == 2)
    }

    @Test func aVersionThatCannotBeReadLeavesEverythingUnresolvedAndPostsAProblem() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        versions.set([
            .init(id: "a", date: Self.first, data: Data("[closed]\nslots = 3\n".utf8)),
            .init(id: "b", date: Self.second, data: nil),
        ])

        await store.fireAndSettle(watcher)

        #expect(versions.resolved.isEmpty && versions.unresolvedCount == 2)
        #expect(try copies().isEmpty)  // the copy that worked was removed again: no duplicates on the retry
        #expect(store.conflictNotices.isEmpty)
        #expect(store.problems.contains { $0.kind == .conflictCopyFailed })
        #expect(store.value("closed.slots", as: Int.self) == 2)

        // Once the version can be read the next reload saves both and the problem goes away.
        versions.set([
            .init(id: "a", date: Self.first, data: Data("[closed]\nslots = 3\n".utf8)),
            .init(id: "b", date: Self.second, data: Data("[closed]\nslots = 4\n".utf8)),
        ])
        await store.fireAndSettle(watcher)
        #expect(try copies().count == 2)
        #expect(!store.problems.contains { $0.kind == .conflictCopyFailed })
    }

    @Test func aFailedResolveKeepsTheVersionsAndRemovesThisAttemptsCopies() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        versions.setFailResolve(true)
        versions.set([.init(id: "a", date: Self.first, data: Data("x".utf8))])

        await store.fireAndSettle(watcher)

        #expect(versions.unresolvedCount == 1)
        #expect(try copies().isEmpty)
        #expect(store.problems.contains { $0.kind == .conflictCopyFailed })
    }

    @Test func aSecondRemoveThatFailsKeepsEveryCopyAndTheNextRunDoesNotDuplicate() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        versions.setFailAfter(1)
        versions.set([
            .init(id: "a", date: Self.first, data: Data("a".utf8)),
            .init(id: "b", date: Self.second, data: Data("b".utf8)),
        ])

        await store.fireAndSettle(watcher)

        #expect(versions.resolved == ["a"] && versions.unresolvedCount == 1)
        let kept = try copies()
        #expect(kept.count == 2)  // "a" is gone from iCloud: its copy must stay; "b" keeps its copy too
        #expect(store.problems.contains { $0.kind == .conflictCopyFailed })

        versions.setFailAfter(nil)
        await store.fireAndSettle(watcher)

        #expect(try copies() == kept)  // reused, not duplicated
        #expect(versions.unresolvedCount == 0)
        #expect(!store.problems.contains { $0.kind == .conflictCopyFailed })
    }

    @Test func anInvalidCurrentConfigKeepsTheLastValidValuesWhileConflictsAreSaved() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        try fixture.writeConfig("[closed]\nslots = \n")
        versions.set([.init(id: "a", date: Self.first, data: Data("[closed]\nslots = 3\n".utf8))])

        await store.fireAndSettle(watcher)

        #expect(store.value("closed.slots", as: Int.self) == 2)
        #expect(store.problems.contains { if case .invalidFile = $0.kind { true } else { false } })
        #expect(try copies().count == 1)
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == "[closed]\nslots = \n")
    }

    @Test func theLocalFileIsNeverChecked() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        await store.fireAndSettle(watcher)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: fixture.localURL.deletingLastPathComponent().path)
                .allSatisfy { !$0.hasPrefix("config.conflict-") })
    }

    // MARK: - Notice

    @Test func theReporterPostsOneInfoNoticePerCopyOnce() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        let notifier = SetupRecordingNotifier()
        let reporter = SetupProblemReporter(
            configStore: store, hotkeys: HotkeyCenter(binding: FakeHotkeyBinding()), notifier: notifier)
        reporter.refresh()
        #expect(notifier.events.isEmpty)
        versions.set([.init(id: "a", date: Self.first, data: Data("x".utf8))])
        await store.fireAndSettle(watcher)

        reporter.refresh()
        reporter.refresh()
        await store.fireAndSettle(watcher)
        reporter.refresh()

        let event = try #require(notifier.events.first)
        #expect(notifier.events.count == 1)
        #expect(event.kind == "setup.problem" && event.severity == .info)
        #expect(event.title == "Conflicting copy of config.toml saved")
        let name = try #require(store.conflictNotices.first?.id)
        let body = try #require(event.body)
        #expect(body.contains(name))
        #expect(body.contains(fixture.environment.abbreviatingHome(fixture.configFolder)))
        #expect(event.dedupeKey == "config-conflict:" + name)
    }

    @Test func aFailedSaveShowsAWarnSetupProblem() async throws {
        let (store, watcher) = try await makeStore()
        defer { store.stop() }
        let notifier = SetupRecordingNotifier()
        let reporter = SetupProblemReporter(
            configStore: store, hotkeys: HotkeyCenter(binding: FakeHotkeyBinding()), notifier: notifier)
        versions.set([.init(id: "a", date: Self.first, data: nil)])

        await store.fireAndSettle(watcher)
        reporter.refresh()

        let event = try #require(notifier.events.first)
        #expect(notifier.events.count == 1)
        #expect(event.severity == .warn && event.kind == "setup.problem")
        #expect(event.title == "config.toml has conflicting versions")
    }
}
