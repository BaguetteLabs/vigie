import AgentKit
import Foundation
import os

/// The plan windows of Codex (Story 8.3), read from the `token_count` records Codex writes into its own rollout
/// files. No credential, no consent, no network (AD-16): only local files, through the ``RolloutFileSystem`` seam,
/// off the main actor (`agents.usage` calls `fetch` from its scheduler).
///
/// - Reads only the newest ``maxFiles`` rollout files modified in the last ``window``, and only the last
///   ``tailBytes`` of each: bounded work.
/// - The newest snapshot wins across files. Windows are keyed by `window_minutes` (``CodexRateWindow``); a window
///   whose reset time passed is left out. No window left: the snapshot has none, is stale, and shows no ring (A18).
/// - `isStale` when the snapshot is older than ``staleAfter`` (15 min), as for Claude Code's status line source:
///   Codex writes the limits only while it runs. `fetchedAt` is the record's time (capped at now).
/// - Nothing to read (no rollout file, or no `token_count` in the tails) throws `PlanUsageError.noData`: Settings
///   says what is awaited, no alert.
/// - Refresh: `usesLocalSource` is true, so `agents.usage` calls `fetch` every 30 s, and the provider's
///   ``refreshInterval`` is 5 min. A call that finds the files unchanged (same paths, sizes and dates) answers from
///   its cache without reading them: an idle Codex costs one directory listing per 30 s.
public final class CodexUsageProvider: UsageProvider {
    public static let refreshInterval: Duration = .seconds(300)
    /// A snapshot older than this is returned stale.
    public static let staleAfter: TimeInterval = 900

    let sessionsRoot: URL
    let fileSystem: any RolloutFileSystem
    let now: @Sendable () -> Date
    /// Newest rollout files read per fetch.
    let maxFiles: Int
    /// Bytes read from the end of each file.
    let tailBytes: Int
    /// How far back a file's modification date may be: a weekly window can be set by a session of last week.
    let window: TimeInterval

    private struct Cache {
        var signature: [RolloutFileInfo] = []
        var snapshot: CodexRateLimitSnapshot?
    }
    private let cache = OSAllocatedUnfairLock(initialState: Cache())

    public init(
        sessionsRoot: URL, fileSystem: any RolloutFileSystem = DiskRolloutFileSystem(), maxFiles: Int = 6,
        tailBytes: Int = 512 << 10, window: TimeInterval = 8 * 24 * 3600,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sessionsRoot = sessionsRoot
        self.fileSystem = fileSystem
        self.maxFiles = maxFiles
        self.tailBytes = tailBytes
        self.window = window
        self.now = now
    }

    public var id: AgentID { CodexAdapter.agentID }
    /// "Codex": the plan, not the CLI.
    public var name: LocalizedStringResource { L10n.resource("codex.usage.name") }
    public var refreshInterval: Duration { Self.refreshInterval }

    /// The note Settings › Usage shows under the plan toggle.
    public var localSourceNote: LocalizedStringResource? { L10n.resource("codex.usage.note") }

    public func usesLocalSource(context: any AdapterContext, account: AgentAccount) -> Bool { true }

    public func fetch(context: any AdapterContext) async throws -> UsageSnapshot {
        let current = now()
        let files: [RolloutFileInfo]
        do {
            files = Array(
                try fileSystem.rolloutFiles(
                    under: sessionsRoot, since: current.addingTimeInterval(-window), limit: maxFiles)
            )
        } catch {
            throw PlanUsageError.noData
        }
        guard !files.isEmpty else { throw PlanUsageError.noData }
        let cached = cache.withLock { $0 }
        let snapshot: CodexRateLimitSnapshot?
        if cached.signature == files, let held = cached.snapshot {
            snapshot = held
        } else {
            snapshot = newest(in: files, now: current)
            cache.withLock { $0 = Cache(signature: files, snapshot: snapshot) }
        }
        guard let snapshot else { throw PlanUsageError.noData }
        // A cached snapshot is checked again: a window may have reset since it was read.
        let windows = snapshot.windows.filter { $0.resetsAt.map { $0 > current } ?? true }
            .map { UsageWindow(name: $0.usageName, used: $0.usedPercent, limit: nil, resetsAt: $0.resetsAt) }
        var seen: Set<String> = []
        let unique = windows.filter { seen.insert($0.name).inserted }
        let capturedAt = min(snapshot.at, current)
        let aged = current.timeIntervalSince(capturedAt) > Self.staleAfter
        return UsageSnapshot(windows: unique, fetchedAt: capturedAt, isStale: aged || unique.isEmpty)
    }

    /// The newest snapshot over the tails of `files` that has rate limits, else the newest of any `token_count`.
    private func newest(in files: [RolloutFileInfo], now: Date) -> CodexRateLimitSnapshot? {
        var best: CodexRateLimitSnapshot?
        for file in files {
            let start = file.size > UInt64(tailBytes) ? file.size - UInt64(tailBytes) : 0
            guard let data = try? fileSystem.read(file.url, from: start, maxBytes: tailBytes),
                let found = CodexRateLimitDecoder.latest(
                    in: data, startsMidLine: start > 0, fallback: file.modified, now: now)
            else { continue }
            if let current = best {
                let better = found.hasLimits != current.hasLimits ? found.hasLimits : found.at > current.at
                if better { best = found }
            } else {
                best = found
            }
        }
        return best
    }
}
