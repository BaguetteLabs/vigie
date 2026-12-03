import AppKit
import SwiftUI

/// Measures the natural width of a wing entry (thin AppKit glue for ``WingFit``): the view is hosted off
/// screen with the same theme and privacy environment the island gives it, at its ideal size.
@MainActor
public enum WingMeasure {
    public static func width(of view: AnyView, theme: Theme, privacyActive: Bool) -> CGFloat {
        let host = NSHostingView(
            rootView: view.fixedSize().privacyActive(privacyActive).vigieTheme(theme))
        return ceil(host.fittingSize.width)
    }

    /// Width of the `+X` text for `count`, in the lane's overflow style.
    public static func overflowWidth(_ count: Int, theme: Theme) -> CGFloat {
        guard let text = WingLane.overflowText(count) else { return 0 }
        return width(of: AnyView(WingLane.overflowLabel(text)), theme: theme, privacyActive: false)
    }
}
