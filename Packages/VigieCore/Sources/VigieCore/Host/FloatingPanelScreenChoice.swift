import AppKit
import CoreGraphics
import ModuleKit

/// Which display a floating panel opens on (Notes `open_on`): a pure choice over screen frames, so it is tested
/// without a display. The AppKit reading of the pointer, the screens and the front window is
/// ``FloatingPanelScreen/choose(placement:fallback:)``.
public enum FloatingPanelScreenChoice {
    /// The screen for `placement`.
    ///
    /// - `.mainDisplay`: `fallback`.
    /// - `.pointerScreen`: the screen whose frame holds `mouse` (an edge point counts for the first screen that
    ///   has it); else the screen nearest to `mouse`.
    /// - `.activeWindowScreen`: the screen the `activeWindow` overlaps most; else (no window, or one off every
    ///   screen) `fallback`.
    ///
    /// All frames are in global AppKit coordinates. Without any screen the result is `fallback`.
    public static func choose(
        placement: FloatingPanelPlacement, mouse: CGPoint, screens: [FloatingPanelScreen], activeWindow: CGRect?,
        fallback: FloatingPanelScreen?
    ) -> FloatingPanelScreen? {
        guard !screens.isEmpty else { return fallback }
        switch placement {
        case .mainDisplay:
            return fallback
        case .pointerScreen:
            if let inside = screens.first(where: { $0.frame.contains(mouse) }) { return inside }
            if let onEdge = screens.first(where: { isOnEdge(mouse, of: $0.frame) }) { return onEdge }
            return screens.min { distance(from: mouse, to: $0.frame) < distance(from: mouse, to: $1.frame) }
        case .activeWindowScreen:
            guard let activeWindow else { return fallback }
            let best = screens.max { overlap(activeWindow, $0.frame) < overlap(activeWindow, $1.frame) }
            guard let best, overlap(activeWindow, best.frame) > 0 else { return fallback }
            return best
        }
    }

    private static func isOnEdge(_ point: CGPoint, of frame: CGRect) -> Bool {
        point.x >= frame.minX && point.x <= frame.maxX && point.y >= frame.minY && point.y <= frame.maxY
    }

    private static func distance(from point: CGPoint, to frame: CGRect) -> CGFloat {
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
        let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let shared = a.intersection(b)
        return shared.isNull ? 0 : shared.width * shared.height
    }
}

extension FloatingPanelScreen {
    /// The AppKit glue of ``FloatingPanelScreenChoice``: reads the pointer, `NSScreen.screens` and, for
    /// `.activeWindowScreen`, the front window of the frontmost app (its bounds only, no Screen Recording
    /// permission needed).
    @MainActor
    static func choose(placement: FloatingPanelPlacement, fallback: FloatingPanelScreen?) -> FloatingPanelScreen? {
        let screens = NSScreen.screens.map { FloatingPanelScreen(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        return FloatingPanelScreenChoice.choose(
            placement: placement, mouse: NSEvent.mouseLocation, screens: screens,
            activeWindow: placement == .activeWindowScreen ? frontWindowFrame() : nil, fallback: fallback)
    }

    /// The frame, in AppKit coordinates, of the front on-screen window (layer 0) of the frontmost app other than
    /// Vigie; nil when there is none.
    @MainActor
    private static func frontWindowFrame() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            let primaryHeight = NSScreen.screens.first?.frame.height,
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return nil }
        // The list is ordered front to back.
        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier,
                (window[kCGWindowLayer as String] as? Int) == 0,
                let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.width > 1, rect.height > 1
            else { continue }
            // CoreGraphics: origin top left of the primary display; AppKit: origin bottom left.
            return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
        }
        return nil
    }
}
