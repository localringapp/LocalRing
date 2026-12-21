// iPhone Duo: layouts for the large inner display, from Apple's "Preparing your app for iPhone
// Duo" and the HIG page "Designing for iPhone Duo" (2026-09).
//
// The idea is "the instrument and the page": on a large display each tab puts the thing you read
// at a glance (the day dial, the ring) beside the page you scroll. An arrangement view places them
// side by side when the display is wider than tall (open flat in landscape, or folded like a
// book, with the fold between them) and one above the other when it is taller (open in portrait,
// or set down like a laptop, with the dial on the upright half). The outer display, Split View
// and every other iPhone keep the single column the app has always had.
import SwiftUI

enum Duo {
    /// True on a large display: regular width and regular height, which on iPhone means iPhone
    /// Duo's inner display. Size classes, not the device or the orientation, as Apple asks.
    /// Before iOS 27.1 there is no arrangement view, and no iPhone with such a display.
    static func isWide(_ h: UserInterfaceSizeClass?, _ v: UserInterfaceSizeClass?) -> Bool {
        guard #available(iOS 27.1, *) else { return false }
        return h == .regular && v == .regular
    }
}

/// The instrument and the page, arranged around the fold by the system.
@available(iOS 27.1, *)
struct InstrumentAndPage<Instrument: View, Page: View>: View {
    @ViewBuilder var instrument: Instrument
    @ViewBuilder var page: Page

    var body: some View {
        ArrangementView {
            instrument
        } secondary: {
            page.modifier(PageEdge())
        }
        .arrangementViewStyle(.split)
    }
}

/// The page slides under a hairline at its own top edge, instead of the bar's frosted strip, which
/// on half a display looks like a stray block.
private struct PageEdge: ViewModifier {
    @State private var scrolled = false

    func body(content: Content) -> some View {
        // The reader keeps a list's own side margins when the pane spans the display.
        GeometryReader { _ in content }
            .modifier(NoEdgeEffect())
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 1 } action: { scrolled = $1 }
            .clipShape(BelowTop())
            .overlay(alignment: .top) { if scrolled { Rectangle().fill(Theme.hairline).frame(height: 1) } }
    }

    private struct NoEdgeEffect: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 26, *) { content.scrollEdgeEffectHidden(true, for: .top) } else { content }
        }
    }

    /// Clips the top only: the page still runs to the bottom of the display, under the tab bar.
    private struct BelowTop: Shape {
        func path(in r: CGRect) -> Path { Path(CGRect(x: r.minX - 200, y: r.minY, width: r.width + 400, height: r.height + 400)) }
    }
}

/// The instrument's half: its content centred in whatever space the arrangement gives it, and
/// scrolling only if it can't fit (very large text, or the score's parts opened).
struct InstrumentPane<Content: View>: View {
    /// Gets the largest square the instrument may draw in, and whether its words go beside it
    /// (the pane is wider than tall) instead of under it.
    @ViewBuilder var content: (_ side: CGFloat, _ beside: Bool) -> Content

    var body: some View {
        GeometryReader { geo in
            let beside = geo.size.width > geo.size.height * 1.15
            let margin = beside ? Theme.Space.xl : Theme.Space.xxl
            // Beside: as tall as the pane, up to half its width. Under: leave room for the words
            // and the three numbers.
            let side = beside ? max(200, min(geo.size.height - 2 * Theme.Space.s, geo.size.width / 2, 520))
                : max(200, min(geo.size.width - 2 * margin, geo.size.height - 250, 520))
            ScrollView {
                content(side, beside)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, margin)
                    .padding(.vertical, beside ? Theme.Space.s : Theme.Space.l)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
    }
}

/// Two columns that split where the fold is. Flat, the columns are even with a 28 pt gutter;
/// folded like a book, the gutter becomes the fold (its reserved region, which already includes
/// the margin to keep clear of it), so no chart is bent across the crease. Rows of two take the
/// height of the taller one.
struct FoldColumns: Layout {
    /// The fold's frame in this view's coordinates, when it runs top to bottom through the view.
    var fold: CGRect?
    var gutter: CGFloat = Theme.Space.xxl

    private func columns(_ width: CGFloat) -> (left: ClosedRange<CGFloat>, right: ClosedRange<CGFloat>) {
        if let fold, fold.minX > 120, fold.maxX < width - 120 {
            return (0...fold.minX, fold.maxX...width)
        }
        // SwiftUI also asks how small the view can get (a width of 0): a range whose end is below
        // its start stops the app, so neither column goes under zero.
        let w = max(0, (width - gutter) / 2)
        return (0...w, (w + gutter)...max(w + gutter, width))
    }

    private func rows(_ subviews: Subviews, _ cols: (left: ClosedRange<CGFloat>, right: ClosedRange<CGFloat>)) -> [CGFloat] {
        stride(from: 0, to: subviews.count, by: 2).map { i in
            let l = subviews[i].sizeThatFits(.init(width: cols.left.upperBound - cols.left.lowerBound, height: nil)).height
            let r = i + 1 < subviews.count
                ? subviews[i + 1].sizeThatFits(.init(width: cols.right.upperBound - cols.right.lowerBound, height: nil)).height : 0
            return max(l, r)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 700
        return CGSize(width: width, height: rows(subviews, columns(width)).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cols = columns(bounds.width)
        var y = bounds.minY
        for (row, height) in rows(subviews, cols).enumerated() {
            for (k, col) in [cols.left, cols.right].enumerated() {
                let i = row * 2 + k
                guard i < subviews.count else { break }
                subviews[i].place(at: CGPoint(x: bounds.minX + col.lowerBound, y: y), anchor: .topLeading,
                                  proposal: .init(width: col.upperBound - col.lowerBound, height: height))
            }
            y += height
        }
    }
}

extension View {
    /// Reads where the fold divides this view top to bottom (nil when flat, closed, or the fold
    /// runs across instead), for `FoldColumns`.
    @ViewBuilder
    func readsFold(into fold: Binding<CGRect?>) -> some View {
        if #available(iOS 27.1, *) {
            onGeometryChange(for: CGRect?.self) { proxy in
                proxy.reservedRegions(kind: .division)
                    .map(\.frame)
                    .first { $0.height > $0.width }
            } action: { fold.wrappedValue = $0 }
        } else {
            self
        }
    }
}


/// Center a full-width page in its presentation, including the strip side.
/// The framework already reserves one side. Mirror only that difference and
/// let scrollable backgrounds and the system bars continue to use both edges.
/// Split panes are positioned by ArrangementView and should not apply this.
private struct DisplayColumn: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.verticalSizeClass) private var vertical

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), !Duo.isWide(horizontal, vertical) {
            GeometryReader { proxy in
                let safe = proxy.safeAreaInsets
                let difference = safe.trailing - safe.leading
                content
                    .padding(.leading, max(0, difference))
                    .padding(.trailing, max(0, -difference))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else { content }
    }
}

extension View {
    func displayColumn() -> some View { modifier(DisplayColumn()) }

    /// Secondary navigation screens reserve the strip too. Apply once at the
    /// page level, keeping the background full bleed behind the controls.
    func settingsPage() -> some View {
        scrollContentBackground(.hidden)
            .displayColumn()
            .background { ScreenBackground() }
    }
}
