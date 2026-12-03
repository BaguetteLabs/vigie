import SwiftUI
import Testing

@testable import VigieUI

@Suite struct WingFitTests {
    private func item(_ widths: CGFloat..., counts: Bool = true) -> WingFitItem {
        WingFitItem(widths: widths, countsInOverflow: counts)
    }

    private func fit(
        _ available: CGFloat, _ items: [WingFitItem], base: Int = 0, gap: CGFloat = 4
    ) -> WingFitResult {
        // `+N` is 10 wide for one digit.
        WingFit.fit(available: available, gap: gap, items: items, baseOverflow: base, overflowWidth: { _ in 10 })
    }

    @Test func everythingFitsWithoutOverflow() {
        let result = fit(100, [item(30), item(30), item(30)])
        #expect(result.shown.map(\.index) == [0, 1, 2])
        #expect(result.overflowCount == 0)
        #expect(!result.showsOverflow)
    }

    @Test func exactFitIsKept() {
        let result = fit(64, [item(30), item(30)])
        #expect(result.shown.count == 2 && result.overflowCount == 0)
    }

    @Test func oneTooManyBecomesPlusOne() {
        let result = fit(80, [item(30), item(30), item(30)])
        #expect(result.shown.map(\.index) == [0, 1])
        #expect(result.overflowCount == 1)
        #expect(result.showsOverflow)
    }

    @Test func manyBecomePlusN() {
        let result = fit(50, Array(repeating: item(30), count: 6))
        #expect(result.shown.map(\.index) == [0])
        #expect(result.overflowCount == 5)
    }

    @Test func theLastItemTakesTheRoomWhenNothingOverflows() {
        // 60 + 4 + 30 > 80 with `+X` reserved, but a lone last item needs no reserve when it fits.
        let result = fit(94, [item(60), item(30)])
        #expect(result.shown.count == 2 && result.overflowCount == 0)
    }

    @Test func zeroWidthShowsNothing() {
        let result = fit(0, [item(30), item(30)])
        #expect(result.shown.isEmpty)
        #expect(result.overflowCount == 2)
        #expect(!result.showsOverflow, "+X does not fit either: nothing is drawn")
        #expect(fit(-5, [item(30)]).shown.isEmpty)
    }

    @Test func aHugeFirstItemYieldsToOverflowAndStopsTheLane() {
        let result = fit(100, [item(500), item(20)])
        #expect(result.shown.isEmpty, "a lower item never shows while a higher one is hidden")
        #expect(result.overflowCount == 2)
        #expect(result.showsOverflow)
    }

    @Test func aHugeLaterItemCutsTheTail() {
        let result = fit(100, [item(20), item(500), item(20)])
        #expect(result.shown.map(\.index) == [0])
        #expect(result.overflowCount == 2)
    }

    @Test func smallerSizesAreTriedBeforeDropping() {
        let result = fit(60, [item(80, 40, 16), item(30, 16)])
        #expect(result.shown.map(\.sizeIndex) == [1, 1] || result.shown.map(\.sizeIndex) == [2, 1])
        #expect(result.overflowCount == 0)
        let tight = fit(30, [item(80, 40, 16), item(30, 16)])
        #expect(tight.shown.map(\.index) == [0])
        #expect(tight.shown.first?.sizeIndex == 2)
        #expect(tight.overflowCount == 1)
    }

    @Test func rankOrderIsKept() {
        let result = fit(70, [item(40), item(10), item(10)])
        #expect(result.shown.map(\.index) == [0, 1, 2])
        let tight = fit(55, [item(40), item(10), item(10)])
        #expect(tight.shown.map(\.index) == [0], "the prefix, never a later item that happens to fit")
        #expect(tight.overflowCount == 2)
    }

    @Test func transientsNeverCountInOverflow() {
        let result = fit(60, [item(30), item(40, counts: false), item(30)])
        #expect(result.shown.map(\.index) == [0])
        #expect(result.overflowCount == 1)
    }

    @Test func slotOverflowAddsToTheCount() {
        let result = fit(100, [item(30)], base: 2)
        #expect(result.shown.count == 1)
        #expect(result.overflowCount == 2)
        #expect(result.showsOverflow)
        let tight = fit(35, [item(30)], base: 2)
        #expect(tight.shown.isEmpty && tight.overflowCount == 3)
    }

    @Test func emptyLane() {
        let result = fit(100, [])
        #expect(result.shown.isEmpty && result.overflowCount == 0 && !result.showsOverflow)
    }

    @Test @MainActor func measuresARealView() {
        let theme = IslandViewTests.darkTheme
        let narrow = WingMeasure.width(of: AnyView(Text(verbatim: "A")), theme: theme, privacyActive: false)
        let wide = WingMeasure.width(of: AnyView(Text(verbatim: "AAAAAAAAAA")), theme: theme, privacyActive: false)
        #expect(narrow > 0 && wide > narrow)
        #expect(WingMeasure.overflowWidth(3, theme: theme) > 0)
        #expect(WingMeasure.overflowWidth(0, theme: theme) == 0)
    }
}
