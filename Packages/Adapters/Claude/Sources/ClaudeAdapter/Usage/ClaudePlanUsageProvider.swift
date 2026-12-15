import AgentKit
import Foundation
import Security
import os

/// The remote half of the single `claude` usage provider (Story 7.3, AD-23): plan windows from the endpoint in
/// ``ClaudePlanUsageClient``, through `AdapterContext.http` only (AD-16). `agents.usage` calls it only while the
/// adapter's `usage_providers` contains `plan`, and merges the windows with the local log data.
///
/// The credential comes from `plan_auth` (local): `token` reads the pasted `plan_token` from the adapter's
/// SecretStore at each fetch; `claude_code` reads Claude Code's login through `readExternal` (consent required)
/// once and holds its access token in ``ExternalCredentialCache`` for the session (SPEC §7.2): the Keychain is
/// read again only when the held token has expired, or, once, on the fetch after the endpoint rejected a token it
/// had accepted before (401/403, Claude Code may have rotated it). A token fresh from the Keychain that the
/// endpoint rejects starts a ``failureBackoff`` instead: the Keychain is not read again until it ends.
/// `statusline` reads no credential: ``ClaudeStatusLineSource`` reads the file `vigie statusline` keeps.
/// A refused Keychain prompt throws `.credentialDenied` and the Keychain is not asked again for
/// ``denialBackoff`` (or until consent is granted again, or the next launch). A read that fails otherwise, or
/// returns an expired or unusable login, backs off for ``failureBackoff`` the same way, so a Claude Code that
/// rewrites its item (which can drop Vigie's trust and prompt again) is not read at each refresh. Each read
/// attempt logs one line from ``ClaudeLoginRead`` (never a value). Nothing is written to disk or renewed.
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

    /// One Account: its `plan_auth` (`account.<id>.plan_auth` past the default), its pasted token
    /// (`plan_token.<id>`) or its Claude Code login.
    public func fetch(context: any AdapterContext, account: AgentAccount) async throws -> UsageSnapshot {
        // `statusline` reads a local file: no Keychain, no token, no network, no consent.
        if planAuth(context: context, account: account) == .statusLine {
            return try statusLine.snapshot(account: account, now: now())
        }
        let (token, held) = try await credential(context: context, account: account)
        do {
            let snapshot = try await ClaudePlanUsageClient(http: context.http).fetch(token: token, now: now())
            if let held { await credentials.markValidated(held.id) }
            return snapshot
        } catch PlanUsageError.unauthorized {
            if let held { await reject(held, context: context) }
            throw PlanUsageError.unauthorized
        }
    }

    public func usesLocalSource(context: any AdapterContext, account: AgentAccount) -> Bool {
        planAuth(context: context, account: account) == .statusLine
    }

    func planAuth(context: any AdapterContext, account: AgentAccount) -> ClaudeAdapter.PlanAuth {
        let raw = context.settings.value(account.settingKey(ClaudeAdapter.SettingKey.planAuth), as: String.self)
        return ClaudeAdapter.PlanAuth(rawValue: raw ?? "") ?? .token
    }

    /// The endpoint rejected the held login. One the endpoint had accepted before may have been rotated by Claude
    /// Code: it is dropped, and the next fetch reads the Keychain once (not this one). One it never accepted just
    /// came from the Keychain: reading again would give the same token (and a possible prompt), so the provider
    /// backs off for ``failureBackoff`` instead. A re-read token that is rejected falls in that second case.
    private func reject(_ held: ExternalCredentialDescriptor, context: any AdapterContext) async {
        if await credentials.isValidated(held.id) {
            await credentials.drop(held.id, reason: .afterRejection)
            return
        }
        let seconds = Int(Self.failureBackoff.components.seconds)
        await credentials.backOff(
            held.id, until: now().addingTimeInterval(Double(seconds)), error: .unauthorized)
        context.log.notice(
            "\(ClaudeLoginRead.rejectedLine(reason: .afterRejection, seconds: seconds), privacy: .public)")
    }

    func credential(context: any AdapterContext) async throws(PlanUsageError) -> String {
        try await credential(context: context, account: AgentAccount(id: .default, label: "", location: nil)).token
    }

    /// The token, and the external descriptor it came from (nil for a pasted token).
    func credential(context: any AdapterContext, account: AgentAccount) async throws(PlanUsageError) -> (
        token: String, held: ExternalCredentialDescriptor?
    ) {
        switch planAuth(context: context, account: account) {
        case .statusLine:
            // Never reaches here (``fetch(context:account:)`` reads the file); no credential exists for it.
            throw .credentialMissing
        case .token:
            let token: String?
            do {
                token = try await context.secrets.read(account.secretKey(ClaudeAdapter.SettingKey.planToken))
            } catch {
                throw .credentialMissing
            }
            guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
                throw .credentialMissing
            }
            return (token, nil)
        case .claudeCode:
            guard let descriptor = externalCredential(for: account) else { throw .credentialMissing }
            return (try await externalToken(context: context, descriptor: descriptor), descriptor)
        }
    }

    /// The held login's token while it is valid and consent still stands; else one Keychain read, held when it
    /// carries a valid token.
    /// Concurrent calls for one descriptor share one run, so one Keychain read (one possible prompt) serves them.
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
        if let login = await credentials.login(for: descriptor.id) {
            if await context.secrets.hasConsent(for: descriptor),
                let token = try? ClaudeCodeCredential.accessToken(of: login, now: now())
            {
                return token
            }
            // Expired, or consent revoked: never reuse it.
            await credentials.drop(descriptor.id)
        }
        let current = now()
        if let backoff = await credentials.backoff(for: descriptor.id) {
            guard current >= backoff.until else { throw backoff.error }
            await credentials.clearBackoff(descriptor.id)
        }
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
