import AgentKit
import Foundation

/// The external logins `ClaudePlanUsageProvider` holds in process memory for the session (SPEC §7.2, AD-9 amended
/// 2026-11-12), keyed by `ExternalCredentialDescriptor.id`: the Keychain is read once per launch (so macOS shows
/// its prompt at most once), then again only when the held token has expired or the endpoint rejected a token it had accepted.
///
/// It also remembers a refused prompt, a failed read or an expired login until a time, so the provider does not ask
/// again at each refresh (each ask can show a Keychain prompt).
/// Only the access token and its expiry are kept, never the refresh token; nothing is written to disk, renewed or
/// logged. One instance lives in ``ClaudeAdapter`` for the life of the process: relaunching forgets everything.
public actor ExternalCredentialCache {
    /// An access token read from the external item.
    struct Login: Sendable, Equatable {
        let accessToken: String
        let expiresAt: Date?
    }

    private var logins: [String: Login] = [:]
    /// Descriptor id → why and until when the Keychain is not asked again.
    private var backoffs: [String: Backoff] = [:]
    /// Descriptor ids whose held token the endpoint has accepted.
    private var validated: Set<String> = []
    /// Descriptor id → the one Keychain read (and its outcome) in flight, shared by concurrent fetches.
    private var inFlight: [String: Task<Result<String, PlanUsageError>, Never>] = [:]
    /// Descriptor ids whose Keychain item this process has already tried to read.
    private var attempted: Set<String> = []
    /// Descriptor id → why the next read happens, when it is not a plain refresh.
    private var pendingReasons: [String: ClaudeLoginRead.Reason] = [:]

    /// A refused, failed or expired read: the Keychain is not asked again before `until`, and each fetch in the
    /// meantime throws `error`.
    struct Backoff: Sendable, Equatable {
        let until: Date
        let error: PlanUsageError
    }

    public init() {}

    func login(for id: String) -> Login? { logins[id] }

    /// Holds a login just read from the Keychain. It is not validated until the endpoint accepts it.
    func hold(_ login: Login, for id: String) {
        logins[id] = login
        validated.remove(id)
    }

    /// The endpoint accepted the held token: a later 401 may be a token Claude Code rotated.
    func markValidated(_ id: String) { if logins[id] != nil { validated.insert(id) } }

    /// Whether the held token was accepted by the endpoint at least once.
    func isValidated(_ id: String) -> Bool { validated.contains(id) }

    /// Forgets the held login: the next fetch reads the Keychain again. `reason` is logged with that read.
    func drop(_ id: String, reason: ClaudeLoginRead.Reason? = nil) {
        logins[id] = nil
        validated.remove(id)
        if let reason { pendingReasons[id] = reason }
    }

    func backoff(for id: String) -> Backoff? { backoffs[id] }

    func backOff(_ id: String, until: Date, error: PlanUsageError) {
        logins[id] = nil
        validated.remove(id)
        backoffs[id] = Backoff(until: until, error: error)
    }

    func clearBackoff(_ id: String) { backoffs[id] = nil }

    /// Runs `work` unless one run for `id` is already in flight; concurrent callers share its result, so one
    /// Keychain read (one possible prompt) serves them all.
    func singleFlight(
        _ id: String, _ work: @escaping @Sendable () async -> Result<String, PlanUsageError>
    ) async -> Result<String, PlanUsageError> {
        if let running = inFlight[id] { return await running.value }
        let task = Task { await work() }
        inFlight[id] = task
        let result = await task.value
        inFlight[id] = nil
        return result
    }

    /// Why the Keychain is about to be read, and marks that it has been tried.
    func takeReadReason(_ id: String) -> ClaudeLoginRead.Reason {
        let reason = pendingReasons.removeValue(forKey: id) ?? (attempted.contains(id) ? .refresh : .launch)
        attempted.insert(id)
        return reason
    }

    /// Forgets the held login and the back-off (consent granted or revoked in Settings).
    func reset(_ id: String) {
        logins[id] = nil
        validated.remove(id)
        backoffs[id] = nil
        pendingReasons[id] = .consentGranted
    }
}
