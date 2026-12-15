import Foundation
import ModuleKit
import Testing

@testable import AgentsUsage

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@Suite struct ScopeDecisionTests {
    @Test func everySettingHasARecordedScope() {
        let actual = AgentsUsageModule.staticManifest.settings.map {
            "\($0.key):\($0.scope == .local ? "local" : "synced")"
        }.sorted()
        #expect(
            actual
                == [
                    "order:synced",
                    "pace:synced",
                    "pace_tolerance:synced",
                    "priority:synced",
                    "providers.claude.priority:synced",
                    "providers.claude.warn_threshold:synced",
                    "rings:synced",
                    "warn_action:synced",
                    "warn_threshold:synced",
                ].sorted())
    }
}
