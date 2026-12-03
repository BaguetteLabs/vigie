import SwiftUI

/// The Settings sidebar's shown / hidden state, kept in the controller so the toggle button can live in a fixed
/// place of the window (a leading titlebar accessory, see `SettingsController.makeWindow`) instead of in a
/// toolbar item that SwiftUI moves with the sidebar column.
struct SettingsSidebarState: Equatable {
    var isVisible = true

    mutating func toggle() { isVisible.toggle() }

    /// The `NavigationSplitView` column visibility for this state.
    var columnVisibility: NavigationSplitViewVisibility {
        get { isVisible ? .all : .detailOnly }
        set { isVisible = newValue != .detailOnly }
    }
}

/// The titlebar button that shows or hides the sidebar. It sits right of the traffic lights, whatever the sidebar
/// state.
struct SettingsSidebarToggleButton: View {
    let controller: SettingsController

    var body: some View {
        Button {
            controller.toggleSidebar()
        } label: {
            Image(systemName: "sidebar.left")
        }
        .buttonStyle(.borderless)
        .help(Text(SettingsText.resource("settings.sidebar.toggle")))
        .accessibilityLabel(Text(SettingsText.resource("settings.sidebar.toggle")))
        .padding(.horizontal, 6)
    }
}
