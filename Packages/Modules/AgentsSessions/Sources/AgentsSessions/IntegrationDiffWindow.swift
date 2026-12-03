import AppKit
import SwiftUI

/// Opens the whole unified diff of one agent config file in its own resizable window, for a diff too long for
/// the onboarding or Settings window (see ``IntegrationDiffSummary``). A regular titled window in the system
/// appearance like Settings (UX-DR39); text is monospaced and selectable, and it scrolls both ways.
/// One window per file: opening it again brings the open one forward.
@MainActor
final class IntegrationDiffWindowPresenter {
    private var windows: [String: NSWindow] = [:]

    func present(title: String, diff: String, key: String) {
        if let open = windows[key], open.isVisible {
            open.makeKeyAndOrderFront(nil)
            return
        }
        let window = IntegrationDiffWindow(
            contentRect: NSRect(origin: .zero, size: IntegrationMetrics.diffWindowSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.minSize = IntegrationMetrics.diffWindowMinSize
        window.contentView = NSHostingView(rootView: IntegrationDiffWindowContent(title: title, diff: diff))
        window.setContentSize(IntegrationMetrics.diffWindowSize)
        window.center()
        windows[key] = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The confirmation ended (Apply, Cancel): its diff windows go with it.
    func closeAll() {
        for window in windows.values { window.close() }
        windows = [:]
    }
}

/// Vigie is an accessory app without a main menu: Esc and ⌘W close the window here.
final class IntegrationDiffWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return false
    }
}

struct IntegrationDiffWindowContent: View {
    let title: String
    let diff: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: diff)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(IntegrationMetrics.diffWindowPadding)
        }
        .accessibilityLabel(Text(verbatim: title))
    }
}
