import Foundation
import Observation
import VigieUI

/// Which secrets of the shown note are revealed (Story 15.4). Memory only; a reveal never outlives a change of
/// the note's secrets, and is unavailable while Privacy mode is on (UX-DR98).
@MainActor @Observable
public final class SecretRevealState {
    public private(set) var revealed: Set<Int> = []
    @ObservationIgnored private var fingerprints: [Int] = []

    public init() {}

    /// Drops the reveals when the secrets changed (their values, count or order).
    public func update(secrets: [NoteSecret]) {
        let current = secrets.map(\.fingerprint)
        guard current != fingerprints else { return }
        fingerprints = current
        revealed = []
    }

    /// Privacy mode turned on or off: turning it on masks every secret for good, so a reveal made before does
    /// not come back when Privacy mode ends (UX-DR98).
    public func privacyChanged(active: Bool) {
        if active { revealed = [] }
    }

    /// True when `secret` shows its plain value now.
    public func isRevealed(_ secret: NoteSecret, privacyActive: Bool) -> Bool {
        PrivacyReveal.isAvailable(privacyActive: privacyActive) && revealed.contains(secret.id)
    }

    /// Click / `REVEAL`: toggles. Does nothing while Privacy mode is on.
    public func toggle(_ secret: NoteSecret, privacyActive: Bool) {
        guard PrivacyReveal.isAvailable(privacyActive: privacyActive) else { return }
        if revealed.contains(secret.id) {
            revealed.remove(secret.id)
        } else {
            revealed.insert(secret.id)
        }
    }
}
