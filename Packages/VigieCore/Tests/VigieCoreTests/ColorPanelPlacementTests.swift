import CoreGraphics
import SwiftUI
import Testing

@testable import VigieCore

@Suite struct ColorPanelPlacementTests {
    let size = CGSize(width: 230, height: 400)

    @Test func theRightSideOfTheWindowIsPreferred() {
        let window = CGRect(x: 200, y: 300, width: 760, height: 520)
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        let origin = ColorPanelPlacement.origin(window: window, panelSize: size, visibleFrame: screen)
        #expect(origin == CGPoint(x: 972, y: 420))
    }

    @Test func aWindowAtTheRightEdgePutsThePanelOnItsLeft() {
        let window = CGRect(x: 1100, y: 300, width: 760, height: 520)
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        let origin = ColorPanelPlacement.origin(window: window, panelSize: size, visibleFrame: screen)
        #expect(origin.x == CGFloat(858))
        #expect(origin.y == 420)
    }

    @Test func aWindowFillingTheScreenKeepsThePanelInside() {
        let window = CGRect(x: 0, y: 0, width: 1512, height: 945)
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 945)
        let origin = ColorPanelPlacement.origin(window: window, panelSize: size, visibleFrame: screen)
        #expect(origin == CGPoint(x: 1512 - 230, y: 945 - 400))
    }

    @Test func aWindowNearTheTopCannotPushThePanelOffScreen() {
        let window = CGRect(x: 100, y: 800, width: 760, height: 520)
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        let origin = ColorPanelPlacement.origin(window: window, panelSize: size, visibleFrame: screen)
        #expect(origin.y + size.height <= screen.maxY)
    }

    @Test func aWindowNearTheBottomCannotPushThePanelOffScreen() {
        let window = CGRect(x: 100, y: 0, width: 760, height: 300)
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        let origin = ColorPanelPlacement.origin(window: window, panelSize: size, visibleFrame: screen)
        #expect(origin.y == 0)
    }

    @Test func aSecondScreenWithAnotherOriginIsRespected() {
        // A screen to the right and above the primary one, and one below-left with negative coordinates.
        for screen in [
            CGRect(x: 1512, y: 200, width: 1920, height: 1055),
            CGRect(x: -1920, y: -300, width: 1920, height: 1055),
        ] {
            let window = CGRect(x: screen.minX + 300, y: screen.minY + 100, width: 760, height: 520)
            let origin = ColorPanelPlacement.origin(window: window, panelSize: size, visibleFrame: screen)
            #expect(CGRect(origin: origin, size: size).intersection(screen) == CGRect(origin: origin, size: size))
            #expect(origin.x == window.maxX + 12)
        }
        let edge = CGRect(x: 1512, y: 200, width: 1920, height: 1055)
        let window = CGRect(x: edge.maxX - 780, y: edge.minY + 100, width: 760, height: 520)
        let origin = ColorPanelPlacement.origin(window: window, panelSize: size, visibleFrame: edge)
        #expect(origin.x == window.minX - 12 - 230)
    }
}
