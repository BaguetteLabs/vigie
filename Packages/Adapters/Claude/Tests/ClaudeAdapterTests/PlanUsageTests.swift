import AgentKit
import Foundation
import Testing
import os

@testable import ClaudeAdapter

// MARK: - Fakes

/// Returns one canned response and records each request.
final class CannedHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    let result: Result<(Data, Int), URLError>

    init(_ result: Result<(Data, Int), URLError>) { self.result = result }
    convenience init(fixture: String, status: Int = 200) {
        self.init(.success((PlanFixtures.data(fixture), status)))
    }

    var requests: [URLRequest] { lock.withLock { _requests } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        let (data, status) = try result.get()
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// A secret store with a pasted token and an external item behind a consent flag.
final class PlanSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    var token: String?
    var external: String?
    var consent: Bool
    /// When set, `readExternal` throws `SecretStoreError.failed(status:)` with it.
    var failure: Int32?
    /// When set, `readExternal` waits this long before it answers (to overlap concurrent fetches).
    var readDelay: Duration?
    private var _externalReads: [ExternalCredentialDescriptor] = []
    private var _writes = 0

    init(token: String? = nil, external: String? = nil, consent: Bool = false) {
        self.token = token
        self.external = external
        self.consent = consent
    }

    var externalReads: [ExternalCredentialDescriptor] { lock.withLock { _externalReads } }
    var writes: Int { lock.withLock { _writes } }

    func read(_ key: String) async throws -> String? { key == "plan_token" ? token : nil }
    func write(_ value: String?, for key: String) async throws { lock.withLock { _writes += 1 } }
    func readExternal(_ descriptor: ExternalCredentialDescriptor) async throws -> String {
        lock.withLock { _externalReads.append(descriptor) }
        if let readDelay { try? await Task.sleep(for: readDelay) }
        guard consent else { throw SecretStoreError.consentRequired }
        if let failure { throw SecretStoreError.failed(status: failure) }
        guard let external else { throw SecretStoreError.notFound }
        return external
    }
    func hasConsent(for descriptor: ExternalCredentialDescriptor) async -> Bool { consent }
}

/// Answers each request with the next status of `statuses` (the last one repeats) and the `ok` fixture body.
final class ScriptedHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [Int]
    private var _authorizations: [String?] = []

    init(_ statuses: [Int]) { self.statuses = statuses }

    var authorizations: [String?] { lock.withLock { _authorizations } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let status = lock.withLock {
            _authorizations.append(request.value(forHTTPHeaderField: "Authorization"))
            return statuses.count > 1 ? statuses.removeFirst() : statuses[0]
        }
        let body = PlanFixtures.data(status == 200 ? "ok" : "unauthorized")
        return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// A clock tests move by hand.
final class PlanClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date
    init(_ now: Date = planNow) { _now = now }
    var now: Date { lock.withLock { _now } }
    func advance(_ seconds: TimeInterval) { lock.withLock { _now += seconds } }
}

enum PlanFixtures {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("PlanUsageFixtures", isDirectory: true)

    static func data(_ name: String) -> Data {
        (try? Data(contentsOf: root.appendingPathComponent("\(name).json"))) ?? Data()
    }
}

let planNow = Date(timeIntervalSince1970: 1_793_000_000)

/// No capture files: a provider under test never reads the real status line folder.
let noCaptures = MemoryFiles(files: [:])

extension ClaudePlanUsageProvider {
    /// The default Account, as if the user pressed Refresh (the only fetch that may read the Keychain).
    func fetchNow(context: any AdapterContext) async throws -> UsageSnapshot {
        try await fetch(
            context: context, account: AgentAccount(id: .default, label: "", location: nil), trigger: .user)
    }
}

func planContext(
    auth: String? = nil, secrets: PlanSecrets, http: any HTTPClient, settings: [String: any SettingValue] = [:]
) -> AdapterContextBox {
    AdapterContextBox(
        settings: StaticSettings(
            values: auth.map { ["plan_auth": $0] } ?? settings,
            defaults: DefaultsReadOnlySettings(descriptors: ClaudeAdapter().settings)),
        secrets: secrets, executables: StubResolver(paths: [:]), http: http,
        log: Logger(subsystem: "fr.baguettelabs.vigie.tests", category: "claude"))
}

func credentialJSON(token: String, expiresAt: Date) -> String {
    """
    {"claudeAiOauth":{"accessToken":"\(token)","refreshToken":"r-\(token)",\
    "expiresAt":\(Int(expiresAt.timeIntervalSince1970 * 1000)),"scopes":["user:inference"],"subscriptionType":"max"}}
    """
}

// MARK: - Decode

@Suite struct PlanDecodeTests {
    func iso(_ text: String) -> Date { ClaudePlanUsageClient.parseDate(text)! }

    @Test func okFixtureDecodesBothWindows() throws {
        let windows = try ClaudePlanUsageClient.decode(PlanFixtures.data("ok"))
        #expect(windows.map(\.name) == ["5h", "weekly"])
        #expect(windows[0].used == 37 && windows[0].limit == nil)
        #expect(windows[1].used == 12)
        let reset = try #require(windows[0].resetsAt)
        #expect(abs(reset.timeIntervalSince(iso("2026-11-08T15:00:00Z")) - 0.123456) < 0.0001)
        #expect(windows[1].resetsAt == iso("2026-11-12T08:00:00Z"))
    }

    @Test func windowWithMissingFieldIsSkipped() throws {
        let windows = try ClaudePlanUsageClient.decode(PlanFixtures.data("missing-window"))
        #expect(windows.map(\.name) == ["5h"])
        #expect(windows[0].used == 81.5)
    }

    @Test func extraWindowsAreKeptByKeyAndOtherEntriesIgnored() throws {
        let windows = try ClaudePlanUsageClient.decode(PlanFixtures.data("extra-window"))
        #expect(windows.map(\.name) == ["5h", "weekly", "seven_day_opus", "seven_day_sonnet"])
        #expect(windows[2].resetsAt == nil && windows[2].used == 0)
        #expect(windows[3].used == 22.25)
    }

    @Test(arguments: ["garbage", "no-windows", "unauthorized"])
    func unknownShapesAreAFormatChange(_ fixture: String) {
        #expect(throws: PlanUsageError.formatChanged) { try ClaudePlanUsageClient.decode(PlanFixtures.data(fixture)) }
    }
}

// MARK: - Client

@Suite struct PlanClientTests {
    @Test func requestCarriesTheBearerAndBetaHeaders() async throws {
        let http = CannedHTTP(fixture: "ok")
        let snapshot = try await ClaudePlanUsageClient(http: http).fetch(token: "tok-1", now: planNow)
        #expect(snapshot.fetchedAt == planNow && snapshot.windows.count == 2)
        let request = try #require(http.requests.first)
        #expect(request.url == URL(string: "https://api.anthropic.com/api/oauth/usage"))
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tok-1")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
    }

    @Test func statusMapping() async {
        let cases: [(String, Int, PlanUsageError)] = [
            ("unauthorized", 401, .unauthorized), ("unauthorized", 403, .unauthorized),
            ("server-error", 500, .unavailable(status: 500)), ("server-error", 503, .unavailable(status: 503)),
            ("garbage", 200, .formatChanged),
        ]
        for (fixture, status, expected) in cases {
            let client = ClaudePlanUsageClient(http: CannedHTTP(fixture: fixture, status: status))
            await #expect(throws: expected) { try await client.fetch(token: "t", now: planNow) }
        }
    }

    @Test func transportFailureIsUnavailable() async {
        let client = ClaudePlanUsageClient(http: CannedHTTP(.failure(URLError(.notConnectedToInternet))))
        await #expect(throws: PlanUsageError.unavailable(status: nil)) {
            try await client.fetch(token: "t", now: planNow)
        }
    }
}

// MARK: - Provider

@Suite struct PlanProviderTests {
    let provider = ClaudePlanUsageProvider(statusLineReader: noCaptures, now: { planNow })

    @Test func tokenPathUsesThePastedToken() async throws {
        let http = CannedHTTP(fixture: "ok")
        let secrets = PlanSecrets(token: " pasted-token\n")
        let snapshot = try await provider.fetch(context: planContext(secrets: secrets, http: http))
        #expect(snapshot.windows.map(\.name) == ["5h", "weekly"])
        #expect(http.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer pasted-token")
        #expect(secrets.externalReads.isEmpty && secrets.writes == 0)
    }

    @Test func tokenPathWithoutTokenMakesNoRequest() async {
        let http = CannedHTTP(fixture: "ok")
        await #expect(throws: PlanUsageError.credentialMissing) {
            try await provider.fetch(context: planContext(auth: "token", secrets: PlanSecrets(), http: http))
        }
        #expect(http.requests.isEmpty)
    }

    @Test func claudeCodePathRequiresConsent() async {
        let http = CannedHTTP(fixture: "ok")
        let secrets = PlanSecrets(external: credentialJSON(token: "cc", expiresAt: planNow + 3600), consent: false)
        await #expect(throws: PlanUsageError.consentRequired) {
            try await provider.fetch(context: planContext(auth: "claude_code", secrets: secrets, http: http))
        }
        #expect(http.requests.isEmpty)
    }

    @Test func claudeCodePathReadsTheDescriptorAndUsesTheAccessToken() async throws {
        let token = "sk-ant-oat-\(UUID().uuidString)"
        let http = CannedHTTP(fixture: "ok")
        let secrets = PlanSecrets(external: credentialJSON(token: token, expiresAt: planNow + 3600), consent: true)
        let snapshot = try await provider.fetchNow(
            context: planContext(auth: "claude_code", secrets: secrets, http: http))
        #expect(snapshot.windows.count == 2)
        #expect(secrets.externalReads == [ClaudeCodeCredential.descriptor])
        #expect(secrets.externalReads.first?.service == "Claude Code-credentials")
        #expect(http.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        // Never written back, never renewed (one request, to the usage endpoint only).
        #expect(secrets.writes == 0)
        #expect(http.requests.count == 1 && http.requests[0].url == ClaudePlanUsageClient.endpoint)
    }

    @Test func expiredClaudeCodeLoginIsNeverRenewed() async {
        let http = CannedHTTP(fixture: "ok")
        let secrets = PlanSecrets(external: credentialJSON(token: "old", expiresAt: planNow - 1), consent: true)
        await #expect(throws: PlanUsageError.credentialExpired) {
            try await provider.fetchNow(context: planContext(auth: "claude_code", secrets: secrets, http: http))
        }
        #expect(http.requests.isEmpty && secrets.writes == 0)
    }

    @Test func missingOrMalformedClaudeCodeLogin() async {
        for external in [nil, "not json", #"{"claudeAiOauth":{}}"#] {
            let http = CannedHTTP(fixture: "ok")
            let secrets = PlanSecrets(external: external, consent: true)
            await #expect(throws: PlanUsageError.credentialMissing) {
                try await provider.fetchNow(context: planContext(auth: "claude_code", secrets: secrets, http: http))
            }
            #expect(http.requests.isEmpty)
        }
    }

    @Test func consentTextNamesTheKeychainItem() {
        let descriptor = ClaudeCodeCredential.descriptor
        #expect(descriptor.id == "claude.claude_code_login")
        #expect(descriptor.displayName == "Claude Code" && descriptor.accountHint == nil)
        let text = String(localizedEnglish: descriptor.explanation)
        #expect(!text.hasPrefix("claude.") && text.contains("Claude Code"))
    }
}

// MARK: - Held login (the Keychain is read only on the user's action, 2026-12-16)

@Suite struct PlanHeldLoginTests {
    let clock = PlanClock()
    var provider: ClaudePlanUsageProvider {
        let clock = clock
        return ClaudePlanUsageProvider(credentialCache: cache, statusLineReader: noCaptures, now: { clock.now })
    }
    let cache = ExternalCredentialCache()

    /// A scheduled refresh or a view opening: never the Keychain.
    func fetch(_ secrets: PlanSecrets, _ http: any HTTPClient) async throws -> UsageSnapshot {
        try await provider.fetch(context: planContext(auth: "claude_code", secrets: secrets, http: http))
    }

    /// The user pressed Refresh.
    func fetchNow(_ secrets: PlanSecrets, _ http: any HTTPClient) async throws -> UsageSnapshot {
        try await provider.fetchNow(context: planContext(auth: "claude_code", secrets: secrets, http: http))
    }

    @Test func backgroundFetchesReuseTheHeldLoginWithoutTheKeychain() async throws {
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "held", expiresAt: planNow + 3600), consent: true)
        _ = try await fetchNow(secrets, http)
        clock.advance(300)
        _ = try await fetch(secrets, http)
        clock.advance(300)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 1)
        #expect(http.authorizations == Array(repeating: "Bearer held", count: 3))
        #expect(secrets.writes == 0)
    }

    @Test func theAdapterKeepsTheLoginAcrossUsageProviderCalls() async throws {
        let adapter = ClaudeAdapter(fileReader: noCaptures)
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "t", expiresAt: Date() + 3600), consent: true)
        let context = planContext(auth: "claude_code", secrets: secrets, http: http)
        let account = AgentAccount(id: .default, label: "", location: nil)
        _ = try await #require(adapter.usageProvider).fetch(context: context, account: account, trigger: .user)
        _ = try await #require(adapter.usageProvider).fetch(context: context)
        #expect(secrets.externalReads.count == 1 && http.authorizations.count == 2)
        // Another adapter (another launch) holds nothing: a background fetch does not read, Refresh does.
        await #expect(throws: PlanUsageError.manualRefreshNeeded) {
            _ = try await #require(ClaudeAdapter(fileReader: noCaptures).usageProvider).fetch(context: context)
        }
        #expect(secrets.externalReads.count == 1)
        _ = try await #require(ClaudeAdapter(fileReader: noCaptures).usageProvider).fetch(
            context: context, account: account, trigger: .user)
        #expect(secrets.externalReads.count == 2)
    }

    @Test func anExpiredHeldTokenIsReadAgainOnlyOnRefresh() async throws {
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "old", expiresAt: planNow + 100), consent: true)
        _ = try await fetchNow(secrets, http)
        // Claude Code renewed its login meanwhile; Vigie does not look until the user asks.
        secrets.external = credentialJSON(token: "new", expiresAt: planNow + 7200)
        clock.advance(200)
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations == ["Bearer old", "Bearer new"])
        clock.advance(300)
        _ = try await fetch(secrets, http)
        #expect(secrets.externalReads.count == 2)
    }

    @Test func anExpiredReadIsNotHeldAndBackgroundFetchesKeepReportingItWithoutTheKeychain() async throws {
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "old", expiresAt: planNow - 1), consent: true)
        await #expect(throws: PlanUsageError.credentialExpired) { try await fetchNow(secrets, http) }
        // Several refresh cycles: still expired, the Keychain is not read again.
        for _ in 0..<11 {
            clock.advance(300)
            await #expect(throws: PlanUsageError.credentialExpired) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1 && http.authorizations.isEmpty)
        #expect(await cache.login(for: ClaudeCodeCredential.descriptor.id) == nil)
        // The user presses Refresh during the back-off: one read, Claude Code has renewed its login.
        secrets.external = credentialJSON(token: "new", expiresAt: planNow + 86400)
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2 && http.authorizations == ["Bearer new"])
    }

    @Test(arguments: [-25300, -25299, 0] as [Int32])
    func anotherReadFailureBacksOffForBackgroundFetches(_ status: Int32) async throws {
        let secrets = PlanSecrets(external: credentialJSON(token: "t", expiresAt: planNow + 86400), consent: true)
        secrets.failure = status == 0 ? nil : status
        if status == 0 { secrets.external = nil }
        let http = ScriptedHTTP([200])
        await #expect(throws: PlanUsageError.credentialMissing) { try await fetchNow(secrets, http) }
        for _ in 0..<11 {
            clock.advance(300)
            await #expect(throws: PlanUsageError.credentialMissing) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1)
        secrets.failure = nil
        secrets.external = credentialJSON(token: "t", expiresAt: planNow + 86400)
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2)
    }

    @Test func aMalformedItemBacksOffForBackgroundFetches() async {
        let secrets = PlanSecrets(external: "not json", consent: true)
        let http = ScriptedHTTP([200])
        await #expect(throws: PlanUsageError.credentialMissing) { try await fetchNow(secrets, http) }
        for _ in 0..<3 {
            clock.advance(300)
            await #expect(throws: PlanUsageError.credentialMissing) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1)
    }

    @Test func aRejectedTokenThenAnExpiredReadBacksOff() async throws {
        let http = ScriptedHTTP([200, 401])
        let secrets = PlanSecrets(external: credentialJSON(token: "a", expiresAt: planNow + 7200), consent: true)
        _ = try await fetchNow(secrets, http)
        // The background refresh meets the 401: the token is dropped, nothing is read.
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        // Claude Code rewrote its item, with a token that is already expired.
        secrets.external = credentialJSON(token: "b", expiresAt: planNow - 1)
        await #expect(throws: PlanUsageError.credentialExpired) { try await fetchNow(secrets, http) }
        for _ in 0..<6 {
            clock.advance(300)
            await #expect(throws: PlanUsageError.credentialExpired) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 2)
    }

    @Test func grantingConsentClearsTheExpiredBackOff() async throws {
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "old", expiresAt: planNow - 1), consent: true)
        await #expect(throws: PlanUsageError.credentialExpired) { try await fetchNow(secrets, http) }
        secrets.external = credentialJSON(token: "new", expiresAt: planNow + 3600)
        await provider.resetExternalCredential(for: AgentAccount(id: .default, label: "", location: nil))
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2 && http.authorizations == ["Bearer new"])
    }

    @Test func aRejectedTokenIsDroppedAndOnlyARefreshReadsAgain() async throws {
        let http = ScriptedHTTP([200, 401, 200])
        let secrets = PlanSecrets(external: credentialJSON(token: "a", expiresAt: planNow + 7200), consent: true)
        _ = try await fetchNow(secrets, http)
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        // Not re-read at the next refreshes either, and no request without a token.
        secrets.external = credentialJSON(token: "b", expiresAt: planNow + 7200)
        for _ in 0..<3 {
            clock.advance(300)
            await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1 && http.authorizations.count == 2)
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2)
        #expect(http.authorizations == ["Bearer a", "Bearer a", "Bearer b"])
    }

    @Test func aRevokedConsentIsNeverBypassedByTheHeldLogin() async throws {
        let http = ScriptedHTTP([200])
        let secrets = PlanSecrets(external: credentialJSON(token: "t", expiresAt: planNow + 3600), consent: true)
        _ = try await fetchNow(secrets, http)
        secrets.consent = false
        await #expect(throws: PlanUsageError.consentRequired) { try await fetch(secrets, http) }
        await #expect(throws: PlanUsageError.consentRequired) { try await fetchNow(secrets, http) }
        #expect(http.authorizations.count == 1)
        // Allowed again: the held login was dropped, so a background fetch holds nothing and does not read.
        secrets.consent = true
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2)
    }

    @Test func thePastedTokenIsReadAtEachFetchAndNeverHeld() async throws {
        let http = ScriptedHTTP([401, 200])
        let secrets = PlanSecrets(token: "one", external: credentialJSON(token: "x", expiresAt: planNow + 3600))
        let context = planContext(auth: "token", secrets: secrets, http: http)
        await #expect(throws: PlanUsageError.unauthorized) { try await provider.fetch(context: context) }
        secrets.token = "two"
        _ = try await provider.fetch(context: context)
        #expect(http.authorizations == ["Bearer one", "Bearer two"])
        #expect(secrets.externalReads.isEmpty && secrets.writes == 0)
        #expect(await cache.login(for: ClaudeCodeCredential.descriptor.id) == nil)
    }
}

// MARK: - Refused Keychain prompt

@Suite struct PlanDenialTests {
    let clock = PlanClock()
    let cache = ExternalCredentialCache()
    var provider: ClaudePlanUsageProvider {
        let clock = clock
        return ClaudePlanUsageProvider(credentialCache: cache, statusLineReader: noCaptures, now: { clock.now })
    }

    func fetch(_ secrets: PlanSecrets, _ http: any HTTPClient) async throws -> UsageSnapshot {
        try await provider.fetch(context: planContext(auth: "claude_code", secrets: secrets, http: http))
    }

    func fetchNow(_ secrets: PlanSecrets, _ http: any HTTPClient) async throws -> UsageSnapshot {
        try await provider.fetchNow(context: planContext(auth: "claude_code", secrets: secrets, http: http))
    }

    func denied(_ status: Int32) -> PlanSecrets {
        let secrets = PlanSecrets(external: credentialJSON(token: "t", expiresAt: planNow + 86400), consent: true)
        secrets.failure = status
        return secrets
    }

    @Test(arguments: [-128, -25293, -25308] as [Int32])
    func refusedPromptsAreDenied(_ status: Int32) async {
        let http = ScriptedHTTP([200])
        await #expect(throws: PlanUsageError.credentialDenied) { try await fetchNow(denied(status), http) }
        #expect(http.authorizations.isEmpty)
        #expect(PlanUsageError.credentialDenied.needsSignIn)
    }

    @Test func otherKeychainFailuresStayMissing() async {
        await #expect(throws: PlanUsageError.credentialMissing) {
            try await fetchNow(denied(-25300), ScriptedHTTP([200]))
        }
    }

    @Test func aDenialBacksOffBackgroundFetchesWithoutTheKeychain() async throws {
        let http = ScriptedHTTP([200])
        let secrets = denied(-128)
        await #expect(throws: PlanUsageError.credentialDenied) { try await fetchNow(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        // Every refresh within the hour: denied, Keychain untouched.
        for _ in 0..<11 {
            clock.advance(300)
            await #expect(throws: PlanUsageError.credentialDenied) { try await fetch(secrets, http) }
        }
        #expect(secrets.externalReads.count == 1)
        // An hour after the denial the back-off is over, and still nothing reads in the background.
        clock.advance(300)
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        #expect(secrets.externalReads.count == 1)
        // The user presses Refresh and now allows the prompt.
        secrets.failure = nil
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2 && http.authorizations == ["Bearer t"])
    }

    @Test func aManualRefreshDuringTheBackOffReadsOnceMore() async {
        let secrets = denied(-128)
        await #expect(throws: PlanUsageError.credentialDenied) { try await fetchNow(secrets, ScriptedHTTP([200])) }
        clock.advance(60)
        await #expect(throws: PlanUsageError.credentialDenied) { try await fetchNow(secrets, ScriptedHTTP([200])) }
        #expect(secrets.externalReads.count == 2)
        await #expect(throws: PlanUsageError.credentialDenied) { try await fetch(secrets, ScriptedHTTP([200])) }
        #expect(secrets.externalReads.count == 2)
    }

    @Test func grantingConsentAgainClearsTheBackOff() async throws {
        let secrets = denied(-25293)
        let http = ScriptedHTTP([200])
        await #expect(throws: PlanUsageError.credentialDenied) { try await fetchNow(secrets, http) }
        secrets.failure = nil
        await provider.resetExternalCredential(for: AgentAccount(id: .default, label: "", location: nil))
        await #expect(throws: PlanUsageError.manualRefreshNeeded) { try await fetch(secrets, http) }
        _ = try await fetchNow(secrets, http)
        #expect(secrets.externalReads.count == 2)
        // Through the adapter (the module calls it on a fresh provider): the shared cache is reset.
        #expect(await cache.login(for: ClaudeCodeCredential.descriptor.id) != nil)
        let adapter = ClaudeAdapter(fileReader: noCaptures, credentialCache: cache)
        let fresh = try #require(adapter.usageProvider)
        await fresh.resetExternalCredential(for: AgentAccount(id: .default, label: "", location: nil))
        #expect(await cache.login(for: ClaudeCodeCredential.descriptor.id) == nil)
    }

    @Test func theDenialIsPerAccount() async throws {
        let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        let clock = clock
        let provider = ClaudePlanUsageProvider(
            homeDirectory: home, credentialCache: cache, statusLineReader: noCaptures, now: { clock.now })
        let work = AgentAccount(id: "work", label: "Work", location: .configDirectory("~/.claude-work"))
        let secrets = denied(-128)
        let context = planContext(auth: "claude_code", secrets: secrets, http: ScriptedHTTP([200]))
        await #expect(throws: PlanUsageError.credentialDenied) { try await provider.fetchNow(context: context) }
        #expect(await cache.backoff(for: ClaudeCodeCredential.descriptor.id)?.until == planNow + 3600)
        let workID = try #require(provider.externalCredential(for: work)?.id)
        #expect(await cache.backoff(for: workID) == nil)
    }
}

@Suite struct PlanProviderIdentityTests {
    @Test func nameAndCredential() {
        let provider = ClaudePlanUsageProvider(statusLineReader: noCaptures)
        #expect(String(localizedEnglish: provider.name) == "Claude")
        #expect(provider.externalCredential == ClaudeCodeCredential.descriptor)
    }
}
