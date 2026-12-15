import AgentKit
import Foundation
import ModuleKit
import Testing

@testable import ClaudeAdapter

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@Suite struct ScopeDecisionTests {
    @Test func everySettingHasARecordedScope() {
        let actual = ClaudeAdapter(homeDirectory: URL(fileURLWithPath: "/tmp")).settings.map {
            "\($0.key):\($0.scope == .local ? "local" : "synced")"
        }.sorted()
        #expect(
            actual
                == [
                    "account.*.label:local",
                    "account.*.location:local",
                    "account.*.plan_auth:local",
                    "account.*.usage_providers:local",
                    "accounts:local",
                    "executable:local",
                    "hooks_scope:synced",
                    "plan_auth:local",
                    "plan_token:local",
                    "usage_providers:synced",
                ].sorted())
    }
}
