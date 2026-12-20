import AppKit
import SwiftUI

/// The activity log window (A80), opened from Settings › About › Open log. One window: a second request brings
/// the open one forward (or reopens the closed one with its last frame). ⌘W closes it (``SettingsWindow``).
/// The list reads through ``ActivityPaneModel``, whose store is an actor, so no file is read on the main actor.
@MainActor
public final class LogWindowController {
    /// UserDefaults key `NSWindow` saves the frame under.
    static let frameAutosaveName = "VigieActivityLog"
    static let size = NSSize(width: 560, height: 520)
    static let minSize = NSSize(width: 420, height: 320)

    public let model: ActivityPaneModel
    public private(set) var window: NSWindow?
    private let autosaveName: String?
    /// Brings Vigie forward; only called from `open()`, a user action.
    var activateApp: @MainActor () -> Void = { NSApp.activate(ignoringOtherApps: true) }

    public convenience init(model: ActivityPaneModel) {
        self.init(model: model, autosaveName: Self.frameAutosaveName)
    }

    init(model: ActivityPaneModel, autosaveName: String?) {
        self.model = model
        self.autosaveName = autosaveName
    }

    public var isOpen: Bool { window?.isVisible ?? false }

    /// Opens the window (creating it once), makes it key and refreshes the entries.
    public func open() {
        let window = window ?? makeWindow()
        activateApp()
        window.makeKeyAndOrderFront(nil)
        Task { await model.load() }
    }

    private func makeWindow() -> NSWindow {
        let window = SettingsWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = SettingsText.string("settings.log.window.title")
        window.isReleasedWhenClosed = false
        window.minSize = Self.minSize
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.contentViewController = NSHostingController(rootView: LogWindowView(model: model))
        window.setContentSize(Self.size)
        if let autosaveName, window.setFrameUsingName(autosaveName) {
            // The saved frame wins over the default size.
        } else {
            window.center()
        }
        if let autosaveName { window.setFrameAutosaveName(autosaveName) }
        self.window = window
        return window
    }
}

/// The log window's content: the existing activity list in a grouped form.
struct LogWindowView: View {
    let model: ActivityPaneModel

    var body: some View {
        Form { ActivityPaneView(model: model) }
            .formStyle(.grouped)
    }
}
