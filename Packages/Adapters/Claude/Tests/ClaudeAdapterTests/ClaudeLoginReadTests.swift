import Foundation
import Testing

@testable import ClaudeAdapter

@Suite struct ClaudeLoginReadTests {
    @Test func lineNamesReasonOutcomeAndBackoff() {
        #expect(
            ClaudeLoginRead.line(reason: .launch, outcome: .held, backoff: false)
                == "claude login read: reason=launch outcome=held backoff=none")
        #expect(
            ClaudeLoginRead.line(reason: .afterRejection, outcome: .expired, backoff: true)
                == "claude login read: reason=after 401 outcome=expired backoff=set")
        #expect(
            ClaudeLoginRead.line(reason: .consentGranted, outcome: .error(-25300), backoff: true).contains(
                "outcome=error(-25300)"))
        #expect(ClaudeLoginRead.line(reason: .refresh, outcome: .denied(-128), backoff: true).contains("denied(-128)"))
    }

    @Test func lineContainsNoSecretOrAccount() {
        let secret = "sk-ant-oat01-SECRETVALUE"
        let outcomes: [ClaudeLoginRead.Outcome] = [
            .held, .expired, .denied(-128), .missing, .error(-25300), .error(nil), .malformed,
        ]
        for reason in [ClaudeLoginRead.Reason.launch, .refresh, .afterRejection, .consentGranted] {
            for outcome in outcomes {
                let line = ClaudeLoginRead.line(reason: reason, outcome: outcome, backoff: true)
                #expect(!line.contains(secret) && !line.contains("Claude Code-credentials"))
                #expect(line.hasPrefix("claude login read:"))
            }
        }
    }

    @Test func theCacheNamesTheReadReason() async {
        let cache = ExternalCredentialCache()
        #expect(await cache.takeReadReason("x") == .launch)
        #expect(await cache.takeReadReason("x") == .refresh)
        await cache.drop("x", reason: .afterRejection)
        #expect(await cache.takeReadReason("x") == .afterRejection)
        await cache.reset("x")
        #expect(await cache.takeReadReason("x") == .consentGranted)
        #expect(await cache.takeReadReason("x") == .refresh)
    }
}
