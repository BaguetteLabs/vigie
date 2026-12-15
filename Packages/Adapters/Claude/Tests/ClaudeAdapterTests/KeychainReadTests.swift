import AgentKit
import Foundation
import Testing

@testable import ClaudeAdapter

/// How often Claude Code's Keychain item is read when the endpoint keeps rejecting the token (each read can show a
/// password prompt).
@Suite struct KeychainReadTests {
    let clock = PlanClock()
    let cache = ExternalCredentialCache()
    let account = AgentAccount(id: .default, label: "", location: nil)
    var provider: ClaudePlanUsageProvider {
        let clock = clock
        return ClaudePlanUsageProvider(credentialCache: cache, now: { clock.now })
    }

    func fetch(_ secrets: PlanSecrets, _ http: any HTTPClient) async throws -> UsageSnapshot {
        try await provider.fetch(context: planContext(auth: "claude_code", secrets: secrets, http: http))
    }

    func secrets(token: String = "a") -> PlanSecrets {
        PlanSecrets(external: credentialJSON(token: token, expiresAt: planNow + 86400), consent: true)
    }

    // MARK: Rejected token

    @Test func aFreshTokenThatIsRejectedBacksOffWithoutFurtherReads() async {
        let http = ScriptedHTTP([401])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        #expect(await cache.backoff(for: ClaudeCodeCredential.descriptor.id)?.until == planNow + 3600)
        // Twelve refreshes (an hour), expanded-view opens included: no read, no request.
        for _ in 0..<12 {
            clock.advance(299)
            await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1)
        #expect(http.authorizations.count == 1)
    }

    @Test func aHeldTokenThatIsRejectedIsReadOnceMoreThenBacksOff() async throws {
        let http = ScriptedHTTP([200, 401])
        let secrets = secrets(token: "a")
        _ = try await fetch(secrets, http)
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        // Claude Code rotated the token: exactly one re-read, which is rejected too.
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 86400)
        clock.advance(300)
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 2)
        for _ in 0..<12 {
            clock.advance(299)
            await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations == ["Bearer a", "Bearer a", "Bearer b"])
    }

    @Test func theBackOffEndsAfterAnHourWithOneRead() async throws {
        let http = ScriptedHTTP([401, 200])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        clock.advance(3599)
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        clock.advance(1)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 2)
    }

    @Test func aConsentChangeClearsTheRejectionBackOff() async throws {
        let http = ScriptedHTTP([401, 200])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 86400)
        await provider.resetExternalCredential(for: account)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations == ["Bearer a", "Bearer b"])
    }

    @Test func aRelaunchReadsAgain() async throws {
        let http = ScriptedHTTP([401, 200])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        let relaunched = ClaudePlanUsageProvider(credentialCache: ExternalCredentialCache(), now: { planNow })
        _ = try await relaunched.fetch(context: planContext(auth: "claude_code", secrets: secrets, http: http))
        #expect(secrets.externalReads.count == 2)
    }

    @Test func successKeepsTheOneReadPerTokenExpiry() async throws {
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "a", expiresAt: planNow + 1000), consent: true)
        for _ in 0..<3 {
            _ = try await fetch(secrets, http)
            clock.advance(300)
        }
        #expect(secrets.externalReads.count == 1)
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 86400)
        clock.advance(300)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations.last == "Bearer b")
    }

    // MARK: Concurrency

    @Test func concurrentFetchesShareOneKeychainRead() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        secrets.readDelay = .milliseconds(50)
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        let provider = provider
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try await provider.fetch(context: context) }
            }
            try await group.waitForAll()
        }
        #expect(secrets.externalReads.count == 1)
        #expect(http.authorizations.count == 8)
    }

    @Test func concurrentFetchesAfterARejectionStillReadOnce() async throws {
        let http = ScriptedHTTP([401])
        let secrets = secrets()
        secrets.readDelay = .milliseconds(50)
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        let provider = provider
        await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try await provider.fetch(context: context) }
            }
            while (try? await group.next()) != nil {}
        }
        #expect(secrets.externalReads.count == 1)
    }

    @Test func openingTheViewDuringABackOffDoesNotReadTheKeychain() async {
        // The expanded view calls `fetch` like a refresh does.
        let http = ScriptedHTTP([401])
        let secrets = secrets()
        await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        for _ in 0..<5 {
            clock.advance(20)
            await #expect(throws: PlanUsageError.unauthorized) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1 && http.authorizations.count == 1)
    }

    @Test func openingTheViewWithAValidTokenDoesNotReadTheKeychain() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        _ = try await fetch(secrets, http)
        clock.advance(61)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 1)
    }
}
