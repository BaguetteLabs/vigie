import Foundation

/// A secret just copied: drives the chip's `COPIED` frame and the footer's `COPIED · CLEARS IN 30S` (Story 15.4).
public struct SecretCopy: Hashable, Sendable {
    let fingerprint: Int
    let startedAt: Date
    /// The `clipboard_clear` delay.
    public let duration: Duration

    /// Seconds left before the clipboard is cleared, never below zero.
    public func remaining(at now: Date) -> TimeInterval {
        max(0, duration.seconds - now.timeIntervalSince(startedAt))
    }

    /// Share of the delay left, 1 → 0 (the draining line).
    public func fraction(at now: Date) -> Double {
        let total = duration.seconds
        return total > 0 ? min(1, remaining(at: now) / total) : 0
    }

    public func isCopy(of secret: NoteSecret) -> Bool { secret.fingerprint == fingerprint }
}

extension Duration {
    var seconds: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
