import SwiftUI

/// The Agents grid columns, left to right (DESIGN `components.session-row.columns`).
enum SessionColumn: CaseIterable {
    case glyph, agent, project, terminal, status, action
}

/// The single column-width definition the Agents header and every row share: pure, so a test can compare the
/// frames at any table width. The project column takes what the fixed columns and the gaps leave; when even the
/// fixed columns do not fit, they shrink together (project at zero) so no column is negative or overlaps.
struct SessionColumnLayout: Equatable {
    /// The columns drawn, in order, with their frame along the row.
    let slots: [(column: SessionColumn, x: CGFloat, width: CGFloat)]
    /// The space between two columns after clamping to the table width.
    let gap: CGFloat

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.gap == rhs.gap && lhs.slots.count == rhs.slots.count
            && zip(lhs.slots, rhs.slots).allSatisfy { $0.column == $1.column && $0.x == $1.x && $0.width == $1.width }
    }

    /// - Parameters:
    ///   - width: the row's content width (inside its horizontal padding).
    ///   - gap: the space between two columns.
    init(columns: SessionColumns, width: CGFloat, gap: CGFloat, showsTerminal: Bool) {
        let shown = SessionColumn.allCases.filter { showsTerminal || $0 != .terminal }
        var widths = shown.map { columns.fixedWidth(of: $0) ?? 0 }
        let available = max(width, 0)
        let gapCount = CGFloat(max(shown.count - 1, 0))
        let gap = gapCount > 0 ? min(gap, available / gapCount) : 0
        let gaps = gap * gapCount
        let fixed = widths.reduce(0, +)
        if let project = shown.firstIndex(of: .project) {
            let room = available - gaps
            if room >= fixed {
                widths[project] = room - fixed
            } else {
                let scale = fixed > 0 ? max(room, 0) / fixed : 0
                widths = widths.map { $0 * scale }
            }
        }
        var x: CGFloat = 0
        var placed: [(column: SessionColumn, x: CGFloat, width: CGFloat)] = []
        for (column, columnWidth) in zip(shown, widths) {
            placed.append((column, x, columnWidth))
            x += columnWidth + gap
        }
        slots = placed
        self.gap = gap
    }

    /// The width the `STATUS · T+` text may use. The Focus button is overlaid on the trailing slot, never in a
    /// column of its own: the columns keep their frames, and the text gives that slot up when the button shows
    /// (it truncates) and uses it otherwise.
    func statusTextWidth(focusShown: Bool) -> CGFloat {
        let status = width(of: .status) ?? 0
        guard !focusShown, let action = width(of: .action) else { return status }
        return status + gap + action
    }

    func width(of column: SessionColumn) -> CGFloat? { slots.first { $0.column == column }?.width }
}

extension SessionColumns {
    /// The fixed width of a column in points; nil for the project column, which takes the rest.
    func fixedWidth(of column: SessionColumn) -> CGFloat? {
        switch column {
        case .glyph: glyph
        case .agent: agent
        case .project: nil
        case .terminal: terminal
        case .status: status
        case .action: action
        }
    }
}

/// Places one cell per shown column on a `SessionColumnLayout`, so the header and the rows, which both use it,
/// share their column frames whatever the cells hold (an empty Focus slot included).
struct SessionRowGrid: Layout {
    let columns: SessionColumns
    let gap: CGFloat
    let showsTerminal: Bool
    /// True while the Focus button covers the trailing slot: the status cell is proposed less width.
    var focusShown = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = proposal.height ?? subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? 0, height: height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let layout = SessionColumnLayout(
            columns: columns, width: bounds.width, gap: gap, showsTerminal: showsTerminal)
        for (slot, subview) in zip(layout.slots, subviews) {
            let width = slot.column == .status ? layout.statusTextWidth(focusShown: focusShown) : slot.width
            subview.place(
                at: CGPoint(x: bounds.minX + slot.x, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: width, height: bounds.height))
        }
    }
}
