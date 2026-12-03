import CoreGraphics

/// One lane entry as the fit model sees it: the width it takes at each size it can render, in the order the
/// lane prefers them (largest first), and whether it counts in `+X` when it does not fit.
public struct WingFitItem: Equatable, Sendable {
    /// Widths of the candidate sizes, preferred first. Empty: the item renders at no size.
    public var widths: [CGFloat]
    /// False for a transient readout: it never counts in `+X` when it is dropped.
    public var countsInOverflow: Bool

    public init(widths: [CGFloat], countsInOverflow: Bool = true) {
        self.widths = widths
        self.countsInOverflow = countsInOverflow
    }
}

/// What a wing shows once the widths are known.
public struct WingFitResult: Equatable, Sendable {
    /// The shown prefix of the input: item index and the index of the size picked in its `widths`.
    public var shown: [Pick]
    /// The `+X` count: items dropped here plus the ones the slots already left out.
    public var overflowCount: Int
    /// False when `+X` itself does not fit the width: it is not drawn (nothing may leave the wing).
    public var showsOverflow: Bool

    public struct Pick: Equatable, Sendable {
        public var index: Int
        public var sizeIndex: Int
    }
}

/// Fits a wing's entries into the width the island gives it (SPEC §5.1, DESIGN "Overflow count"). Pure.
///
/// The wing shows a prefix of its rank-ordered entries, so a lower-ranked item is never visible while a higher
/// one is hidden. Each shown item takes its first (largest) size that fits, falling back to smaller ones; the
/// items after the prefix collapse into `+X` (plus `baseOverflow`, what the slot limit already left out), and
/// the room for `+X` is reserved. The longest prefix that fits wins. With no room at all nothing is shown.
public enum WingFit {
    public static func fit(
        available: CGFloat, gap: CGFloat, items: [WingFitItem], baseOverflow: Int = 0,
        overflowWidth: (Int) -> CGFloat
    ) -> WingFitResult {
        let available = max(available, 0)
        let gap = max(gap, 0)
        for count in stride(from: items.count, through: 1, by: -1) {
            let dropped = items[count...].filter(\.countsInOverflow).count + max(baseOverflow, 0)
            let reserve = dropped > 0 ? overflowWidth(dropped) : 0
            guard
                let picks = place(
                    items.prefix(count), available: available, gap: gap, reserve: reserve, hasOverflow: dropped > 0)
            else { continue }
            return WingFitResult(shown: picks, overflowCount: dropped, showsOverflow: dropped > 0)
        }
        // Not even the first item fits: show nothing, and `+X` when it alone fits.
        let dropped = items.filter(\.countsInOverflow).count + max(baseOverflow, 0)
        let fits = dropped > 0 && overflowWidth(dropped) <= available
        return WingFitResult(shown: [], overflowCount: dropped, showsOverflow: fits)
    }

    private static func place(
        _ items: ArraySlice<WingFitItem>, available: CGFloat, gap: CGFloat, reserve: CGFloat, hasOverflow: Bool
    ) -> [WingFitResult.Pick]? {
        var used: CGFloat = 0
        var picks: [WingFitResult.Pick] = []
        let tail = hasOverflow ? gap + reserve : 0
        for (index, item) in zip(items.indices, items) {
            let lead = picks.isEmpty ? 0 : gap
            guard
                let sizeIndex = item.widths.firstIndex(where: { used + lead + $0 + tail <= available })
            else { return nil }
            used += lead + item.widths[sizeIndex]
            picks.append(.init(index: index, sizeIndex: sizeIndex))
        }
        return picks
    }
}
