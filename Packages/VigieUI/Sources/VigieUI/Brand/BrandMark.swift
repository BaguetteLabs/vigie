import SwiftUI

/// The Vigie mark ("Lookout V", logo 09): geometry and brand colors.
///
/// AD-14 exception: the two colors below are the app's brand colors, fixed across every theme variant and look
/// (an icon must not change with the theme). The theme files are generated from DESIGN.md (`themegen`, "do not
/// edit") and have no fixed-brand-color role, so the mark reads these constants instead of the theme.
/// Geometry is in a 100 x 100 box, y down.
public enum BrandMark {
    /// Tile fill, `#F5A524`.
    public static let amber = Color(.sRGB, red: 245 / 255, green: 165 / 255, blue: 36 / 255, opacity: 1)
    /// Dot and V ink, `#16181D`.
    public static let ink = Color(.sRGB, red: 22 / 255, green: 24 / 255, blue: 29 / 255, opacity: 1)

    /// Tile corner radius, in the 100 box.
    public static let tileRadius: CGFloat = 22

    /// Sizes of the full-size mark and of the small variant used at 16 and 32 px.
    public struct Variant: Sendable, Equatable {
        public let dotRadius: CGFloat
        public let strokeWidth: CGFloat
        public static let regular = Variant(dotRadius: 8, strokeWidth: 12)
        public static let small = Variant(dotRadius: 9, strokeWidth: 14)
    }

    public static let dotCenter = CGPoint(x: 50, y: 27)
    public static let vPoints = [CGPoint(x: 27, y: 43), CGPoint(x: 50, y: 77), CGPoint(x: 73, y: 43)]

    /// Maps a point of the 100 box into a square of `size`.
    public static func scaled(_ point: CGPoint, to size: CGFloat) -> CGPoint {
        CGPoint(x: point.x * size / 100, y: point.y * size / 100)
    }
}

/// The dot, centered at (50, 27) of the 100 box.
public struct MarkDotShape: Shape {
    public var radius: CGFloat = BrandMark.Variant.regular.dotRadius

    public init(radius: CGFloat = BrandMark.Variant.regular.dotRadius) {
        self.radius = radius
    }

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let center = BrandMark.scaled(BrandMark.dotCenter, to: side)
        let r = radius * side / 100
        return Path(
            ellipseIn: CGRect(
                x: rect.minX + center.x - r, y: rect.minY + center.y - r, width: 2 * r, height: 2 * r))
    }
}

/// The V, `M27 43 L50 77 L73 43`. Stroke it, and use `trim(from:to:)` to draw it on.
public struct MarkVShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let points = BrandMark.vPoints.map { point -> CGPoint in
            let p = BrandMark.scaled(point, to: side)
            return CGPoint(x: rect.minX + p.x, y: rect.minY + p.y)
        }
        var path = Path()
        path.move(to: points[0])
        path.addLine(to: points[1])
        path.addLine(to: points[2])
        return path
    }
}

/// The Vigie mark: amber tile, ink dot and ink V. Defaults show the finished mark; the dot offset and opacity
/// and the V trim fraction let a start animation build it.
public struct VigieMark: View {
    public var size: CGFloat
    public var showsTile: Bool
    /// Vertical dot offset, as a fraction of `size` (0 = rest position, negative = up).
    public var dotOffset: CGFloat
    public var dotOpacity: Double
    /// Fraction of the V drawn, 0...1.
    public var vProgress: CGFloat
    public var variant: BrandMark.Variant

    public init(
        size: CGFloat, showsTile: Bool = true, dotOffset: CGFloat = 0, dotOpacity: Double = 1,
        vProgress: CGFloat = 1, variant: BrandMark.Variant = .regular
    ) {
        self.size = size
        self.showsTile = showsTile
        self.dotOffset = dotOffset
        self.dotOpacity = dotOpacity
        self.vProgress = vProgress
        self.variant = variant
    }

    public var body: some View {
        ZStack {
            if showsTile {
                RoundedRectangle(cornerRadius: BrandMark.tileRadius * size / 100, style: .continuous)
                    .fill(BrandMark.amber)
            }
            MarkDotShape(radius: variant.dotRadius)
                .fill(BrandMark.ink)
                .offset(y: dotOffset * size)
                .opacity(dotOpacity)
            if vProgress > 0 {
                MarkVShape()
                    .trim(from: 0, to: min(vProgress, 1))
                    .stroke(
                        BrandMark.ink,
                        style: StrokeStyle(
                            lineWidth: variant.strokeWidth * size / 100, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
