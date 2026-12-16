import AgentKit
import Foundation
import Security
import os

/// The remote half of the single `claude` usage provider (Story 7.3, AD-23): plan windows from the endpoint in
/// ``ClaudePlanUsageClient``, through `AdapterContext.http` only (AD-16). `agents.usage` calls it only while the
/// adapter's `usage_providers` contains `plan`, and merges the windows with the local log data.
///
/// The credential comes from `plan_auth` (local): `token` reads the pasted `plan_token` from the adapter's
/// SecretStore at each fetch; `statusline` reads no credential (``ClaudeStatusLineSource`` reads the file
/// `vigie statusline` keeps).
///
/// `claude_code` is hybrid (2026-12-16, SPEC §7.2): the Keychain is read ONLY on the user's action.
///  a. A fresh status line capture (15 minutes or less, same Account) wins: no Keychain read, no network call.
///  b. Else a login already held in memory (and consent, and not expired) calls the endpoint: no Keychain read.
///  c. Else nothing is read in the background: the last capture (stale) or `.manualRefreshNeeded` is returned,
///     and `agents.usage` keeps its last values stale with their age and offers Refresh.
/// A `.user` fetch (the Refresh control, or consent just granted) follows a. and b., then reads the Keychain once
/// (concurrent ones share the read), holds the access token for the session and calls the endpoint. It ignores a
/// back-off: pressing Refresh is the user's decision. A refused prompt, a failed read, an expired login or a token
/// the endpoint rejects start a back-off (``denialBackoff``, ``failureBackoff``): background fetches then throw
/// the same error and never read; the next `.user` fetch tries again. A 401/403 in the background drops the held
/// token and falls to c. Each read attempt logs one line from ``ClaudeLoginRead`` (never a value). Only the
/// access token and its expiry are held, in process memory; nothing is written to disk or renewed.
public struct ClaudePlanUsageProvider: UsageProvider {
    public static let refreshInterval: Duration = .seconds(300)
    /// How long a refused Keychain prompt keeps the provider from asking again.
    public static let denialBackoff: Duration = .seconds(3600)
    /// How long a failed read, or an expired login, keeps the provider from reading the Keychain again.
    public static let failureBackoff: Duration = .seconds(3600)
    /// `readExternal` failures that mean the user (or macOS) refused the read: user cancel, authorization
    /// failed, no UI allowed.
    static let denialStatuses: Set<Int32> = [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed]

    let now: @Sendable () -> Date
    /// Expands `~` in Account locations (the credential of a non-default Account).
    let homeDirectory: URL
    /// Shared by every provider ``ClaudeAdapter/usageProvider`` returns.
    let credentials: ExternalCredentialCache
    /// `plan_auth = statusline`: the capture files `vigie statusline` writes.
    let statusLine: ClaudeStatusLineSource

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        credentialCache: ExternalCredentialCache = ExternalCredentialCache(),
        statusLineDirectory: URL = AppEnvironment.current.statusLineDirectory,
        statusLineReader: any ConfigFileReader = FileSystemConfigFileReader(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.homeDirectory = homeDirectory
        self.credentials = credentialCache
        self.statusLine = ClaudeStatusLineSource(directory: statusLineDirectory, reader: statusLineReader)
        self.now = now
    }

    public var id: AgentID { ClaudeAdapter.agentID }
    /// "Claude": the plan, not the CLI ("Claude plan usage unavailable").
    public var name: LocalizedStringResource { L10n.resource("claude.plan.name") }
    public var refreshInterval: Duration { Self.refreshInterval }
    public var externalCredential: ExternalCredentialDescriptor? { ClaudeCodeCredential.descriptor }

    /// The default Account's login item, or the one Claude Code keeps for the Account's `CLAUDE_CONFIG_DIR`.
    public func externalCredential(for account: AgentAccount) -> ExternalCredentialDescriptor? {
        ClaudeCodeCredential.descriptor(for: account, home: homeDirectory)
    }

    /// Consent granted or revoked in Settings: forget the held login and the back-off.
    public func resetExternalCredential(for account: AgentAccount) async {
        guard let descriptor = externalCredential(for: account) else { return }
        await credentials.reset(descriptor.id)
    }

    public func fetch(context: any AdapterContext) async throws -> UsageSnapshot {
        try await fetch(context: context, account: AgentAccount(id: .default, label: "", location: nil))
    }

    /// One Account for a background refresh: its `plan_auth` (`account.<id>.plan_auth` past the default), its
    /// pasted token (`plan_token.<id>`) or its Claude Code login. Never reads the Keychain.
    public func fetch(context: any AdapterContext, account: AgentAccount) async throws -> UsageSnapshot {
        try await fetch(context: context, account: account, trigger: .background)
    }

    public func fetch(context: any AdapterContext, account: AgentAccount, trigger: UsageFetchTrigger) async throws
        -> UsageSnapshot
    {
        switch planAuth(context: context, account: account) {
        case .statusLine:
            // A local file: no Keychain, no token, no network, no consent.
            return try statusLine.snapshot(account: account, now: now())
        case .token:
            let token = try await pastedToken(context: context, account: account)
            return try await ClaudePlanUsageClient(http: context.http).fetch(token: token, now: now())
        case .claudeCode:
            return try await fetchLogin(context: context, account: account, trigger: trigger)
        }
    }

    public func usesLocalSource(context: any AdapterContext, account: AgentAccount) -> Bool {
        planAuth(context: context, account: account) == .statusLine
    }

    /// `claude_code` is the one source that needs the user to ask for a fresh value.
    public func supportsManualRefresh(context: any AdapterContext, account: AgentAccount) -> Bool {
        planAuth(context: context, account: account) == .claudeCode
    }

    /// A fresh capture of the status line bridge for an Account on `claude_code`: free, polled every 30 s.
    public func freshLocalSnapshot(context: any AdapterContext, account: AgentAccount) async -> UsageSnapshot? {
        guard planAuth(context: context, account: account) == .claudeCode else { return nil }
        return freshCapture(account: account)
    }

    /// No capture file for the Account: the bridge is not installed (or has never run).
    public func localSourceMissing(context: any AdapterContext, account: AgentAccount) -> Bool {
        guard planAuth(context: context, account: account) == .claudeCode, let url = statusLine.fileURL(for: account)
        else { return false }
        return ((try? statusLine.reader.read(url)) ?? nil) == nil
    }

    func planAuth(context: any AdapterContext, account: AgentAccount) -> ClaudeAdapter.PlanAuth {
        let raw = context.settings.value(account.settingKey(ClaudeAdapter.SettingKey.planAuth), as: String.self)
        return ClaudeAdapter.PlanAuth(rawValue: raw ?? "") ?? .token
    }

    private func pastedToken(context: any AdapterContext, account: AgentAccount) async throws(PlanUsageError)
        -> String
    {
        let token: String?
        do {
            token = try await context.secrets.read(account.secretKey(ClaudeAdapter.SettingKey.planToken))
        } catch {
            throw .credentialMissing
        }
        guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw .credentialMissing
        }
        return token
    }

    // MARK: Claude Code login (hybrid)

    /// The capture of `account` when it is fresh and carries a window; nil otherwise.
    private func freshCapture(account: AgentAccount) -> UsageSnapshot? {
        guard let capture = try? statusLine.snapshot(account: account, now: now()), !capture.isStale else {
            return nil
        }
        return capture
    }

    private func fetchLogin(context: any AdapterContext, account: AgentAccount, trigger: UsageFetchTrigger)
        async throws -> UsageSnapshot
    {
        guard let descriptor = externalCredential(for: account) else { throw PlanUsageError.credentialMissing }
        // a. A fresh capture: no Keychain, no network.
        if let capture = freshCapture(account: account) { return capture }
        // b. A login held in memory: the endpoint, no Keychain.
        if let held = await heldToken(context: context, descriptor: descriptor) {
            do {
                return try await callEndpoint(token: held, context: context)
            } catch PlanUsageError.unauthorized {
                // Claude Code may have rotated it: forget it. The next step depends on who asked.
                await credentials.drop(descriptor.id, reason: .afterRejection)
            }
        }
        guard trigger == .user else {
            // c. Nothing usable and nobody asked: never the Keychain.
            return try await stateWithoutLogin(context: context, account: account, descriptor: descriptor)
        }
        // The user asked: one read (concurrent asks share it), then the endpoint.
        let fresh = try await externalToken(context: context, descriptor: descriptor)
        do {
            return try await callEndpoint(token: fresh, context: context)
        } catch PlanUsageError.unauthorized {
            await rejectFresh(descriptor, context: context)
            throw PlanUsageError.unauthorized
        }
    }

    private func callEndpoint(token: String, context: any AdapterContext) async throws -> UsageSnapshot {
        try await ClaudePlanUsageClient(http: context.http).fetch(token: token, now: now())
    }

    /// c: the last capture (stale, with its age) when there is one, else what keeps the user informed: the error
    /// of a refused or failed manual attempt while its back-off lasts, no consent, or `.manualRefreshNeeded`.
    private func stateWithoutLogin(
        context: any AdapterContext, account: AgentAccount, descriptor: ExternalCredentialDescriptor
    ) async throws -> UsageSnapshot {
        if let backoff = await credentials.backoff(for: descriptor.id), now() < backoff.until { throw backoff.error }
        if let capture = try? statusLine.snapshot(account: account, now: now()) { return capture }
        guard await context.secrets.hasConsent(for: descriptor) else { throw PlanUsageError.consentRequired }
        throw PlanUsageError.manualRefreshNeeded
    }

    /// The held login's token while consent still stands and it has not expired; else nil (and the login is
    /// dropped). Never reads the Keychain.
    private func heldToken(context: any AdapterContext, descriptor: ExternalCredentialDescriptor) async -> String? {
        guard let login = await credentials.login(for: descriptor.id) else { return nil }
        if await context.secrets.hasConsent(for: descriptor),
            let token = try? ClaudeCodeCredential.accessToken(of: login, now: now())
        {
            return token
        }
        // Expired, or consent revoked: never reuse it.
        await credentials.drop(descriptor.id)
        return nil
    }

    /// A token fresh from the Keychain that the endpoint rejects is a failed credential: ``failureBackoff``
    /// starts (background fetches throw `.unauthorized`, a manual refresh still reads once).
    private func rejectFresh(_ held: ExternalCredentialDescriptor, context: any AdapterContext) async {
        let seconds = Int(Self.failureBackoff.components.seconds)
        await credentials.backOff(
            held.id, until: now().addingTimeInterval(Double(seconds)), error: .unauthorized)
        context.log.notice(
            "\(ClaudeLoginRead.rejectedLine(reason: .manual, seconds: seconds), privacy: .public)")
    }

    /// One Keychain read for the user's action, held when it carries a valid token. Concurrent calls for one
    /// descriptor share one run, so one read (one possible prompt) serves them. Ignores a back-off.
    func externalToken(context: any AdapterContext, descriptor: ExternalCredentialDescriptor)
        async throws(PlanUsageError) -> String
    {
        let provider = self
        return try await credentials.singleFlight(descriptor.id) {
            do throws(PlanUsageError) {
                return .success(try await provider.readExternalToken(context: context, descriptor: descriptor))
            } catch {
                return .failure(error)
            }
        }.get()
    }

    private func readExternalToken(context: any AdapterContext, descriptor: ExternalCredentialDescriptor)
        async throws(PlanUsageError) -> String
    {
        // A sibling manual refresh may have held a token while this one waited.
        if let token = await heldToken(context: context, descriptor: descriptor) { return token }
        guard await context.secrets.hasConsent(for: descriptor) else { throw .consentRequired }
        let current = now()
        // Pressing Refresh is the user's decision: a back-off from an earlier attempt does not stop it.
        await credentials.clearBackoff(descriptor.id)
        let reason = await credentials.takeReadReason(descriptor.id)
        let text: String
        do {
            text = try await context.secrets.readExternal(descriptor)
        } catch SecretStoreError.consentRequired {
            throw .consentRequired
        } catch SecretStoreError.failed(let status) where Self.denialStatuses.contains(status) {
            throw await backOff(descriptor, .credentialDenied, .denied(status), reason, context, current)
        } catch SecretStoreError.notFound {
            throw await backOff(descriptor, .credentialMissing, .missing, reason, context, current)
        } catch SecretStoreError.failed(let status) {
            throw await backOff(descriptor, .credentialMissing, .error(status), reason, context, current)
        } catch {
            throw await backOff(descriptor, .credentialMissing, .error(nil), reason, context, current)
        }
        do {
            let login = try ClaudeCodeCredential.login(fromJSON: text)
            let token = try ClaudeCodeCredential.accessToken(of: login, now: current)
            await credentials.hold(login, for: descriptor.id)
            context.log.notice(
                "\(ClaudeLoginRead.line(reason: reason, outcome: .held, backoff: false), privacy: .public)")
            return token
        } catch {
            let outcome: ClaudeLoginRead.Outcome = error == .credentialExpired ? .expired : .malformed
            throw await backOff(descriptor, error, outcome, reason, context, current)
        }
    }

    /// Starts the back-off for a read that did not give a usable login, logs the attempt, returns `error`.
    private func backOff(
        _ descriptor: ExternalCredentialDescriptor, _ error: PlanUsageError, _ outcome: ClaudeLoginRead.Outcome,
        _ reason: ClaudeLoginRead.Reason, _ context: any AdapterContext, _ current: Date
    ) async -> PlanUsageError {
        let length = outcome.isDenial ? Self.denialBackoff : Self.failureBackoff
        await credentials.backOff(
            descriptor.id, until: current.addingTimeInterval(Double(length.components.seconds)), error: error)
        context.log.notice("\(ClaudeLoginRead.line(reason: reason, outcome: outcome, backoff: true), privacy: .public)")
        return error
    }
}
