import Foundation
import ModuleKit
import Testing

@testable import Notes

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@Suite struct ScopeDecisionTests {
    @Test func everySettingHasARecordedScope() {
        let actual = NotesModule.staticManifest.settings.map { "\($0.key):\($0.scope == .local ? "local" : "synced")" }
            .sorted()
        #expect(
            actual
                == [
                    "clipboard_clear:synced",
                    "folder:local",
                    "hotkey:synced",
                    "live_preview:synced",
                    "open_on:synced",
                ].sorted())
    }
}
