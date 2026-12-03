import CoreGraphics
@_spi(Host) import ModuleKit
import SwiftUI
import Testing
import VigieUI

@testable import VigieCore

/// Notes `open_on`: which display the floating panel opens on.
@MainActor @Suite struct FloatingPanelScreenChoiceTests {
    static let main = FloatingPanelScreen(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945))
    static let right = FloatingPanelScreen(
        frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055))
    static let screens = [main, right]

    func choose(
        _ placement: FloatingPanelPlacement, mouse: CGPoint = .zero, window: CGRect? = nil,
        screens: [FloatingPanelScreen] = FloatingPanelScreenChoiceTests.screens
    ) -> FloatingPanelScreen? {
        FloatingPanelScreenChoice.choose(
            placement: placement, mouse: mouse, screens: screens, activeWindow: window, fallback: Self.main)
    }

    @Test func theMainDisplayPlacementIsTheFallback() {
        #expect(choose(.mainDisplay, mouse: CGPoint(x: 2000, y: 500)) == Self.main)
    }

    @Test func thePointerScreenHoldsThePointer() {
        #expect(choose(.pointerScreen, mouse: CGPoint(x: 100, y: 100)) == Self.main)
        #expect(choose(.pointerScreen, mouse: CGPoint(x: 2000, y: 500)) == Self.right)
        // The seam between two screens belongs to the right one (half-open frames).
        #expect(choose(.pointerScreen, mouse: CGPoint(x: 1512, y: 500)) == Self.right)
    }

    @Test func thePointerOnTheTopEdgeStillFindsItsScreen() {
        #expect(choose(.pointerScreen, mouse: CGPoint(x: 700, y: 982)) == Self.main)
        #expect(choose(.pointerScreen, mouse: CGPoint(x: 2000, y: 1080)) == Self.right)
    }

    @Test func aPointerOutsideEveryScreenGoesToTheNearest() {
        #expect(choose(.pointerScreen, mouse: CGPoint(x: 5000, y: 500)) == Self.right)
        #expect(choose(.pointerScreen, mouse: CGPoint(x: -300, y: 500)) == Self.main)
    }

    @Test func theActiveWindowScreenIsTheOneItOverlapsMost() {
        let onRight = CGRect(x: 1700, y: 100, width: 800, height: 600)
        #expect(choose(.activeWindowScreen, mouse: CGPoint(x: 10, y: 10), window: onRight) == Self.right)
        // Straddling both screens: 300 pt on the main one, 500 pt on the right one.
        let straddling = CGRect(x: 1212, y: 100, width: 800, height: 600)
        #expect(choose(.activeWindowScreen, window: straddling) == Self.right)
        let mostlyMain = CGRect(x: 1000, y: 100, width: 800, height: 600)
        #expect(choose(.activeWindowScreen, window: mostlyMain) == Self.main)
    }

    @Test func withoutAnActiveWindowTheMainDisplayIsUsed() {
        #expect(choose(.activeWindowScreen, mouse: CGPoint(x: 2000, y: 500), window: nil) == Self.main)
        let offScreen = CGRect(x: 9000, y: 9000, width: 100, height: 100)
        #expect(choose(.activeWindowScreen, window: offScreen) == Self.main)
    }

    @Test func noScreenAtAllGivesTheFallback() {
        #expect(choose(.pointerScreen, mouse: CGPoint(x: 1, y: 1), screens: []) == Self.main)
    }

    @Test func theControllerPlacesThePanelOnTheRequestedScreen() {
        let panel = FakeFloatingPanel()
        let theme = try! ThemeLoader.loadBundled().resolve(themeID: "chrome-hologram", look: .dark).theme
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var asked: [FloatingPanelPlacement] = []
        let controller = FloatingPanelController(
            focusPolicy: FocusPolicy(), theme: { theme }, screen: { Self.main },
            placedScreen: { placement in
                asked.append(placement)
                return placement == .pointerScreen ? Self.right : Self.main
            },
            makePresenter: { _ in panel }, focusReturn: FakeFocusReturn(), now: { now })
        let request = FloatingPanelRequest(
            id: "notes.panel", placement: .pointerScreen, content: { AnyView(EmptyView()) })
        #expect(controller.present(request, owner: "notes", focus: UserIntent(issuedAt: now)))
        #expect(asked == [.pointerScreen])
        #expect(panel.frame?.midX == Self.right.frame.midX)
    }
}
