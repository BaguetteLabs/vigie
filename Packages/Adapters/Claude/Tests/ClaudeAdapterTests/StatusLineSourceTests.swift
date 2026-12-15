import AgentKit
import Foundation
import Testing

@testable import ClaudeAdapter

/// `plan_auth = statusline`: plan windows from the capture file `vigie statusline` writes. Fake files, injected
/// clock; no Keychain, no network, no consent.
@Suite struct StatusLineSourceTests {
    static let directory = URL(fileURLWithPath: "/fake/statusline", isDirectory: true)
    static let now = Date(timeIntervalSince1970: 1_765_800_000)
    let work = AgentAccount(id: "work", label: "Work", location: .configDirectory("/w"))
    let main = AgentAccount(id: .default, label: "", location: nil)

    static func capture(
        account: String = "default", capturedAt: TimeInterval = 1_765_799_900,
        limits: String =
            #""five_hour":{"used_percentage":42.5,"resets_at":1765810000},"seven_day":{"used_percentage":10,"resets_at":1766300000}"#,
        version: Int = 1
    ) -> String {
        #"{"version":\#(version),"account":"\#(account)","captured_at":\#(Int(capturedAt)),"rate_limits":{\#(limits)}}"#
    }

    func provider(_ files: [String: String], at now: Date = Self.now) -> ClaudePlanUsageProvider {
        let map = Dictionary(uniqueKeysWithValues: files.map { (Self.directory.path + "/" + $0.key, $0.value) })
        return ClaudePlanUsageProvider(
            statusLineDirectory: Self.directory, statusLineReader: MemoryFiles(files: map), now: { now })
    }

    func context(_ settings: [String: any SettingValue] = ["plan_auth": "statusline"]) -> AdapterContextBox {
        makeContext(settings: settings)
    }

    @Test func parsesBothWindowsWithEpochSeconds() async throws {
        let snapshot = try await provider(["default.json": Self.capture()]).fetch(context: context(), account: main)
        #expect(snapshot.windows.map(\.name) == ["5h", "weekly"])
        #expect(snapshot.windows[0].used == 42.5)
        #expect(snapshot.windows[0].limit == nil)
        #expect(snapshot.windows[0].resetsAt == Date(timeIntervalSince1970: 1_765_810_000))
        #expect(snapshot.windows[1].used == 10)
        #expect(snapshot.windows[1].resetsAt == Date(timeIntervalSince1970: 1_766_300_000))
        #expect(snapshot.fetchedAt == Date(timeIntervalSince1970: 1_765_799_900))
        #expect(!snapshot.isStale)
    }

    @Test func aPassedResetDropsTheWindowInsteadOfShowingTheOldPercent() async throws {
        let later = Date(timeIntervalSince1970: 1_765_810_001)
        let snapshot = try await provider(["default.json": Self.capture()], at: later).fetch(
            context: context(), account: main)
        #expect(snapshot.windows.map(\.name) == ["weekly"])
        #expect(snapshot.isStale)  // 10 000 s old
    }

    @Test func everyWindowRolledOverIsEmptyAndStale() async throws {
        let later = Date(timeIntervalSince1970: 1_766_300_001)
        let snapshot = try await provider(["default.json": Self.capture()], at: later).fetch(
            context: context(), account: main)
        #expect(snapshot.windows.isEmpty)
        #expect(snapshot.isStale)
        #expect(snapshot.fetchedAt == Date(timeIntervalSince1970: 1_765_799_900))
    }

    @Test func aValueOlderThanFifteenMinutesIsStaleWithItsAge() async throws {
        let captured = Self.now.addingTimeInterval(-901).timeIntervalSince1970
        let snapshot = try await provider(["default.json": Self.capture(capturedAt: captured)]).fetch(
            context: context(), account: main)
        #expect(snapshot.isStale)
        #expect(snapshot.fetchedAt == Date(timeIntervalSince1970: captured))
        #expect(snapshot.windows.count == 2)
        let edge = Self.now.addingTimeInterval(-900).timeIntervalSince1970
        let fresh = try await provider(["default.json": Self.capture(capturedAt: edge)]).fetch(
            context: context(), account: main)
        #expect(!fresh.isStale)
    }

    @Test func aCaptureFromTheFutureCountsAsNow() async throws {
        let snapshot = try await provider([
            "default.json": Self.capture(capturedAt: Self.now.timeIntervalSince1970 + 5000)
        ])
        .fetch(context: context(), account: main)
        #expect(snapshot.fetchedAt == Self.now)
        #expect(!snapshot.isStale)
    }

    @Test func aMissingFileIsNoDataNotAnError() async {
        await #expect(throws: PlanUsageError.noData) {
            try await provider([:]).fetch(context: context(), account: main)
        }
        #expect(!PlanUsageError.noData.needsSignIn)
    }

    @Test func malformedFilesAreIgnored() async {
        for text in [
            "", "not json", "[]", "{}", #"{"version":1}"#, Self.capture(version: 2),
            #"{"version":1,"account":"default","captured_at":"x","rate_limits":{}}"#,
        ] {
            await #expect(throws: PlanUsageError.noData) {
                try await provider(["default.json": text]).fetch(context: context(), account: main)
            }
        }
    }

    @Test func badWindowEntriesAreSkipped() async throws {
        let limits = #""five_hour":{"used_percentage":-1,"resets_at":1765810000},"seven_day":{"resets_at":1766300000}"#
        let snapshot = try await provider(["default.json": Self.capture(limits: limits)]).fetch(
            context: context(), account: main)
        #expect(snapshot.windows.isEmpty)
    }

    @Test func aWindowWithoutResetTimeKeepsItsPercent() async throws {
        let limits = #""five_hour":{"used_percentage":5}"#
        let snapshot = try await provider(["default.json": Self.capture(limits: limits)]).fetch(
            context: context(), account: main)
        #expect(snapshot.windows == [UsageWindow(name: "5h", used: 5, limit: nil, resetsAt: nil)])
    }

    @Test func accountsAreSeparate() async throws {
        let files = [
            "default.json": Self.capture(limits: #""five_hour":{"used_percentage":1,"resets_at":1765810000}"#),
            "work.json": Self.capture(
                account: "work", limits: #""five_hour":{"used_percentage":99,"resets_at":1765810000}"#),
        ]
        let provider = provider(files)
        let settings: [String: any SettingValue] = ["plan_auth": "statusline", "account.work.plan_auth": "statusline"]
        let first = try await provider.fetch(context: context(settings), account: main)
        let second = try await provider.fetch(context: context(settings), account: work)
        #expect(first.windows.map(\.used) == [1])
        #expect(second.windows.map(\.used) == [99])
        // An Account without a file has no data, whatever the others hold.
        let other = AgentAccount(id: "other", label: "", location: .configDirectory("/o"))
        await #expect(throws: PlanUsageError.noData) {
            try await provider.fetch(
                context: context(["account.other.plan_auth": "statusline"]), account: other)
        }
    }

    @Test func eachAccountHasItsOwnPlanAuth() async throws {
        let provider = provider(["work.json": Self.capture(account: "work")])
        // `work` uses statusline; the default Account stays on token (no token pasted: credentialMissing).
        let settings: [String: any SettingValue] = ["account.work.plan_auth": "statusline"]
        #expect(provider.usesLocalSource(context: context(settings), account: work))
        #expect(!provider.usesLocalSource(context: context(settings), account: main))
        _ = try await provider.fetch(context: context(settings), account: work)
    }

    @Test func itNeverTouchesTheKeychainOrTheNetwork() async throws {
        let secrets = PlanSecrets(
            token: "t", external: credentialJSON(token: "x", expiresAt: planNow + 1000), consent: true)
        let http = ScriptedHTTP([200])
        let context = AdapterContextBox(
            settings: StaticSettings(
                values: ["plan_auth": "statusline"],
                defaults: DefaultsReadOnlySettings(descriptors: ClaudeAdapter().settings)),
            secrets: secrets, executables: StubResolver(paths: [:]), http: http,
            log: .init(subsystem: "fr.baguettelabs.vigie.tests", category: "claude"))
        _ = try await provider(["default.json": Self.capture()]).fetch(context: context, account: main)
        await #expect(throws: PlanUsageError.noData) {
            try await provider([:]).fetch(context: context, account: main)
        }
        #expect(secrets.externalReads.isEmpty)
        #expect(secrets.writes == 0)
        #expect(http.authorizations.isEmpty)
    }

    @Test func statusLineIsAnAdditionalPlanAuthAndTheDefaultStays() throws {
        #expect(ClaudeAdapter.PlanAuth.allCases.map(\.rawValue) == ["token", "claude_code", "statusline"])
        let descriptor = try #require(ClaudeAdapter().settings.first { $0.key == "plan_auth" })
        guard case .enumeration(let options, let defaultValue) = descriptor.kind else {
            Issue.record("plan_auth is not an enumeration")
            return
        }
        #expect(options.contains("statusline"))
        #expect(defaultValue == "token")
    }
}
