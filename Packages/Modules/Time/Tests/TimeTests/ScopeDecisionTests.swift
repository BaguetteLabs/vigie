import Foundation
import ModuleKit
import Testing

@testable import Time

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@Suite struct ScopeDecisionTests {
    @Test func everySettingHasARecordedScope() {
        let actual = TimeModule.staticManifest.settings.map { "\($0.key):\($0.scope == .local ? "local" : "synced")" }
            .sorted()
        #expect(
            actual
                == [
                    "breaks.away_after:synced",
                    "breaks.enabled:synced",
                    "breaks.length:synced",
                    "breaks.style:synced",
                    "breaks.work:synced",
                    "closed_notch:synced",
                    "hotkey:synced",
                    "pomodoro.long_break:synced",
                    "pomodoro.long_every:synced",
                    "pomodoro.short_break:synced",
                    "pomodoro.work:synced",
                    "presets:synced",
                    "priority:synced",
                ].sorted())
    }
}
