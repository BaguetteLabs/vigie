import SwiftUI

/// The Settings sidebar's shown / hidden state, kept in the controller. The Settings content is a plain
/// sidebar + detail layout (not a `NavigationSplitView`), so SwiftUI creates no sidebar toolbar item and the one
/// toggle button (``SettingsSidebarToggleButton``) sits at a fixed place of the window, whatever this state.
struct SettingsSidebarState: Equatable {
    var isVisible = true

    mutating func toggle() { isVisible.toggle() }

    /// The animation of a show or hide: none while macOS Reduce motion is on.
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth
    }
}

/// The titlebar button that shows or hides the sidebar. It is drawn by the Settings content in the titlebar band
/// (the window uses a full-size content view and a transparent titlebar), right of the traffic lights, in both
/// states.
struct SettingsSidebarToggleButton: View {
    let controller: SettingsController

    var body: some View {
        Button {
            controller.toggleSidebar()
        } label: {
            Image(systemName: "sidebar.left")
        }
        .buttonStyle(.borderless)
        .keyboardShortcut("s", modifiers: [.command, .control])
        .help(Text(SettingsText.resource("settings.sidebar.toggle")))
        .accessibilityLabel(Text(SettingsText.resource("settings.sidebar.toggle")))
    }
}
