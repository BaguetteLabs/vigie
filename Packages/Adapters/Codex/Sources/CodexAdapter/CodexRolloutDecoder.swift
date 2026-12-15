import AgentKit
import Foundation

/// Reads the lines of one Codex rollout file (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`) and maps them to
/// normalized events (SPEC §8.3, Story 8.2, AD-5). The adapter only emits events; the `SessionStore` decides the
/// status.
///
/// The decoder keeps what one file has told it so far (session id, working folder, model, whether a turn is open),
/// so feed it the lines of one file, in order. It is a value: no I/O, no clock, never throws. A line that is not a
/// JSON object, or longer than ``maxLineBytes``, is counted and skipped. A record it does not know is counted and
/// ignored (Codex adds record types between versions).
///
/// | Record | Event |
/// | --- | --- |
/// | `session_meta` (first for a session id) | `session.start` with the session id and `cwd` |
/// | `event_msg` / `task_started` | `prompt.submit` (a turn started: the session is working) |
/// | `event_msg` / `task_complete` | `turn.end` |
/// | `turn_context` | nothing: updates `cwd` and `model` for the next events |
///
/// A rollout can never say "waiting for approval" or "failed": no `needs.input` and no `session.error` is produced
/// (Settings says so). Tool calls are not mapped: their keys are not verified. Keys come from a key-name study of
/// local `0.173.0-alpha.4.1` files; the `0.167.0` shape is unverified (`Tests/Fixtures/rollout-sample/README.md`).
public struct CodexRolloutDecoder: Sendable {
    /// Longest line read, in bytes. A longer line is dropped whole.
    public static let maxLineBytes = 1 << 20

    /// What the decoder did with the lines it was given. Counts only: never line content.
    public struct Counts: Hashable, Sendable {
        public var lines = 0
        public var events = 0
        /// Valid JSON objects of a type this decoder does not map (including `event_msg` types it ignores).
        public var ignored = 0
        /// Not a JSON object.
        public var malformed = 0
        /// Longer than ``CodexRolloutDecoder/maxLineBytes``.
        public var oversize = 0
        /// A record that needs a session id, read before any `session_meta`.
        public var orphans = 0

        /// Files that shrank (truncated or replaced) and were read again from the start.
        public var resets = 0
        /// Files that vanished or could not be read between listing and reading.
        public var unreadable = 0

        public init() {}

        public func subtracting(_ other: Counts) -> Counts {
            var result = Counts()
            result.lines = lines - other.lines
            result.events = events - other.events
            result.ignored = ignored - other.ignored
            result.malformed = malformed - other.malformed
            result.oversize = oversize - other.oversize
            result.orphans = orphans - other.orphans
            result.resets = resets - other.resets
            result.unreadable = unreadable - other.unreadable
            return result
        }

        public mutating func add(_ other: Counts) {
            lines += other.lines
            events += other.events
            ignored += other.ignored
            malformed += other.malformed
            oversize += other.oversize
            orphans += other.orphans
            resets += other.resets
            unreadable += other.unreadable
        }
    }

    public private(set) var sessionID: String?
    public private(set) var cwd: URL?
    public private(set) var model: String?
    /// True between `task_started` and `task_complete`.
    public private(set) var turnOpen = false
    public private(set) var counts = Counts()

    private let agentID: AgentID

    public init(agentID: AgentID = CodexAdapter.agentID) {
        self.agentID = agentID
    }

    private struct Record: Decodable {
        let type: String?
        let timestamp: String?
        let payload: JSONValue?
    }

    /// Decodes one line (no trailing newline). `fallback` dates an event whose record has no readable `timestamp`.
    public mutating func decode(line: Data, fallback: Date) -> [AgentEvent] {
        counts.lines += 1
        guard line.count <= Self.maxLineBytes else {
            counts.oversize += 1
            return []
        }
        guard let record = try? JSONDecoder().decode(Record.self, from: line) else {
            counts.malformed += 1
            return []
        }
        let at = record.timestamp.flatMap(WireDate.date(from:)) ?? fallback
        let payload = record.payload
        switch record.type {
        case "session_meta":
            return emit(sessionMeta(payload, at: at))
        case "turn_context":
            updateContext(payload)
            return []
        case "event_msg":
            switch payload?["type"]?.stringValue {
            case "task_started":
                return emit(turnStart(at: at))
            case "task_complete":
                return emit(turnEnd(at: at))
            default:
                counts.ignored += 1
                return []
            }
        default:
            counts.ignored += 1
            return []
        }
    }

    // MARK: Records

    private mutating func sessionMeta(_ payload: JSONValue?, at: Date) -> AgentEvent? {
        guard let id = payload?["session_id"]?.stringValue, !id.isEmpty else {
            counts.ignored += 1
            return nil
        }
        if let folder = Self.folder(payload?["cwd"]) { cwd = folder }
        // A resumed rollout repeats `session_meta` with the same id: not a new session.
        guard id != sessionID else { return nil }
        sessionID = id
        turnOpen = false
        return .sessionStart(context(at: at), model: model)
    }

    private mutating func updateContext(_ payload: JSONValue?) {
        if let folder = Self.folder(payload?["cwd"]) { cwd = folder }
        if let name = payload?["model"]?.stringValue, !name.isEmpty { model = name }
    }

    private mutating func turnStart(at: Date) -> AgentEvent? {
        guard sessionID != nil else {
            counts.orphans += 1
            return nil
        }
        turnOpen = true
        return .promptSubmit(context(at: at))
    }

    private mutating func turnEnd(at: Date) -> AgentEvent? {
        guard sessionID != nil else {
            counts.orphans += 1
            return nil
        }
        turnOpen = false
        return .turnEnd(context(at: at))
    }

    private mutating func emit(_ event: AgentEvent?) -> [AgentEvent] {
        guard let event else { return [] }
        counts.events += 1
        return [event]
    }

    private func context(at: Date) -> AgentEventContext {
        AgentEventContext(
            sessionKey: SessionKey(agentID: agentID, sessionID: sessionID ?? ""), cwd: cwd, at: at)
    }

    private static func folder(_ value: JSONValue?) -> URL? {
        guard let path = value?.stringValue, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}
