import AgentKit
import Foundation

/// The external logins `ClaudePlanUsageProvider` holds in process memory for the session (SPEC §7.2, AD-9 amended
/// 2026-11-12, amended 2026-12-16), keyed by `ExternalCredentialDescriptor.id`: the Keychain is read only when the
/// user asks (Refresh, or consent just granted), never in the background; after a relaunch nothing is held.
///
/// It also remembers a refused prompt, a failed read, an expired login or a rejected token until a time, so
/// background refreshes keep reporting it without reading (a manual Refresh still tries).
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
    /// Descriptor id → the one Keychain read (and its outcome) in flight, shared by concurrent fetches.
    private var inFlight: [String: Task<Result<String, PlanUsageError>, Never>] = [:]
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

    /// Holds a login just read from the Keychain.
    func hold(_ login: Login, for id: String) {
        logins[id] = login
    }

    /// Forgets the held login: the next manual refresh reads the Keychain again. `reason` is logged with that
    /// read.
    func drop(_ id: String, reason: ClaudeLoginRead.Reason? = nil) {
        logins[id] = nil
        if let reason { pendingReasons[id] = reason }
    }

    func backoff(for id: String) -> Backoff? { backoffs[id] }

    func backOff(_ id: String, until: Date, error: PlanUsageError) {
        logins[id] = nil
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

    /// Why the Keychain is about to be read: a pending reason, else the user's Refresh.
    func takeReadReason(_ id: String) -> ClaudeLoginRead.Reason {
        pendingReasons.removeValue(forKey: id) ?? .manual
    }

    /// Forgets the held login and the back-off (consent granted or revoked in Settings).
    func reset(_ id: String) {
        logins[id] = nil
        backoffs[id] = nil
        pendingReasons[id] = .consentGranted
    }
}
