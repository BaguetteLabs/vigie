import Foundation

/// The one log line written per read attempt of Claude Code's login item (SPEC §7.2): why it was read, what came
/// back, whether a back-off started. Built from these enums only, so it can never carry the item's data, an
/// account name or a token. Find it with
/// `log stream --level info --predicate 'subsystem BEGINSWITH "fr.baguettelabs.vigie" AND eventMessage CONTAINS "claude login"'`.
enum ClaudeLoginRead {
    enum Reason: String, Sendable {
        /// First read since the process started.
        case launch
        /// A later read: the held token expired, or none is held, at a refresh or when a view opened.
        case refresh
        /// The first fetch after the endpoint rejected the token (401/403).
        case afterRejection = "after 401"
        /// The first read after consent was granted or revoked in Settings.
        case consentGranted = "consent granted"
    }

    enum Outcome: Sendable, Equatable {
        case held
        case expired
        case denied(Int32)
        case missing
        /// Any other failure, with its OSStatus when there is one.
        case error(Int32?)
        /// The item held text that is not a usable login.
        case malformed

        var isDenial: Bool {
            if case .denied = self { return true }
            return false
        }

        var text: String {
            switch self {
            case .held: "held"
            case .expired: "expired"
            case .denied(let status): "denied(\(status))"
            case .missing: "missing"
            case .error(let status): status.map { "error(\($0))" } ?? "error"
            case .malformed: "malformed"
            }
        }
    }

    /// The endpoint rejected (401/403) a token that was just read from the Keychain: the item is not read again
    /// for `seconds`.
    static func rejectedLine(reason: Reason, seconds: Int) -> String {
        "claude login read: reason=\(reason.rawValue) outcome=rejected backoff=\(seconds)s"
    }

    static func line(reason: Reason, outcome: Outcome, backoff: Bool) -> String {
        "claude login read: reason=\(reason.rawValue) outcome=\(outcome.text) backoff=\(backoff ? "set" : "none")"
    }
}
