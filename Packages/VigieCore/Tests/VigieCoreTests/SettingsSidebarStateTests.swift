import CoreGraphics
import SwiftUI
import Testing

@testable import VigieCore

@Suite struct SettingsSidebarStateTests {
    @Test func theSidebarStartsVisibleAndToggles() {
        var state = SettingsSidebarState()
        #expect(state.isVisible)
        #expect(state.columnVisibility == .all)
        state.toggle()
        #expect(!state.isVisible)
        #expect(state.columnVisibility == .detailOnly)
        state.toggle()
        #expect(state.isVisible)
    }

    @Test func theColumnVisibilityBindingWritesBack() {
        var state = SettingsSidebarState()
        state.columnVisibility = .detailOnly
        #expect(!state.isVisible)
        state.columnVisibility = .all
        #expect(state.isVisible)
        state.columnVisibility = .automatic
        #expect(state.isVisible)
    }
}
