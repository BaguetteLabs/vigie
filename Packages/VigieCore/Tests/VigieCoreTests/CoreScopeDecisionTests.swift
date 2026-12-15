import Foundation
import ModuleKit
import Testing

@testable import VigieCore

/// Story 16.4 scope audit (docs/decisions/sync-scope-audit.md). Declaring a core setting without recording here
/// whether it is machine-specific (`local`, never synced) or shared (`synced`) fails this test.
@MainActor @Suite struct CoreScopeDecisionTests {
    @Test func everyCoreSettingHasARecordedScope() {
        let actual = CoreSettings.all.map {
            "\($0.path.description):\($0.descriptor.scope == .local ? "local" : "synced")"
        }
        .sorted()
        #expect(
            actual
                == [
                    "appearance.mode:synced",
                    "appearance.presence:synced",
                    "appearance.theme:synced",
                    "closed.max_side_width:synced",
                    "closed.notch_overlap:local",
                    "closed.notch_side_inset:local",
                    "closed.peek:synced",
                    "closed.peek_duration:synced",
                    "closed.slots:synced",
                    "config.folder:local",
                    "display.display:local",
                    "general.close_on_leave:synced",
                    "general.expand_hotkey:synced",
                    "general.hide_in_fullscreen:synced",
                    "general.home_after:synced",
                    "general.hover_delay:synced",
                    "general.launch_at_login:local",
                    "general.open_on_hover:synced",
                    "general.tab_order:synced",
                    "home.cards:synced",
                    "notify.after_focus:synced",
                    "notify.cooldown:synced",
                    "notify.focus_filter_ran:local",
                    "notify.min_severity:synced",
                    "notify.quiet_hours:synced",
                    "onboarding.complete:local",
                    "privacy.auto:local",
                    "privacy.force:local",
                    "sounds.blocked:synced",
                    "sounds.break_reminder:synced",
                    "sounds.calendar_reminder:synced",
                    "sounds.done:synced",
                    "sounds.enabled:synced",
                    "sounds.failed:synced",
                    "sounds.quota_warning:synced",
                    "sounds.timer_end:synced",
                    "sync.icloud:local",
                    "updates.auto_check:synced",
                    "updates.auto_install:synced",
                    "updates.channel:synced",
                    "updates.check_interval:synced",
                    "updates.prices:synced",
                    "virtual_notch.idle:local",
                    "virtual_notch.placement:local",
                    "virtual_notch.position:local",
                    "virtual_notch.style:local",
                    "virtual_notch.width:local",
                ].sorted())
    }

    @Test func recordsKeptOnThisMacAreAlwaysLocal() {
        var schema = ConfigSchema()
        schema.registerIntegration("claude")
        schema.registerConsent("claude.plan")
        schema.registerScriptRecord("modules/a.md")
        schema.registerScriptSource("modules/a.md")
        schema.registerScriptEnabled("modules/a.md")
        let scoped = schema.entries.filter { path, _ in
            ["integrations", "consents", "scripts"].contains(path.segments[0])
        }
        #expect(!scoped.isEmpty)
        #expect(scoped.allSatisfy { $0.value.descriptor.scope == .local })
    }
}
