// The app's look, "day dial": the ring as an instrument that draws your last 24 hours on one
// clock face (Shared/DayDial.swift). Warm paper in light mode and warm ink in dark, serif
// numerals, sections divided by hairlines instead of cards, and four colours that each mean one
// thing: indigo is sleep, clay is activity, red is the heart, sage is readiness. Brass is only
// for what you can press. The full system is written up in DESIGN.md. The app and the widgets
// both build from this file.
import OuraKit
import SwiftUI
import UIKit

enum Theme {
    // Surfaces and ink
    static let background = Color(light: 0xF4F1EB, dark: 0x0F0E0D)
    static let surface = Color(light: 0xFFFFFF, dark: 0x1A1917)
    static let raised = Color(light: 0xEFEBE4, dark: 0x262421)
    static let hairline = Color(light: 0x1C1A17, dark: 0xF2EEE7).opacity(0.12)
    static let ink = Color(light: 0x1C1A17, dark: 0xF2EEE7)
    /// Supporting text. 5.4:1 on paper, so captions pass AA.
    static let inkSecondary = Color(light: 0x67625A, dark: 0xA39E95)
    /// Ticks, dashed rules, chevrons and the dash of a missing value. Never for words: 2.4:1.
    static let inkTertiary = Color(light: 0xA29C92, dark: 0x6E6A63)
    /// Brass: buttons, links, the selected tab, the dial's hand.
    static let accent = Color(light: 0x85591C, dark: 0xD9A35B)
    /// Text on a filled button: every tint is deep in light mode and pale in dark mode.
    static let onTint = Color(light: 0xFFFFFF, dark: 0x111010)

    // Four hues, each with one meaning, all at least 4.5:1 on paper and on ink so they can
    // colour numbers as well as marks. (Until build 15 there were nine, one per metric.)
    static let readiness = Color(light: 0x3F7A57, dark: 0x8FC2A0)
    static let activity = Color(light: 0xA8571C, dark: 0xE8955A)
    static let heart = Color(light: 0xAD3F3F, dark: 0xE58080)
    static let sleep = Color(light: 0x4E5CAE, dark: 0x9DAAF0)
    // The heart's family: resting heart rate and HRV. The night's family: oxygen, breathing, skin temperature.
    static let resting = heart
    static let hrv = heart
    static let oxygen = sleep
    static let breath = sleep
    static let temp = sleep
    static let battery = readiness
    static let warning = Color(light: 0xA3441F, dark: 0xE88A62)

    /// A contained note or sheet panel; a banner or a chart's bar uses the small one.
    static let corner: CGFloat = 22
    static let cornerSmall: CGFloat = 12

    /// Spacing: one scale on a 4-point grid, so a gap is chosen from here and never typed.
    /// hair sits between a label and its value; xs and s inside a row; m between rows; l between
    /// the parts of a section; xl is the screen's side margin and the air above and below a
    /// section's rule; xxl closes a screen.
    enum Space {
        static let hair: CGFloat = 2
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 28
    }

    /// Motion: two curves, and one authored moment (the day dial drawing itself in, DayDial.swift).
    /// quick for things you press (disclosures, jumps); settle for a bar finding its value. Views
    /// pass these through `when(_:_:)` so Reduce Motion gets none.
    enum Motion {
        static let quick = Animation.snappy(duration: 0.25)
        static let settle = Animation.spring(duration: 0.8)
        static func when(_ reduce: Bool, _ animation: Animation) -> Animation? { reduce ? nil : animation }
    }

    /// Type roles, all Dynamic Type. Screen titles and panel headings are serif (serifTitle,
    /// SectionLabel, SettingsHeader). Values are serif numerals in the five sizes below. Labels are
    /// .subheadline, supporting lines .caption, notes .footnote, all in the system sans.
    enum Size {
        /// A live reading filling a sheet.
        static let live: CGFloat = 72
        /// The readiness score in the centre of the day dial.
        static let hero: CGFloat = 58
        /// A score inside a small dial.
        static let score: CGFloat = 50
        /// The one number a panel leads with.
        static let lead: CGFloat = 40
        /// A trend's average, a score beside a lead value.
        static let panel: CGFloat = 32
        /// A value at the end of a row.
        static let row: CGFloat = 26
        /// The three numbers under the day dial.
        static let key: CGFloat = 24
        /// A small figure next to something bigger.
        static let small: CGFloat = 20
    }

    /// Readiness bands: sage at the top, brass in the middle, then clay and red.
    static func band(_ score: Double) -> Color {
        score >= 85 ? readiness : score >= 70 ? Color(light: 0x55783D, dark: 0xB5C98E) : score >= 60 ? accent : heart
    }
}

extension Color {
    /// One colour in light mode and one in dark, as 0xRRGGBB.
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: dark) : UIColor(rgb: light) })
    }
}

extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

// MARK: Type

/// Serif numerals (New York) that grow with Dynamic Type.
private struct Numeral: ViewModifier {
    @ScaledMetric private var size: CGFloat
    let weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight, relativeTo style: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight, design: .serif)).monospacedDigit()
    }
}

extension View {
    func numeral(_ size: CGFloat, weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .largeTitle) -> some View {
        modifier(Numeral(size: size, weight: weight, relativeTo: style))
    }

    /// A screen title or headline in the serif face.
    func serifTitle(_ style: Font.TextStyle = .largeTitle, weight: Font.Weight = .regular) -> some View {
        font(.system(style, design: .serif, weight: weight))
    }

    /// A section of a screen: its content straight on the paper, under a hairline rule. (Until
    /// build 15 every section was a white rounded card; a screen was a stack of them.)
    func panel() -> some View {
        padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    /// A contained note: a flat rounded panel edged with a hairline. For the few things that are
    /// an aside to the screen, not a section of it.
    func card(padding: CGFloat = Theme.Space.l) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.hairline))
            .contentShape(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }

    /// Rows of a List or Form on the panel colour, for settings-style screens.
    func panelRows() -> some View { listRowBackground(Theme.surface) }

    /// The standard screen backdrop for a List or Form.
    func instrumentList() -> some View {
        scrollContentBackground(.hidden).background { ScreenBackground() }
    }

    /// Liquid Glass buttons where the system has them, bordered ones before.
    @ViewBuilder
    func glassButton(prominent: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if prominent { buttonStyle(.glassProminent).foregroundStyle(Theme.onTint) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent).foregroundStyle(Theme.onTint) } else { buttonStyle(.bordered) }
        }
    }
}

/// Behind every screen: the ink (or paper) ground with a faint brass glow at the top.
struct ScreenBackground: View {
    var tint: Color = Theme.accent

    var body: some View {
        ZStack {
            Theme.background
            RadialGradient(colors: [tint.opacity(0.08), .clear], center: .top, startRadius: 0, endRadius: 460)
        }
        .ignoresSafeArea()
    }
}
