import AgentKit
import Foundation

/// One rate-limit window of a Codex `token_count` record (Story 8.3).
public struct CodexRateWindow: Hashable, Sendable {
    /// `window_minutes`: 300 (5 h), 10080 (7 days), anything else (one sample was 43200). The window's identity:
    /// never the key it sat under (`primary`, `secondary`).
    public let minutes: Int
    /// `used_percent`, clamped to 0...100.
    public let usedPercent: Double
    /// `resets_at` (Unix seconds); nil when the record has none.
    public let resetsAt: Date?

    public init(minutes: Int, usedPercent: Double, resetsAt: Date?) {
        self.minutes = minutes
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }

    /// The `UsageWindow.name` the Usage tab and the ring know: `5h`, `weekly`, `daily`. Any other length is named by
    /// ``label``, which the dial does not draw yet.
    public var usageName: String {
        switch minutes {
        case 300: "5h"
        case 10_080: "weekly"
        case 1_440: "daily"
        default: Self.label(minutes: minutes)
        }
    }

    /// `5 h`, `7 d`, `N h` for whole hours, else `N min`.
    public var label: String { Self.label(minutes: minutes) }

    public static func label(minutes: Int) -> String {
        if minutes == 10_080 { return "7 d" }
        if minutes > 0, minutes % 60 == 0 { return "\(minutes / 60) h" }
        return "\(minutes) min"
    }
}

/// Token totals of a Codex `token_count` record (`total_token_usage`), all integers; a missing key is 0.
public struct CodexTokenTotals: Hashable, Sendable {
    public var input = 0
    public var cachedInput = 0
    public var cacheWriteInput = 0
    public var output = 0
    public var reasoningOutput = 0
    public var total = 0

    public init() {}
}

/// What the newest `token_count` records of one rollout file say.
public struct CodexRateLimitSnapshot: Hashable, Sendable {
    /// The timestamp of the record that carried the rate limits (or the tokens when there are no limits).
    public var at: Date
    /// `plan_type` as Codex wrote it (`plus`, `pro`, ...), kept as a label.
    public var planType: String?
    /// The windows with a known length whose reset time has not passed, sorted by length.
    public var windows: [CodexRateWindow]
    /// `total_token_usage` of the newest record that has it.
    public var tokens: CodexTokenTotals?
    /// The record had a `rate_limits` object, even with no window left in it.
    public internal(set) var hasLimits = false

    public init(at: Date, planType: String? = nil, windows: [CodexRateWindow] = [], tokens: CodexTokenTotals? = nil) {
        self.at = at
        self.planType = planType
        self.windows = windows
        self.tokens = tokens
    }
}

/// Pure reader of the `token_count` records of Codex rollout files (SPEC §7.2, Story 8.3). No I/O, no clock, no
/// state, never throws, never keeps text.
///
/// Shape (key names from the 2026-12-15 study of `0.173.0-alpha.4.1` files; the `0.167.0` shape is unverified):
/// `{"type":"event_msg","timestamp":..,"payload":{"type":"token_count","info":{"total_token_usage":{..},
/// "last_token_usage":{..},..},"rate_limits":{"plan_type":..,"primary":{..}|null,"secondary":{..}|null,..}}}`;
/// a window is `{"used_percent":n,"window_minutes":n|null,"resets_at":unix_seconds|null}`.
///
/// - Windows are keyed by `window_minutes`, never by `primary` or `secondary`: a monthly window (43200) can sit
///   under `primary` with `secondary` null.
/// - A null window, a window without `used_percent` or without `window_minutes` is skipped.
/// - A window whose `resets_at` is not after `now` rolled over: its percent no longer holds, so it is dropped
///   (unknown, never the old value).
public enum CodexRateLimitDecoder {
    /// One line (no trailing newline) → the snapshot it carries; nil when the line is not a `token_count`
    /// record. `now` filters rolled-over windows.
    public static func snapshot(line: Data, fallback: Date, now: Date) -> CodexRateLimitSnapshot? {
        guard line.count <= CodexRolloutDecoder.maxLineBytes,
            let record = try? JSONDecoder().decode(Record.self, from: line),
            record.type == "event_msg", let payload = record.payload, payload["type"]?.stringValue == "token_count"
        else { return nil }
        let at = record.timestamp.flatMap(WireDate.date(from:)) ?? fallback
        var snapshot = CodexRateLimitSnapshot(at: at)
        snapshot.tokens = totals(payload["info"]?["total_token_usage"])
        if case .object(let limits)? = payload["rate_limits"] {
            snapshot.planType = limits["plan_type"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            snapshot.windows = limits.values.compactMap { window($0, now: now) }
                .sorted { $0.minutes < $1.minutes }
            snapshot.hasLimits = true
        }
        return snapshot
    }

    /// The newest `token_count` data of `data`, the bytes of a rollout file read from `start` (a tail read begins
    /// inside a line: the first line is dropped when `startsMidLine`). Windows and plan come from the newest record
    /// that has a `rate_limits` object (even with no window left: a newer record that has none says Codex stopped
    /// reporting them); tokens from the newest record that has `total_token_usage`.
    public static func latest(in data: Data, startsMidLine: Bool, fallback: Date, now: Date) -> CodexRateLimitSnapshot?
    {
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true).map { Data($0) }
        // The last line has no newline yet when the file is being written: it is not complete.
        if data.last != UInt8(ascii: "\n"), !lines.isEmpty { lines.removeLast() }
        if startsMidLine, !lines.isEmpty { lines.removeFirst() }
        var limits: CodexRateLimitSnapshot?
        var tokens: CodexTokenTotals?
        var newest: Date?
        for line in lines.reversed() {
            if limits != nil, tokens != nil { break }
            guard let found = snapshot(line: line, fallback: fallback, now: now) else { continue }
            newest = newest ?? found.at
            if limits == nil, found.hasLimits { limits = found }
            if tokens == nil, let total = found.tokens { tokens = total }
        }
        guard var result = limits ?? newest.map({ CodexRateLimitSnapshot(at: $0) }) else { return nil }
        result.tokens = tokens
        return result
    }

    // MARK: Parsing

    private struct Record: Decodable {
        let type: String?
        let timestamp: String?
        let payload: JSONValue?
    }

    private static func window(_ value: JSONValue, now: Date) -> CodexRateWindow? {
        guard case .object(let fields) = value, let minutes = integer(fields["window_minutes"]), minutes > 0,
            let used = number(fields["used_percent"])
        else { return nil }
        var resetsAt: Date?
        if let seconds = number(fields["resets_at"]) {
            let date = Date(timeIntervalSince1970: seconds)
            guard date > now else { return nil }
            resetsAt = date
        }
        return CodexRateWindow(minutes: minutes, usedPercent: min(100, max(0, used)), resetsAt: resetsAt)
    }

    private static func totals(_ value: JSONValue?) -> CodexTokenTotals? {
        guard case .object(let fields)? = value else { return nil }
        var totals = CodexTokenTotals()
        totals.input = integer(fields["input_tokens"]) ?? 0
        totals.cachedInput = integer(fields["cached_input_tokens"]) ?? 0
        totals.cacheWriteInput = integer(fields["cache_write_input_tokens"]) ?? 0
        totals.output = integer(fields["output_tokens"]) ?? 0
        totals.reasoningOutput = integer(fields["reasoning_output_tokens"]) ?? 0
        totals.total = integer(fields["total_tokens"]) ?? 0
        return totals
    }

    static func number(_ value: JSONValue?) -> Double? {
        guard case .number(let number)? = value, number.isFinite else { return nil }
        return number
    }

    /// A whole number, never negative, within `Int` range.
    static func integer(_ value: JSONValue?) -> Int? {
        guard let number = number(value), number >= 0, number < 9e15 else { return nil }
        return Int(number)
    }
}
