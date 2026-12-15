import Foundation
import ModuleKit
import Testing

@testable import Shelf

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@Suite struct ScopeDecisionTests {
    @Test func everySettingHasARecordedScope() {
        let actual = ShelfModule.staticManifest.settings.map { "\($0.key):\($0.scope == .local ? "local" : "synced")" }
            .sorted()
        #expect(
            actual
                == [
                    "airdrop:synced",
                    "expiry_notification:synced",
                    "image_to_text:synced",
                    "mode:synced",
                    "ttl:synced",
                ].sorted())
    }
}
