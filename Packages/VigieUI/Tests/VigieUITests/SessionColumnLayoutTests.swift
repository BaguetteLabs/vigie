import SwiftUI
import Testing

@testable import VigieUI

@MainActor @Suite struct SessionColumnLayoutTests {
    static let theme = SessionsTabTests.theme(.dark)
    static let widths: [CGFloat] = [720, 640, 480, 360, 300, 200, 100, 0]

    @Test(arguments: [true, false])
    func columnsDoNotOverlapNorGoNegative(showsTerminal: Bool) {
        let columns = SessionColumns(theme: Self.theme)
        let gap = Self.theme.spacing(.rowGap)
        for width in Self.widths {
            let layout = SessionColumnLayout(
                columns: columns, width: width, gap: gap, showsTerminal: showsTerminal)
            var end: CGFloat = 0
            for slot in layout.slots {
                #expect(slot.width >= 0, "width \(width) \(slot.column)")
                #expect(slot.x >= end - 0.001, "width \(width) \(slot.column) overlaps")
                end = slot.x + slot.width
            }
            #expect(end <= max(width, 0) + 0.001, "width \(width) overflows")
            #expect(layout.slots.contains { $0.column == .terminal } == showsTerminal)
        }
    }

    @Test func themeWidthsHoldWhenTheTableIsWideEnough() throws {
        let columns = SessionColumns(theme: Self.theme)
        let gap = Self.theme.spacing(.rowGap)
        let layout = SessionColumnLayout(columns: columns, width: 720, gap: gap, showsTerminal: true)
        #expect(layout.width(of: .glyph) == 18)
        #expect(layout.width(of: .agent) == 84)
        #expect(layout.width(of: .terminal) == 62)
        #expect(layout.width(of: .status) == 104)
        #expect(layout.width(of: .action) == 76)
        let project = try #require(layout.width(of: .project))
        #expect(abs(project + 18 + 84 + 62 + 104 + 76 + gap * 5 - 720) < 0.001)
        let single = SessionColumnLayout(columns: columns, width: 720, gap: gap, showsTerminal: false)
        #expect(single.width(of: .terminal) == nil)
        #expect(try #require(single.width(of: .project)) > project)
    }

    @Test func terminalSitsBetweenProjectAndStatus() throws {
        let layout = SessionColumnLayout(
            columns: SessionColumns(theme: Self.theme), width: 600, gap: 8, showsTerminal: true)
        let order = layout.slots.map(\.column)
        #expect(order == [.glyph, .agent, .project, .terminal, .status, .action])
    }

    /// The header and a row place their cells on the same `SessionRowGrid`, so the same width gives the same
    /// frames (the bug: an empty Focus slot dropped out of the row's stack and shifted every column).
    @Test func headerAndRowShareTheGrid() {
        let columns = SessionColumns(theme: Self.theme)
        for width in Self.widths {
            let header = SessionColumnLayout(columns: columns, width: width, gap: 8, showsTerminal: true)
            let row = SessionColumnLayout(columns: columns, width: width, gap: 8, showsTerminal: true)
            #expect(header == row)
            #expect(header.slots.count == 6)
        }
    }
}

@MainActor @Suite struct SessionStatusSlotTests {
    @Test func focusButtonNeverMovesAColumn() throws {
        let columns = SessionColumns(theme: SessionColumnLayoutTests.theme)
        for showsTerminal in [true, false] {
            for width in SessionColumnLayoutTests.widths {
                let layout = SessionColumnLayout(columns: columns, width: width, gap: 8, showsTerminal: showsTerminal)
                let status = try #require(layout.slots.first { $0.column == .status })
                let hidden = layout.statusTextWidth(focusShown: false)
                let shown = layout.statusTextWidth(focusShown: true)
                #expect(shown == status.width, "width \(width)")
                #expect(hidden >= shown, "width \(width)")
                // The layout is one value: the Focus state cannot change a column frame.
                #expect(
                    layout == SessionColumnLayout(columns: columns, width: width, gap: 8, showsTerminal: showsTerminal))
            }
        }
    }

    @Test func statusBudgetGrowsByTheFocusSlotWhenHidden() throws {
        let columns = SessionColumns(theme: SessionColumnLayoutTests.theme)
        let layout = SessionColumnLayout(columns: columns, width: 720, gap: 8, showsTerminal: true)
        #expect(abs(layout.statusTextWidth(focusShown: true) - 104) < 0.001)
        #expect(abs(layout.statusTextWidth(focusShown: false) - 188) < 0.001)
    }
}
