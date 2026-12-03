import AppKit
import SwiftUI

/// Keyboard focus for the panel's editor (Story 15.3 follow-up): the panel is a non-activating window that
/// becomes key a moment after its content appears, so SwiftUI's `@FocusState` set in `onAppear` can run too
/// early. This anchor waits for its window to be key, then makes the editor's text view the first responder.
/// It does it once per focus request (``NotesPanelSession/focusRequests``) and never steals focus later.
struct EditorFocusRequest: NSViewRepresentable {
    /// The session's focus request counter; a new value asks again.
    let token: Int

    func makeNSView(context: Context) -> EditorFocusAnchor {
        EditorFocusAnchor()
    }

    func updateNSView(_ view: EditorFocusAnchor, context: Context) {
        view.request(token)
    }
}

@MainActor
final class EditorFocusAnchor: NSView {
    private var served = 0
    private var requested = 0
    private var keyObserver: (any NSObjectProtocol)?

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func request(_ token: Int) {
        requested = token
        serveWhenKey()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        serveWhenKey()
    }

    isolated deinit {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
    }

    /// Focuses now when the window is key, otherwise at its next `didBecomeKey`.
    private func serveWhenKey() {
        guard served < requested, let window else { return }
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        if window.isKeyWindow {
            serve(attempts: 5)
        } else {
            keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.serveWhenKey() }
            }
        }
    }

    /// The text view may not exist yet when the window turns key (SwiftUI builds it lazily): tries again on the
    /// next run loop turns.
    private func serve(attempts: Int) {
        guard served < requested, let window else { return }
        if EditorFocus.focus(in: window) {
            served = requested
            return
        }
        guard attempts > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.serve(attempts: attempts - 1) }
        }
    }
}

/// Finding the editor and giving it first responder.
enum EditorFocus {
    /// The first editable text view under `view`, depth first.
    @MainActor
    static func editor(in view: NSView) -> NSTextView? {
        // A field editor belongs to a text field (the Notes tab search), not to the note editor.
        if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
        for subview in view.subviews {
            if let found = editor(in: subview) { return found }
        }
        return nil
    }

    /// Makes the editor of `window` its first responder. False when there is none (yet).
    @MainActor @discardableResult
    static func focus(in window: NSWindow) -> Bool {
        guard let content = window.contentView, let text = editor(in: content) else { return false }
        return window.firstResponder === text || window.makeFirstResponder(text)
    }
}
