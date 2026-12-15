import AgentKit
import Foundation
import os

/// Follows the Codex rollout files under one sessions folder and turns their new lines into events (SPEC §8.3,
/// Story 8.2). An actor, so all file reads happen off the main actor; the folder and the file system are injected
/// (no home folder literal here: the caller passes `<home>/.codex/sessions`, `CodexAdapter.sessionsURL(home:)`).
///
/// Each ``poll(now:)``:
/// - lists the regular `rollout-*.jsonl` files modified within ``Limits/window``, newest first; symbolic links are
///   not listed, and only the newest ``Limits/maxTailedFiles`` are read;
/// - for a file seen for the first time on the very first poll (a session that ran before Vigie started), reads only
///   its first line to learn the session id and folder, then starts at the end: old turns are not replayed;
/// - for a file that appears later, reads it from its first byte;
/// - reads the bytes after the saved offset, keeps an incomplete last line until its newline arrives, and decodes
///   the complete lines with the file's own ``CodexRolloutDecoder``;
/// - starts over from byte 0 when a file got smaller (truncated or replaced), and forgets a file that was deleted or
///   no longer qualifies.
///
/// Counts only are kept and logged; no line text is ever stored or logged.
public actor CodexRolloutTailer {
    public struct Limits: Sendable {
        /// How far back a file's modification date may be.
        public var window: TimeInterval = 24 * 60 * 60
        /// Files listed at most per poll.
        public var maxListedFiles = 64
        /// Files read at most (the newest ones).
        public var maxTailedFiles = 8
        /// Bytes read from one file in one poll; the rest comes with the next poll.
        public var maxReadBytes = 4 << 20
        /// Poll interval while a turn is open in a tailed file.
        public var workingInterval: Duration = .seconds(2)
        /// Poll interval when no turn is open.
        public var idleInterval: Duration = .seconds(10)

        public init() {}
    }

    /// What the tailer knows about one followed file.
    public struct Rollout: Hashable, Sendable {
        public let url: URL
        public let sessionID: String?
        /// The session's working folder; the module derives the project name from it (`ProjectFolder`).
        public let cwd: URL?
        public let model: String?
        public let turnOpen: Bool
    }

    private struct Tracked {
        var offset: UInt64
        var decoder: CodexRolloutDecoder
        var carry = Data()
        /// The current line is over the bound: drop bytes up to the next newline.
        var skipping = false
    }

    public let root: URL
    public let limits: Limits
    /// Everything counted since the start. Counts only.
    public private(set) var counts = CodexRolloutDecoder.Counts()

    private let fileSystem: any RolloutFileSystem
    private var tracked: [URL: Tracked] = [:]
    private var known: Set<URL> = []
    private var polled = false

    public init(root: URL, fileSystem: any RolloutFileSystem, limits: Limits = Limits()) {
        self.root = root
        self.fileSystem = fileSystem
        self.limits = limits
    }

    /// The followed files, newest path first by name.
    public var rollouts: [Rollout] {
        tracked.map { url, state in
            Rollout(
                url: url, sessionID: state.decoder.sessionID, cwd: state.decoder.cwd, model: state.decoder.model,
                turnOpen: state.decoder.turnOpen)
        }.sorted { $0.url.path > $1.url.path }
    }

    /// 2 s while a turn is open in a followed file, slower when idle.
    public var nextPollDelay: Duration {
        tracked.values.contains { $0.decoder.turnOpen } ? limits.workingInterval : limits.idleInterval
    }

    /// Reads what is new and returns the events, oldest file first, each file in order.
    public func poll(now: Date) -> [AgentEvent] {
        defer { polled = true }
        let listed: [RolloutFileInfo]
        do {
            listed = try fileSystem.rolloutFiles(
                under: root, since: now.addingTimeInterval(-limits.window), limit: limits.maxListedFiles)
        } catch {
            counts.unreadable += 1
            return []
        }
        let selected = Array(listed.prefix(limits.maxTailedFiles))
        let selectedURLs = Set(selected.map(\.url))
        for url in tracked.keys where !selectedURLs.contains(url) { tracked[url] = nil }

        var events: [AgentEvent] = []
        for info in selected.reversed() {
            events += follow(info, now: now)
        }
        // Never forgotten: a session file that ages out of the window and is written again is not new.
        known.formUnion(listed.map(\.url))
        return events
    }

    // MARK: One file

    private func follow(_ info: RolloutFileInfo, now: Date) -> [AgentEvent] {
        var state: Tracked
        if var existing = tracked[info.url] {
            if info.size < existing.offset {
                counts.resets += 1
                existing = Tracked(offset: 0, decoder: CodexRolloutDecoder())
            }
            state = existing
        } else if polled, !known.contains(info.url) {
            state = Tracked(offset: 0, decoder: CodexRolloutDecoder())
        } else {
            tracked[info.url] = prime(info)
            return []
        }
        guard info.size > state.offset else {
            tracked[info.url] = state
            return []
        }
        do {
            let data = try fileSystem.read(info.url, from: state.offset, maxBytes: limits.maxReadBytes)
            state.offset += UInt64(data.count)
            let before = state.decoder.counts
            let events = consume(data, into: &state, now: now)
            counts.add(state.decoder.counts.subtracting(before))
            tracked[info.url] = state
            return events
        } catch {
            counts.unreadable += 1
            tracked[info.url] = nil
            return []
        }
    }

    /// A file that existed before the first poll (or that came back after being skipped): learn the session from
    /// its first line, then start at the end.
    private func prime(_ info: RolloutFileInfo) -> Tracked {
        var state = Tracked(offset: 0, decoder: CodexRolloutDecoder())
        guard let head = try? fileSystem.read(info.url, from: 0, maxBytes: CodexRolloutDecoder.maxLineBytes + 1)
        else {
            counts.unreadable += 1
            return state
        }
        guard let newline = head.firstIndex(of: Self.newline) else {
            // The first line is not complete yet: read the file from its start when it is.
            return state
        }
        let before = state.decoder.counts
        _ = state.decoder.decode(line: head.subdata(in: head.startIndex..<newline), fallback: .distantPast)
        counts.add(state.decoder.counts.subtracting(before))
        state.offset = info.size
        return state
    }

    private static let newline = UInt8(ascii: "\n")

    /// Appends `data` to the file's carry, decodes each complete line, keeps the incomplete rest.
    private func consume(_ data: Data, into state: inout Tracked, now: Date) -> [AgentEvent] {
        var buffer = state.carry
        var chunk = data
        if state.skipping {
            guard let newline = chunk.firstIndex(of: Self.newline) else { return [] }
            chunk = chunk.suffix(from: chunk.index(after: newline))
            state.skipping = false
        }
        buffer.append(chunk)
        var events: [AgentEvent] = []
        var start = buffer.startIndex
        while let newline = buffer[start...].firstIndex(of: Self.newline) {
            let line = buffer.subdata(in: start..<newline)
            if !line.isEmpty { events += state.decoder.decode(line: line, fallback: now) }
            start = buffer.index(after: newline)
        }
        let rest = buffer.subdata(in: start..<buffer.endIndex)
        if rest.count > CodexRolloutDecoder.maxLineBytes {
            counts.oversize += 1
            state.carry = Data()
            state.skipping = true
        } else {
            state.carry = rest
        }
        return events
    }

    // MARK: Running

    /// Polls until the consumer cancels, each time waiting ``nextPollDelay``. Yields only non-empty batches. Logs
    /// the counts of lines it could not use, never their content.
    public nonisolated func events(
        now: @escaping @Sendable () -> Date = { Date() }, log: Logger? = nil
    ) -> AsyncStream<[AgentEvent]> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    let before = await self.counts
                    let batch = await self.poll(now: now())
                    if !batch.isEmpty { continuation.yield(batch) }
                    let delta = await self.counts.subtracting(before)
                    if delta.malformed + delta.oversize + delta.resets + delta.unreadable > 0 {
                        log?.info(
                            "codex rollout: malformed=\(delta.malformed) oversize=\(delta.oversize) resets=\(delta.resets) unreadable=\(delta.unreadable)"
                        )
                    }
                    do { try await Task.sleep(for: await self.nextPollDelay) } catch { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
