import AgentKit
import Foundation
import Testing

@testable import ClaudeAdapter

/// How often Claude Code's Keychain item is read (each read can show a password prompt): only when the user asks
/// (a manual Refresh, or consent just granted), never in a background refresh (2026-12-16).
@Suite struct KeychainReadTests {
    let clock = PlanClock()
    let cache = ExternalCredentialCache()
    let account = AgentAccount(id: .default, label: "", location: nil)
    var provider: ClaudePlanUsageProvider {
        let clock = clock
        return ClaudePlanUsageProvider(credentialCache: cache, statusLineReader: noCaptures, now: { clock.now })
    }

    /// A scheduled refresh or a view opening.
    func fetch(_ secrets: PlanSecrets, _ http: any HTTPClient) async throws -> UsageSnapshot {
        try await provider.fetch(context: planContext(auth: "claude_code", secrets: secrets, http: http))
    }

    /// The user pressed Refresh.
    func refresh(_ secrets: PlanSecrets, _ http: any HTTPClient) async throws -> UsageSnapshot {
        try await provider.fetchNow(context: planContext(auth: "claude_code", secrets: secrets, http: http))
    }

    func secrets(token: String = "a") -> PlanSecrets {
        PlanSecrets(external: credentialJSON(token: token, expiresAt: planNow + 86400), consent: true)
    }

    // MARK: Nothing held: no background read

    @Test func nothingHeldReadsNothingInTheBackgroundAcrossLaunchRefreshViewOpenAnd401() async {
        let http = ScriptedHTTP([401])
        let secrets = secrets()
        // Launch, twelve scheduled refreshes (an hour), expanded-view opens: every one is a background fetch.
        for _ in 0..<13 {
            await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
            clock.advance(299)
        }
        #expect(secrets.externalReads.isEmpty && http.authorizations.isEmpty)
    }

    @Test func aRejectionInTheBackgroundDropsTheTokenWithoutReading() async throws {
        let http = ScriptedHTTP([200, 401])
        let secrets = secrets()
        _ = try await refresh(secrets, http)
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        for _ in 0..<12 {
            clock.advance(299)
            await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1)
        #expect(http.authorizations == ["Bearer a", "Bearer a"])
    }

    // MARK: Manual refresh

    @Test func aManualRefreshReadsExactlyOnceHoldsTheTokenAndCallsTheEndpoint() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        let snapshot = try await refresh(secrets, http)
        #expect(snapshot.windows.count == 2 && !snapshot.isStale)
        #expect(secrets.externalReads.count == 1 && http.authorizations == ["Bearer a"])
        #expect(await cache.login(for: ClaudeCodeCredential.descriptor.id)?.accessToken == "a")
        // Background refreshes now reuse it: still one read.
        clock.advance(300)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 1 && http.authorizations.count == 2)
    }

    @Test func aFreshTokenThatIsRejectedBacksOffBackgroundFetchesWithoutFurtherReads() async {
        let http = ScriptedHTTP([401])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await refresh(secrets, http) }
        #expect(await cache.backoff(for: ClaudeCodeCredential.descriptor.id)?.until == planNow + 3600)
        // Twelve refreshes (an hour), expanded-view opens included: no read, no request.
        for _ in 0..<12 {
            clock.advance(299)
            await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1)
        #expect(http.authorizations.count == 1)
    }

    @Test func aManualRefreshDuringTheRejectionBackOffReadsOnce() async throws {
        let http = ScriptedHTTP([401, 200])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await refresh(secrets, http) }
        clock.advance(600)
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 86400)
        _ = try await refresh(secrets, http)
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations == ["Bearer a", "Bearer b"])
        // The back-off is gone: background refreshes use the new token.
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 2 && http.authorizations.last == "Bearer b")
    }

    @Test func aManualRefreshWithAHeldRejectedTokenReadsOnceMoreThenBacksOff() async throws {
        let http = ScriptedHTTP([200, 401])
        let secrets = secrets(token: "a")
        _ = try await refresh(secrets, http)
        // Claude Code rotated the token. The next manual refresh: 401 for "a", one read, "b" is rejected too.
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 86400)
        await #expect(throws: PlanUsageError.unauthorized) { try await refresh(secrets, http) }
        #expect(secrets.externalReads.count == 2)
        for _ in 0..<12 {
            clock.advance(299)
            await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations == ["Bearer a", "Bearer a", "Bearer b"])
    }

    @Test func aConsentChangeClearsTheRejectionBackOff() async throws {
        let http = ScriptedHTTP([401, 200])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await refresh(secrets, http) }
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 86400)
        await provider.resetExternalCredential(for: account)
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        _ = try await refresh(secrets, http)
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations == ["Bearer a", "Bearer b"])
    }

    @Test func aRelaunchHoldsNothingAndReadsOnlyOnRefresh() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        _ = try await refresh(secrets, http)
        let relaunched = ClaudePlanUsageProvider(
            credentialCache: ExternalCredentialCache(), statusLineReader: noCaptures, now: { planNow })
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await relaunched.fetch(context: context) }
        #expect(secrets.externalReads.count == 1)
        _ = try await relaunched.fetchNow(context: context)
        #expect(secrets.externalReads.count == 2)
    }

    @Test func aTokenExpiryReadsOnlyOnRefresh() async throws {
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "a", expiresAt: planNow + 1000), consent: true)
        _ = try await refresh(secrets, http)
        for _ in 0..<3 {
            clock.advance(300)
            _ = try await fetch(secrets, http)
        }
        #expect(secrets.externalReads.count == 1)
        // The token expires at +1000: from there on the background fetches have nothing to call the endpoint with.
        clock.advance(300)
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 86400)
        _ = try await refresh(secrets, http)
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations.last == "Bearer b")
    }

    // MARK: Concurrency

    @Test func concurrentManualRefreshesShareOneKeychainRead() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        secrets.readDelay = .milliseconds(50)
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        let provider = provider
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try await provider.fetchNow(context: context) }
            }
            try await group.waitForAll()
        }
        #expect(secrets.externalReads.count == 1)
        #expect(http.authorizations.count == 8)
    }

    @Test func concurrentManualRefreshesAfterARejectionStillReadOnce() async {
        let http = ScriptedHTTP([401])
        let secrets = secrets()
        secrets.readDelay = .milliseconds(50)
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        let provider = provider
        await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try await provider.fetchNow(context: context) }
            }
            while (try? await group.next()) != nil {}
        }
        #expect(secrets.externalReads.count == 1)
    }

    @Test func openingTheViewDuringABackOffDoesNotReadTheKeychain() async {
        // The expanded view calls `fetch` like a refresh does.
        let http = ScriptedHTTP([401])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await refresh(secrets, http) }
        for _ in 0..<5 {
            clock.advance(20)
            await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1 && http.authorizations.count == 1)
    }

    @Test func openingTheViewWithAValidTokenDoesNotReadTheKeychain() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        _ = try await refresh(secrets, http)
        clock.advance(61)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 1)
    }
}
