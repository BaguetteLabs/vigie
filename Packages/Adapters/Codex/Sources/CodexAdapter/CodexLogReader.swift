import AgentKit
import Foundation
import os

/// Token usage of Codex for the Usage tab (Story 8.3, AD-23: one parser of the agent's logs): one ``UsageRecord`` per
/// `token_count` record that carries `last_token_usage` and `total_token_usage`, from the rollout files under
/// `~/.codex/sessions`. Only local files, through the ``RolloutFileSystem`` seam. `agents.usage` ingests through
/// ``logFiles()`` and ``readUsage(from:offset:)``.
///
/// Mapping, per `last_token_usage` (OpenAI counting; the key names are from the `0.173.0-alpha.4.1` study, the
/// `0.167.0` shape is unverified):
/// - `cached_input_tokens` is a part of `input_tokens`: it becomes the cache-read count, and the input count is
///   what is left (never below 0); `cache_write_input_tokens` (when present) is taken out of the input the same way
///   and becomes the cache-creation count.
/// - `reasoning_output_tokens` is a part of `output_tokens`: not added again.
/// - The message id is `t<total_tokens>` of `total_token_usage`, which only grows: a record Codex repeats with the
///   same total is the same response (the last write wins in the store).
/// - Session, working folder and model come from the file's `session_meta` and `turn_context` records. A read that
///   starts inside a file learns them from the part before the offset (read once, bounded to ``contextBytes``).
///
/// Cost: the price table has no Codex models, so Codex records are unpriced (`≈`), never an invented number.
public struct CodexLogReader: AgentLogReader {
    public let sessionsRoot: URL
    let fileSystem: any RolloutFileSystem
    let now: @Sendable () -> Date
    /// Files older than this are not listed (the history keeps 7 days).
    let window: TimeInterval
    let maxFiles: Int
    /// Bytes read per step.
    static let blockSize = 4 << 20
    /// Bytes read at most to learn a file's session, folder and model before an offset.
    static let contextBytes = 8 << 20

    private struct FileContext: Sendable {
        var sessionID: String?
        var cwd: String?
        var model: String?
        /// The offset this context is valid for.
        var offset: UInt64 = 0
    }
    private let contexts = Contexts()

    private final class Contexts: Sendable {
        let lock = OSAllocatedUnfairLock(initialState: [String: FileContext]())
    }

    public init(
        sessionsRoot: URL, fileSystem: any RolloutFileSystem = DiskRolloutFileSystem(), maxFiles: Int = 400,
        window: TimeInterval = 8 * 24 * 3600, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sessionsRoot = sessionsRoot
        self.fileSystem = fileSystem
        self.maxFiles = maxFiles
        self.window = window
        self.now = now
    }

    public func logFiles() async throws -> [URL] {
        try fileSystem.rolloutFiles(
            under: sessionsRoot, since: now().addingTimeInterval(-window), limit: maxFiles
        ).map(\.url).sorted { $0.path < $1.path }
    }

    /// Codex has no per-line log stream for other consumers: `agents.usage` uses ``readUsage(from:offset:)``.
    public func read(since: Date?) async throws -> [LogEntry] { [] }

    public func readUsage(from file: URL, offset: UInt64) async throws -> UsageChunk {
        var context = knownContext(of: file, at: offset)
        var consumed = offset
        var pending = Data()
        var records: [UsageRecord] = []
        var skipped = 0
        var malformed = 0
        var position = offset
        while true {
            let block = try fileSystem.read(file, from: position, maxBytes: Self.blockSize)
            if block.isEmpty { break }
            position += UInt64(block.count)
            pending.append(block)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                switch Self.classify(pending[start..<newline], context: &context) {
                case .record(let record): records.append(record)
                case .skipped: skipped += 1
                case .malformed: malformed += 1
                case .blank: break
                }
                start = pending.index(after: newline)
            }
            consumed += UInt64(pending.distance(from: pending.startIndex, to: start))
            pending = Data(pending[start...])
        }
        context.offset = consumed
        let final = context
        contexts.lock.withLock { $0[file.path] = final }
        return UsageChunk(records: records, nextOffset: consumed, skippedLines: skipped, malformedLines: malformed)
    }

    // MARK: Context

    private func knownContext(of file: URL, at offset: UInt64) -> FileContext {
        if offset == 0 { return FileContext() }
        if let held = contexts.lock.withLock({ $0[file.path] }), held.offset == offset { return held }
        // A read that starts inside the file (after a relaunch): learn the context from what comes before.
        var context = FileContext()
        var position: UInt64 = 0
        var pending = Data()
        let limit = min(offset, UInt64(Self.contextBytes))
        while position < limit {
            guard let block = try? fileSystem.read(file, from: position, maxBytes: Self.blockSize), !block.isEmpty
            else { break }
            position += UInt64(block.count)
            pending.append(block)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                Self.learn(pending[start..<newline], into: &context)
                start = pending.index(after: newline)
            }
            pending = Data(pending[start...])
        }
        return context
    }

    private static let sessionMarker = Data(#""session_meta""#.utf8)
    private static let turnMarker = Data(#""turn_context""#.utf8)
    private static let tokenMarker = Data(#""token_count""#.utf8)

    private struct Line: Decodable {
        let type: String?
        let timestamp: String?
        let payload: JSONValue?
    }

    /// Updates `context` from a `session_meta` or `turn_context` line.
    private static func learn(_ line: some DataProtocol, into context: inout FileContext) {
        let data = Data(line)
        guard data.range(of: sessionMarker) != nil || data.range(of: turnMarker) != nil,
            let decoded = try? JSONDecoder().decode(Line.self, from: data), let payload = decoded.payload
        else { return }
        switch decoded.type {
        case "session_meta":
            if let id = payload["session_id"]?.stringValue, !id.isEmpty { context.sessionID = id }
            if let cwd = payload["cwd"]?.stringValue, cwd.hasPrefix("/") { context.cwd = cwd }
        case "turn_context":
            if let cwd = payload["cwd"]?.stringValue, cwd.hasPrefix("/") { context.cwd = cwd }
            if let model = payload["model"]?.stringValue, !model.isEmpty { context.model = model }
        default: break
        }
    }

    enum LineResult: Equatable {
        case record(UsageRecord)
        case skipped
        case malformed
        case blank
    }

    private static func classify(_ slice: some DataProtocol, context: inout FileContext) -> LineResult {
        let line = Data(slice)
        if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return .blank }
        guard line.count <= CodexRolloutDecoder.maxLineBytes else { return .malformed }
        if line.range(of: tokenMarker) == nil {
            learn(line, into: &context)
            return .skipped
        }
        guard let decoded = try? JSONDecoder().decode(Line.self, from: line) else { return .malformed }
        guard decoded.type == "event_msg", let payload = decoded.payload, payload["type"]?.stringValue == "token_count"
        else { return .skipped }
        // `info` is null on a record that only carries rate limits.
        guard case .object(let info)? = payload["info"], case .object(let last)? = info["last_token_usage"],
            case .object(let total)? = info["total_token_usage"],
            let totalTokens = CodexRateLimitDecoder.integer(total["total_tokens"]), totalTokens > 0
        else { return .skipped }
        guard let stamp = decoded.timestamp, let at = WireDate.date(from: stamp) else { return .malformed }
        guard let sessionID = context.sessionID else { return .skipped }
        let input = CodexRateLimitDecoder.integer(last["input_tokens"]) ?? 0
        let cached = CodexRateLimitDecoder.integer(last["cached_input_tokens"]) ?? 0
        let written = CodexRateLimitDecoder.integer(last["cache_write_input_tokens"]) ?? 0
        let output = CodexRateLimitDecoder.integer(last["output_tokens"]) ?? 0
        return .record(
            UsageRecord(
                at: at, model: context.model ?? "unknown", project: context.cwd ?? "codex", sessionID: sessionID,
                messageID: "t\(totalTokens)", requestID: nil, inputTokens: max(0, input - cached - written),
                outputTokens: output, cacheCreationTokens: written, cacheReadTokens: cached))
    }
}
