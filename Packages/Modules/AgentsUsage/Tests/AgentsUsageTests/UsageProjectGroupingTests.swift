import AgentKit
import Foundation
import Testing

@testable import AgentsUsage

private struct FakeDisk: ProjectFileSystem {
    var directories: Set<String> = []
    var files: [String: String] = [:]

    func isDirectory(_ path: String) -> Bool? {
        if directories.contains(path) { return true }
        return files[path] == nil ? nil : false
    }

    func readTextFile(_ path: String) -> String? { files[path] }
}

/// A repository, one of its worktrees, a plain folder (no git) and a folder that no longer exists.
private let disk = FakeDisk(
    directories: ["/w/vigie/.git", "/w/vigie/.worktrees"],
    files: ["/w/vigie/.worktrees/diagnostics/.git": "gitdir: /w/vigie/.git/worktrees/diagnostics\n"])

@Suite struct UsageProjectGroupingTests {
    private func series(projects: [String], resolver: UsageProjectResolver) async throws -> UsageSeries {
        let sandbox = try Sandbox()
        let store = try UsageStore(directory: sandbox.storage)
        let records = projects.enumerated().map { index, project in
            UsageRecord(
                at: Date(timeIntervalSince1970: 1_794_100_000 + Double(index)), model: "claude-opus-5-5",
                project: project, sessionID: "s\(index)", messageID: "m\(index)", requestID: nil, inputTokens: 10,
                outputTokens: 1, cacheCreationTokens: 0, cacheReadTokens: 0)
        }
        try await store.commit(
            provider: "claude", path: "/a.jsonl", state: IngestFileState(offset: 1, size: 1, mtime: 1),
            records: records)
        let history = UsageHistory(
            store: store, estimator: try CostEstimator.bundled(), calendar: .current, projects: resolver)
        return try await history.usage(since: .distantPast, until: .distantFuture.addingTimeInterval(-1), bucket: .day)
    }

    @Test func aWorktreeAndItsRepositoryAddUpAsOneProject() async throws {
        let resolver = UsageProjectResolver(fileSystem: disk)
        let result = try await series(
            projects: ["/w/vigie", "/w/vigie/.worktrees/diagnostics", "/w/vigie/Packages/Core"], resolver: resolver)
        #expect(result.byProject.keys.sorted() == ["/w/vigie"])
        #expect(result.byProject["/w/vigie"]?.records == 3)
    }

    @Test func aFolderWithoutGitKeepsItsOwnNameAndADeletedFolderToo() async throws {
        let resolver = UsageProjectResolver(fileSystem: disk)
        let result = try await series(projects: ["/w/plain", "/gone/old-app", "-Users-me-app"], resolver: resolver)
        #expect(result.byProject.keys.sorted() == ["-Users-me-app", "/gone/old-app", "/w/plain"])
        let panel = AgentsUsageModule.costPanel(today: result)
        guard case .list(let list) = panel else {
            Issue.record("expected a list")
            return
        }
        #expect(Set(list.rows.map(\.name)) == ["plain", "old-app", "-Users-me-app"])
    }

    @Test func eachDistinctFolderIsResolvedOnce() async throws {
        let resolver = UsageProjectResolver(fileSystem: disk)
        let folders = ["/w/vigie", "/w/vigie/.worktrees/diagnostics"]
        let projects = (0..<50).map { folders[$0 % 2] }
        _ = try await series(projects: projects, resolver: resolver)
        // The 50 records collapse to 2 rows per slot at most; a second query hits the cache only.
        let resolved = await resolver.resolutions
        _ = try await series(projects: projects, resolver: resolver)
        #expect(await resolver.resolutions == resolved)
        #expect(resolved == 2)
        #expect(await resolver.cacheHits >= 2)
    }
}
