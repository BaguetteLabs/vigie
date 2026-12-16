import AgentKit
import Foundation
import Testing

@testable import ClaudeAdapter

/// `plan_auth = claude_code` combined with the status line bridge (2026-12-16): a fresh capture means no Keychain
/// read and no request; a held token means the endpoint without a read; otherwise nothing reads in the background.
@Suite struct HybridPlanUsageTests {
    static let directory = URL(fileURLWithPath: "/fake/statusline", isDirectory: true)
    let clock = PlanClock()
    let cache = ExternalCredentialCache()
    let main = AgentAccount(id: .default, label: "", location: nil)
    let work = AgentAccount(id: "work", label: "Work", location: .configDirectory("~/.claude-work"))

    /// A capture written `age` seconds before the clock's start, with resets in the future.
    func capture(account: String = "default", age: TimeInterval = 60, percent: Double = 42) -> String {
        let at = Int(planNow.timeIntervalSince1970 - age)
        let reset = Int(planNow.timeIntervalSince1970 + 3 * 3600)
        return StatusLineSourceTests.capture(
            account: account, capturedAt: TimeInterval(at),
            limits: #""five_hour":{"used_percentage":\#(percent),"resets_at":\#(reset)}"#)
    }

    func provider(_ files: [String: String] = [:]) -> ClaudePlanUsageProvider {
        let map = Dictionary(uniqueKeysWithValues: files.map { (Self.directory.path + "/" + $0.key, $0.value) })
        let clock = clock
        return ClaudePlanUsageProvider(
            credentialCache: cache, statusLineDirectory: Self.directory, statusLineReader: MemoryFiles(files: map),
            now: { clock.now })
    }

    func secrets() -> PlanSecrets {
        PlanSecrets(external: credentialJSON(token: "a", expiresAt: planNow + 86400), consent: true)
    }

    @Test func aFreshCaptureMakesNoReadAndNoRequestOverTwelveRefreshes() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        let provider = provider(["default.json": capture(age: 60)])
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        for _ in 0..<12 {
            let snapshot = try await provider.fetch(context: context)
            #expect(!snapshot.isStale && snapshot.windows.first?.used == 42)
            clock.advance(60)
        }
        #expect(secrets.externalReads.isEmpty && http.authorizations.isEmpty)
        // Even a manual refresh does not need the Keychain while the capture is fresh.
        _ = try await provider.fetchNow(context: context)
        #expect(secrets.externalReads.isEmpty && http.authorizations.isEmpty)
    }

    @Test func aFreshCaptureNeedsNoConsent() async throws {
        let secrets = PlanSecrets(consent: false)
        let provider = provider(["default.json": capture()])
        let snapshot = try await provider.fetch(
            context: planContext(auth: "claude_code", secrets: secrets, http: ScriptedHTTP([200])))
        #expect(snapshot.windows.count == 1)
    }

    @Test func aStaleCaptureWithAHeldTokenCallsTheEndpointWithoutReading() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        let provider = provider(["default.json": capture(age: 3600)])
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        _ = try await provider.fetchNow(context: context)  // one read, token held
        #expect(secrets.externalReads.count == 1)
        for _ in 0..<5 {
            clock.advance(300)
            let snapshot = try await provider.fetch(context: context)
            #expect(!snapshot.isStale && snapshot.windows.count == 2)
        }
        #expect(secrets.externalReads.count == 1 && http.authorizations.count == 6)
    }

    @Test func aCaptureThatTurnsStaleFallsBackToTheHeldToken() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        let provider = provider(["default.json": capture(age: 60)])
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        _ = try await provider.fetch(context: context)
        #expect(http.authorizations.isEmpty)
        clock.advance(900)
        // 16 minutes old now, and nothing is held: still no read.
        let stale = try await provider.fetch(context: context)
        #expect(stale.isStale && stale.fetchedAt == planNow - 60)
        #expect(secrets.externalReads.isEmpty && http.authorizations.isEmpty)
    }

    @Test func nothingHeldAndNoCaptureShowsManualRefreshNeededWithoutReads() async {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        let provider = provider()
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        for _ in 0..<12 {
            await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await provider.fetch(context: context) }
            clock.advance(300)
        }
        #expect(secrets.externalReads.isEmpty && http.authorizations.isEmpty)
        #expect(provider.localSourceMissing(context: context, account: main))
        #expect(provider.supportsManualRefresh(context: context, account: main))
    }

    @Test func aStaleCaptureIsReturnedStaleWithItsAgeAndNoRead() async throws {
        let secrets = secrets()
        let provider = provider(["default.json": capture(age: 7200)])
        let context = planContext(auth: "claude_code", secrets: secrets, http: ScriptedHTTP([200]))
        let snapshot = try await provider.fetch(context: context)
        #expect(snapshot.isStale && snapshot.fetchedAt == planNow - 7200)
        #expect(secrets.externalReads.isEmpty)
        #expect(!provider.localSourceMissing(context: context, account: main))
    }

    @Test func freshLocalSnapshotOnlyForAFreshCaptureOnClaudeCode() async throws {
        let secrets = secrets()
        let context = planContext(auth: "claude_code", secrets: secrets, http: ScriptedHTTP([200]))
        let fresh = provider(["default.json": capture(age: 10)])
        #expect(await fresh.freshLocalSnapshot(context: context, account: main)?.windows.count == 1)
        let old = provider(["default.json": capture(age: 5000)])
        #expect(await old.freshLocalSnapshot(context: context, account: main) == nil)
        let tokenContext = planContext(auth: "token", secrets: secrets, http: ScriptedHTTP([200]))
        #expect(await fresh.freshLocalSnapshot(context: tokenContext, account: main) == nil)
        #expect(!fresh.supportsManualRefresh(context: tokenContext, account: main))
        #expect(secrets.externalReads.isEmpty)
    }

    @Test func theConsentFlowReadsOnce() async throws {
        let http = ScriptedHTTP([200])
        let secrets = secrets()
        let provider = provider()
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        await provider.resetExternalCredential(for: main)
        _ = try await provider.fetchNow(context: context)
        #expect(secrets.externalReads.count == 1)
    }

    @Test func capturesAreSeparatedPerAccount() async throws {
        let secrets = secrets()
        let provider = provider(["work.json": capture(account: "work", percent: 77)])
        let values: [String: any SettingValue] = ["account.work.plan_auth": "claude_code", "plan_auth": "claude_code"]
        let context = planContext(secrets: secrets, http: ScriptedHTTP([200]), settings: values)
        let snapshot = try await provider.fetch(context: context, account: work)
        #expect(snapshot.windows.first?.used == 77 && !snapshot.isStale)
        // The default Account has no capture: nothing is shown for it, and nothing read.
        await #expect(throws: PlanUsageError.manualRefreshNeeded) {
            try await provider.fetch(context: context, account: main)
        }
        #expect(secrets.externalReads.isEmpty)
    }
}
