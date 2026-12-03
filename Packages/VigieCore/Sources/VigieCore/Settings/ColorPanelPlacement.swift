import AppKit
import CoreGraphics

/// Where the shared color panel opens: next to the Settings window, on its screen, fully visible. A pure function
/// over frames (global AppKit coordinates), tested without a display.
enum ColorPanelPlacement {
    /// Gap between the window and the panel.
    static let gap: CGFloat = 12

    /// The panel's origin: right of `window` (else left of it when the right side is too narrow), top aligned with
    /// the window, then clamped so the whole panel lies inside `visibleFrame`.
    static func origin(window: CGRect, panelSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        var x = window.maxX + gap
        if x + panelSize.width > visibleFrame.maxX {
            let left = window.minX - gap - panelSize.width
            x = left >= visibleFrame.minX ? left : x
        }
        var y = window.maxY - panelSize.height
        x = min(x, visibleFrame.maxX - panelSize.width)
        x = max(x, visibleFrame.minX)
        y = min(y, visibleFrame.maxY - panelSize.height)
        y = max(y, visibleFrame.minY)
        return CGPoint(x: x, y: y)
    }
}

/// Moves the shared `NSColorPanel` next to the Settings window each time it appears off that window's screen, so
/// the first `ColorPicker` click opens it where the user is looking. A panel already on the screen stays put, so a
/// position the user chose there is kept.
@MainActor
final class ColorPanelPlacer {
    private weak var window: NSWindow?
    private var observation: NSKeyValueObservation?

    init(window: NSWindow, panel: NSColorPanel = .shared) {
        self.window = window
        observation = panel.observe(\.isVisible, options: [.new]) { [weak self] panel, change in
            guard change.newValue == true else { return }
            MainActor.assumeIsolated { self?.place(panel) }
        }
    }

    private func place(_ panel: NSColorPanel) {
        guard let window, window.isVisible else { return }
        let screens = NSScreen.screens.map { FloatingPanelScreen(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        func screen(of frame: CGRect) -> FloatingPanelScreen? {
            FloatingPanelScreenChoice.choose(
                placement: .activeWindowScreen, mouse: .zero, screens: screens, activeWindow: frame, fallback: nil)
        }
        guard let target = screen(of: window.frame), screen(of: panel.frame) != target else { return }
        panel.setFrameOrigin(
            ColorPanelPlacement.origin(
                window: window.frame, panelSize: panel.frame.size, visibleFrame: target.visibleFrame))
    }
}
