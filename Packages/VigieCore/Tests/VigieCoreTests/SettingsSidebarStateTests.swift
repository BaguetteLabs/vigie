import CoreGraphics
import SwiftUI
import Testing

@testable import VigieCore

@Suite struct SettingsSidebarStateTests {
    @Test func theSidebarStartsVisibleAndToggles() {
        var state = SettingsSidebarState()
        #expect(state.isVisible)
        state.toggle()
        #expect(!state.isVisible)
        state.toggle()
        #expect(state.isVisible)
    }

    @Test func reduceMotionTurnsTheAnimationOff() {
        #expect(SettingsSidebarState.animation(reduceMotion: true) == nil)
        #expect(SettingsSidebarState.animation(reduceMotion: false) != nil)
    }

    @Test func theTitlebarHeightIsWhatTheFrameHasAboveTheContentLayoutRect() {
        #expect(SettingsWindowMetrics.titlebarHeight(contentHeight: 520, contentLayoutHeight: 492) == 28)
        #expect(SettingsWindowMetrics.titlebarHeight(contentHeight: 520, contentLayoutHeight: 468) == 52)
    }

    @Test func aWindowWithoutATitlebarBandFallsBackToTheDefault() {
        #expect(
            SettingsWindowMetrics.titlebarHeight(contentHeight: 520, contentLayoutHeight: 520)
                == SettingsWindowMetrics.defaultTitlebarHeight)
        #expect(
            SettingsWindowMetrics.titlebarHeight(contentHeight: 0, contentLayoutHeight: 0)
                == SettingsWindowMetrics.defaultTitlebarHeight)
    }

    @MainActor @Test func theControllerToggleFlipsTheState() async throws {
        let h = try await SettingsHarness()
        h.controller.reduceMotion = { true }
        #expect(h.controller.sidebar.isVisible)
        h.controller.toggleSidebar()
        #expect(!h.controller.sidebar.isVisible)
        h.controller.toggleSidebar()
        #expect(h.controller.sidebar.isVisible)
    }
}
