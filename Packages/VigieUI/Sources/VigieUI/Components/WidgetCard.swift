import SwiftUI

/// The shared card frame (DESIGN "Widget card", UX-DR28): an 11px header row with the title (card-title,
/// uppercase) on the left and meta in `ink-3` on the right, over `surface-card` with `rounded.card`.
/// Chrome Hologram draws a 1px iris filament along the top edge (45% dark, 80% light) that drifts every
/// `motion.card-iris`, static in Calm presence or under Reduce motion (`theme.loopsEnabled`), live when either flips; Twin Metal Tactical draws four 7px
/// inner corner marks in `struct` at 38%. Tab bodies reuse the same frame.
public struct WidgetCard<Content: View>: View {
    @Environment(\.vigieTheme) private var theme
    private let title: Text?
    private let meta: Text?
    private var leading: AnyView?
    private let content: Content

    public init(title: Text, meta: Text? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.meta = meta
        self.content = content()
    }

    /// The card frame without the header row, for a card that draws its own header (the Calendar month grid,
    /// whose `NOVEMBER 2026` title and `‹ ● ›` buttons are not card-title type).
    public init(@ViewBuilder content: () -> Content) {
        title = nil
        meta = nil
        self.content = content()
    }

    /// A card whose header starts with `leading` before the title (the reorder grip of a Usage provider card).
    public init(title: Text, meta: Text? = nil, leading: some View, @ViewBuilder content: () -> Content) {
        self.init(title: title, meta: meta, content: content)
        self.leading = AnyView(leading)
    }

    public init(
        title: LocalizedStringResource,
        meta: LocalizedStringResource? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: Text(title), meta: meta.map { Text($0) }, content: content)
    }

    /// True keeps the whole title and lets a long meta shrink instead (`SEND TO` · `LAST · 3 LINES · 14:48`
    /// in a 212px card).
    var keepsTitle = false

    /// The title stays whole; the meta shrinks to fit.
    public func keepingTitle() -> Self {
        var copy = self
        copy.keepsTitle = true
        return copy
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.radius(.card), style: .continuous)
        VStack(alignment: .leading, spacing: theme.spacing(.rowGap)) {
            if let title { header(title) }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.vertical, theme.spacing(.cardPaddingY))
        .padding(.horizontal, theme.spacing(.cardPaddingX))
        .background(theme.color(.surfaceCard), in: shape)
        .overlay(alignment: .top) {
            if !theme.usesCornerMarks {
                IrisFilament(followingRadius: theme.radius(.card))
            }
        }
        .overlay {
            if theme.usesCornerMarks {
                CornerMarks()
                    .stroke(
                        theme.borderColor(.structure, opacity: ComponentMetrics.cornerMarkOpacity),
                        lineWidth: theme.a11y.hairlineWidth)
            } else {
                shape.strokeBorder(
                    theme.borderColor(.ink1, opacity: ComponentMetrics.cardHairline(theme.look)),
                    lineWidth: theme.a11y.hairlineWidth)
            }
        }
        .clipShape(shape)
    }

    private func header(_ title: Text) -> some View {
        HStack(alignment: leading == nil ? .firstTextBaseline : .center, spacing: theme.spacing(.glyphGap)) {
            if let leading { leading }
            title
                .font(theme.font(.cardTitle))
                .tracking(theme.tracking(.cardTitle))
                .textCase(.uppercase)
                .foregroundStyle(theme.color(.ink2))
                .lineLimit(1)
                .layoutPriority(keepsTitle ? 2 : 0)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: theme.spacing(.glyphGap))
            if let meta {
                meta
                    .font(theme.font(.cardTitle))
                    .tracking(theme.tracking(.cardTitle))
                    .textCase(.uppercase)
                    .foregroundStyle(theme.color(.ink3))
                    .lineLimit(1)
                    .minimumScaleFactor(keepsTitle ? ComponentMetrics.metaMinimumScale : 1)
                    // The title truncates first: the meta carries state (`STALE · HH:MM`, UX-DR99).
                    .layoutPriority(1)
            }
        }
    }
}

/// The A iris filament: a 1px gradient line `iris-1 → iris-2 → iris-3` (`filament-*` in light looks)
/// along the card's top edge, drifting across over `motion.card-iris`.
struct IrisFilament: View {
    @Environment(\.vigieTheme) private var theme
    @State private var phase: CGFloat = 0
    /// When set, the filament is drawn as the top part of a rounded card border of this corner radius
    /// (the 1px line bends down both corner arcs); nil draws a straight 1px line.
    var followingRadius: CGFloat?

    var body: some View {
        if let radius = followingRadius {
            rim(radius: radius)
        } else {
            line
        }
    }

    /// The gradient stroked along the card's rounded border, kept to the top band of one corner radius so
    /// it ends where the arcs turn vertical.
    private func rim(radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return
            gradient
            .mask { shape.strokeBorder(Color.black, lineWidth: theme.a11y.hairlineWidth) }
            .mask(alignment: .top) { Rectangle().frame(height: radius) }
            .opacity(theme.a11y.solidHairlines ? 1 : ComponentMetrics.filamentOpacity(theme.look))
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .onAppear(perform: start)
            .onChange(of: theme.loopsEnabled) { start() }
    }

    private var gradient: some View {
        let colors = [
            theme.color(.filament1), theme.color(.filament2), theme.color(.filament3), theme.color(.filament1),
        ]
        return GeometryReader { proxy in
            let width = proxy.size.width
            LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
                .frame(width: width * 2, alignment: .leading)
                .offset(x: -width * phase)
        }
    }

    private var line: some View {
        gradient
            .frame(height: ComponentMetrics.hairline)
            // Increase contrast: decorative elements reach 3:1 (the resolver floors `filament-*`); full strength.
            .opacity(theme.a11y.solidHairlines ? 1 : ComponentMetrics.filamentOpacity(theme.look))
            .accessibilityHidden(true)
            .onAppear(perform: start)
            .onChange(of: theme.loopsEnabled) { start() }
    }

    private func start() {
        // Stop any running loop first: a transaction without animation replaces the repeating one.
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { phase = 0 }
        guard let loop = theme.loopAnimation(.cardIris) else { return }
        withAnimation(loop) { phase = 1 }
    }
}

#Preview("Widget card · dark") {
    WidgetCardPreview(look: .dark)
}

#Preview("Widget card · light") {
    WidgetCardPreview(look: .light)
}

#Preview("Widget card · Twin Metal") {
    WidgetCardPreview(look: .dark, variant: "twin-metal-tactical")
}

private struct WidgetCardPreview: View {
    let look: Look
    var variant = ThemeLibrary.defaultVariantID

    var body: some View {
        let theme = PreviewThemes.theme(look, variant: variant)
        WidgetCard(title: Text(verbatim: "Sessions · 9"), meta: Text(verbatim: "Sorted by urgency")) {
            VStack(alignment: .leading, spacing: theme.spacing(.rowGap)) {
                StatusLabel(.blocked, elapsed: PreviewSamples.minutes(12))
                StatusLabel(.working, elapsed: PreviewSamples.minutes(14))
                StatusLabel(.idle)
            }
        }
        .frame(
            width: theme.componentLength("script-card", "width"),
            height: theme.componentLength("home-grid", "card-height")
        )
        .padding(theme.spacing(.gridPaddingX))
        .background(theme.color(.surfacePanel))
        .vigieTheme(theme)
    }
}
