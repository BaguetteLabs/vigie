import Foundation
import ModuleKit

extension NotesModule {
    /// `COPY` on a secret: puts the plain value on the clipboard without revealing it (AD-19), cleared after
    /// `clipboard_clear` if the clipboard still holds it. The footer shows the countdown meanwhile. Works in
    /// Privacy mode. The value is never logged.
    public func copySecret(_ secret: NoteSecret) {
        guard let context else { return }
        let delay = clipboardClear
        context.clipboard.copy(secret.value, clearAfter: delay)
        let copy = SecretCopy(fingerprint: secret.fingerprint, startedAt: now(), duration: delay)
        secretCopy = copy
        secretCopyClear?.cancel()
        let sleep = clipboardSleep
        secretCopyClear = Task { @MainActor [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, self?.secretCopy == copy else { return }
            self?.secretCopy = nil
        }
    }
}
