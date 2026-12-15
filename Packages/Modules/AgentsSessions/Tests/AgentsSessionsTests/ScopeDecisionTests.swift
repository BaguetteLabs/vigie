import Foundation
import ModuleKit
import Testing

@testable import AgentsSessions

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@Suite struct ScopeDecisionTests {
    @Test func everySettingHasARecordedScope() {
        let actual = AgentsSessionsModule.staticManifest.settings.map {
            "\($0.key):\($0.scope == .local ? "local" : "synced")"
        }.sorted()
        #expect(
            actual
                == [
                    "adapters:local",
                    "ask_alt_cwd:synced",
                    "ask_cwd:synced",
                    "ask_default_agent:synced",
                    "ask_open_in:synced",
                    "done_to_idle:synced",
                    "hold_idle_sleep:local",
                    "ignored_paths:synced",
                    "stale_after:synced",
                    "terminal:local",
                    "warn_before_sleep:synced",
                ].sorted())
    }
}
