import Foundation

/// The AD-13 kind-to-sound table: which `[sounds]` key an alert kind plays (Story 10.1, FR98).
///
/// Notifier is the only reader of `[sounds]`. Kinds missing here (`shelf.expiring`, `setup.problem`, pace) never
/// play a sound, whatever their rule's outputs say. The `time.*` and `calendar.reminder` keys default to `"off"`
/// (SPEC §11); Settings › Sounds lists `timer_end` since Story 20.2, `break_reminder` since 20.4 and
/// `calendar_reminder` since 13.4.
public enum SoundTable {
    /// Alert kind → `[sounds]` key.
    public static let keys: [String: String] = [
        "session.blocked": "blocked",
        "session.failed": "failed",
        "session.done": "done",
        "usage.quota_warning": "quota_warning",
        "time.timer_end": "timer_end",
        "time.break_reminder": "break_reminder",
        "calendar.reminder": "calendar_reminder",
    ]

    /// Every sound key, in Settings order.
    public static let allSoundKeys = [
        "blocked", "failed", "done", "quota_warning", "timer_end", "break_reminder", "calendar_reminder",
    ]

    /// The keys Settings › Sounds lists (Story 10.2; `timer_end` Story 20.2, `break_reminder` 20.4,
    /// `calendar_reminder` 13.4): every sound key.
    public static let settingsKeys = allSoundKeys

    /// The `[sounds]` key `kind` plays, or nil when the kind has no sound.
    public static func key(for kind: String) -> String? { keys[kind] }

    /// The sound a key plays when it is switched on without a remembered choice (Settings › Sounds, Notifier).
    /// The three keys that were off by default get distinct macOS system sounds (the sound files stay Apple's: they
    /// are read from the system folder, not shipped).
    public static func defaultValue(for key: String) -> SoundValue {
        switch key {
        case "break_reminder": .system("Glass")
        case "timer_end": .system("Ping")
        case "calendar_reminder": .system("Hero")
        default: .builtIn(naturalBuiltIn(for: key))
        }
    }

    /// The bundled sound a key plays when its chosen sound and its default sound are both unavailable, so a kind
    /// that is switched on always makes a sound.
    public static func naturalBuiltIn(for key: String) -> String {
        switch key {
        case "blocked": "blocked"
        case "failed": "failed"
        case "done", "timer_end": "done"
        default: "warn"
        }
    }
}
