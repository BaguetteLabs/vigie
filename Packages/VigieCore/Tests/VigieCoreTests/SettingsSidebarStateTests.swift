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

    @Test func theTitleStartsRightOfTheSidebarButtonWithAGap() {
        let inset = SettingsWindowMetrics.titleLeadingInset()
        let buttonTrailing = SettingsWindowMetrics.trafficLightsInset + SettingsWindowMetrics.sidebarButtonWidth
        #expect(inset >= buttonTrailing + SettingsWindowMetrics.titleGap)
        #expect(inset > buttonTrailing)
        #expect(SettingsWindowMetrics.titleLeadingInset(trafficLightsInset: 10, buttonWidth: 20, gap: 5) == 35)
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
