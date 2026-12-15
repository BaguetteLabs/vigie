import Foundation
import ModuleKit
import Testing

@testable import AgentKit

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@Suite struct ScopeDecisionTests {
    @Test func everySettingHasARecordedScope() {
        let actual = AgentAccounts.descriptors(perAccount: []).map {
            "\($0.key):\($0.scope == .local ? "local" : "synced")"
        }.sorted()
        #expect(
            actual
                == [
                    "account.*.label:local",
                    "account.*.location:local",
                    "accounts:local",
                ].sorted())
    }
}
