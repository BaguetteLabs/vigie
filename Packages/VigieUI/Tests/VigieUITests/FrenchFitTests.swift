import AppKit
import Foundation
import SwiftUI
import Testing

@testable import VigieUI

/// Width checks for French text against the containers that clip or truncate it (the live bug: the Time tab
/// drew wider than the 720px panel and lost the start of its headers). French is loaded from the catalogs in
/// the repository (`FrenchCatalog`), so the checks do not depend on the language of the machine.
@MainActor @Suite struct FrenchFitTests {
    static let fr = Locale(identifier: "fr")
    static let shelf = "Modules/Shelf/Sources/Shelf"

    /// The width a view asks for, in French.
    static func idealWidth(_ view: some View, theme: Theme) -> CGFloat {
        let hosted = view.environment(\.locale, fr).vigieTheme(theme)
        let (_, hosting) = hostOffscreen(hosted, size: CGSize(width: 2000, height: 400))
        return hosting.fittingSize.width
    }

    /// The width of one line of text in a theme role, as a view draws it (uppercase, tracked).
    static func lineWidth(_ text: String, role: TypographyRole, tracking: TypographyRole? = nil, theme: Theme)
        -> CGFloat
    {
        let view = Text(verbatim: text).font(theme.font(role)).tracking(theme.tracking(tracking ?? role))
            .textCase(.uppercase).lineLimit(1).fixedSize()
        return idealWidth(view, theme: theme)
    }

    /// The tab drawn at the panel size leaves the panel padding empty on both sides: a row wider than the
    /// panel widens its card and shows as ink in the 8 leftmost and rightmost points.
    @Test func timeTabStaysInsideThePanelInFrench() throws {
        let theme = SessionsTabTests.theme(.dark)
        let snapshot = TimeTabTests.snapshot([TimeTabTests.tea])
        let tab = TimeTabView(snapshot: { snapshot }, actions: TimeTabActions()).rendering(minutes: "")
            .environment(\.locale, Self.fr)
            .frame(width: 720, height: 420)
            .background(theme.color(.surfacePanel))
            .vigieTheme(theme)
        let renderer = ImageRenderer(content: tab)
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        let reference = try #require(rep.colorAt(x: 0, y: 0))
        for x in [0, 4, 8, 711, 715, 719] {
            for y in stride(from: 8, to: 410, by: 6) {
                let color = try #require(rep.colorAt(x: x, y: y))
                let distance =
                    abs(color.redComponent - reference.redComponent)
                    + abs(color.greenComponent - reference.greenComponent)
                    + abs(color.blueComponent - reference.blueComponent)
                #expect(distance < 0.03, "ink at x=\(x) y=\(y): a Time tab row is wider than the panel")
            }
        }
    }

    @Test func timeRowsFitThePanelInFrench() {
        let theme = SessionsTabTests.theme(.dark)
        let time = FrenchCatalog.value
        @FocusState var focus: TimeFocus?
        let due = TimeRowModel(
            id: UUID(), label: "Pause", kind: time("time.break.kind", "Modules/Time/Sources/Time", 15),
            value: "15:00", subline: time("time.break.subline.due", "Modules/Time/Sources/Time"), visual: .breakDue,
            controls: [.startBreak, .snooze, .skip], accessibilityLabel: "")
        let row = TimeRowView(row: due, isFirst: true, isSelected: false, focus: $focus, perform: { _ in })
        let inner = theme.expandedPanelSize.width - 2 * theme.spacing(.gridPaddingX) - 2 * theme.spacing(.cardPaddingX)
        #expect(Self.idealWidth(row, theme: theme) <= inner)
    }

    @Test func shelfExpiryTextsFitTheirColumn() {
        let theme = SessionsTabTests.theme(.dark)
        let texts = [
            FrenchCatalog.value("shelf.timeLeft.dayHours", in: Self.shelf, 6, 23),
            FrenchCatalog.value("shelf.timeLeft.days", in: Self.shelf, 6),
            FrenchCatalog.value("shelf.timeLeft.hours", in: Self.shelf, 23),
        ]
        for (index, text) in texts.enumerated() {
            let expiry: ShelfRowModel.Expiry =
                index == 2 ? .expiring(text, fraction: 0.5) : .timeLeft(text, fraction: 0.5)
            let width = Self.idealWidth(ShelfExpiryView(expiry: expiry), theme: theme)
            #expect(width <= 92, "\(text) is \(width) wide, the column is 92")
        }
    }

    /// A release line sits on one line in its zone: the view scales it to 80% at most, inside the zone minus
    /// its horizontal padding.
    @Test func dropReleaseLinesFitTheirZones() {
        let theme = SessionsTabTests.theme(.dark)
        let frames = DropDisplayGeometry.zoneFrames(DropDisplayViewTests.full, theme: theme)
        let sessions = "Modules/AgentsSessions/Sources/AgentsSessions"
        let lines: [(zone: String, text: String)] = [
            ("stash", FrenchCatalog.value("shelf.stash.release", in: Self.shelf)),
            ("ask", FrenchCatalog.value("agentsSessions.ask.release", in: sessions)),
            ("airdrop", FrenchCatalog.value("shelf.airdrop.release", in: Self.shelf)),
            ("ocr", FrenchCatalog.value("shelf.imageToText.release", in: Self.shelf)),
        ]
        for line in lines {
            let width = Self.lineWidth(line.text, role: .cardTitle, theme: theme) * 0.8
            let room = (frames[line.zone]?.width ?? 0) - 2 * theme.spacing(.cardPaddingX)
            #expect(width <= room, "\(line.text) needs \(width), the \(line.zone) zone has \(room)")
        }
    }
}
