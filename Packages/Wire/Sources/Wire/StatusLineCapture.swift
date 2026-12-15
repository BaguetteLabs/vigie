import Foundation

/// What `vigie statusline` keeps of the JSON Claude Code feeds its status line command: the plan rate limits and
/// nothing else (no cwd, model, transcript path or session id). One file per Account under
/// `AppEnvironment.statusLineDirectory`; the Claude adapter reads it.
///
/// ```json
/// {"version":1,"account":"default","captured_at":1765800000,
///  "rate_limits":{"five_hour":{"used_percentage":42,"resets_at":1765810000},
///                 "seven_day":{"used_percentage":10,"resets_at":1766300000}}}
/// ```
public struct StatusLineCapture: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    /// The window objects kept inside `rate_limits`, each with only these members.
    public static let windowKeys = ["five_hour", "seven_day"]
    public static let windowMembers = ["used_percentage", "resets_at"]
    /// `spend_limit` keeps its scalar members.
    public static let spendKey = "spend_limit"

    public var version: Int
    public var account: String
    /// Unix epoch seconds of the capture.
    public var capturedAt: Double
    public var rateLimits: JSONValue

    enum CodingKeys: String, CodingKey {
        case version, account
        case capturedAt = "captured_at"
        case rateLimits = "rate_limits"
    }

    public init(account: String, capturedAt: Date, rateLimits: JSONValue) {
        version = Self.currentVersion
        self.account = account
        self.capturedAt = capturedAt.timeIntervalSince1970
        self.rateLimits = rateLimits
    }

    /// An Account id is a slug (`default`, `work-2`): lowercase ASCII letters, digits and `-`, starting with a
    /// letter, at most 32 characters (the same rule as `AccountID` in AgentKit).
    public static func isValidAccountID(_ text: String) -> Bool {
        guard (1...32).contains(text.utf8.count), let first = text.unicodeScalars.first,
            ("a"..."z").contains(first)
        else { return false }
        return text.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// The `rate_limits` of Claude Code's status line JSON, reduced to the known members; nil when the JSON has no
    /// `rate_limits` object (not a subscriber, or no API response yet) or no known window in it.
    public static func extractRateLimits(from json: JSONValue) -> JSONValue? {
        guard case .object(let limits)? = json["rate_limits"] else { return nil }
        var kept: [String: JSONValue] = [:]
        for key in windowKeys {
            guard case .object(let window)? = limits[key] else { continue }
            let members = window.filter { windowMembers.contains($0.key) && $0.value.isNumber }
            if !members.isEmpty { kept[key] = .object(members) }
        }
        if case .object(let spend)? = limits[spendKey] {
            let scalars = spend.filter { $0.value.isScalar }
            if !scalars.isEmpty { kept[spendKey] = .object(scalars) }
        }
        let hasWindow = windowKeys.contains { kept[$0] != nil }
        return hasWindow ? .object(kept) : nil
    }
}

extension JSONValue {
    fileprivate var isNumber: Bool {
        if case .number = self { return true }
        return false
    }

    fileprivate var isScalar: Bool {
        switch self {
        case .bool, .number, .string: true
        case .null, .array, .object: false
        }
    }
}
