import Foundation

/// An sRGB colour with each channel from 0 to 1.
public struct RGB: Equatable, Sendable {
    public var r: Double, g: Double, b: Double
    public init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    public init(white: Double) { self.init(white, white, white) }

    /// WCAG 2 relative luminance.
    public var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// This colour laid over `below` at `opacity`.
    public func over(_ below: RGB, opacity: Double) -> RGB {
        RGB(r * opacity + below.r * (1 - opacity), g * opacity + below.g * (1 - opacity), b * opacity + below.b * (1 - opacity))
    }
}

/// The theme's cherry colours, read by both `Color.cherry`/`Color.cherryLight` in the app and the hover card's buttons.
public enum Palette {
    public static let cherry = RGB(0.80, 0.06, 0.16)
    public static let cherryLight = RGB(1.00, 0.73, 0.76)
}

/// The WCAG 2 contrast ratio between two colours, from 1 to 21.
public func contrastRatio(_ a: RGB, _ b: RGB) -> Double {
    let (hi, lo) = (max(a.luminance, b.luminance), min(a.luminance, b.luminance))
    return (hi + 0.05) / (lo + 0.05)
}

/// The project hover card's buttons (CF-478): one primary (Rules…), the rest secondary, Delete… apart in red.
public enum HoverCardButtonRole: CaseIterable, Sendable {
    case primary, secondary, destructive

    public static func of(_ action: ProjectCardAction) -> HoverCardButtonRole {
        switch action {
        case .rules: .primary
        case .credentials, .rename: .secondary
        case .delete: .destructive
        }
    }
}

/// Colours for one role: a fill at an opacity over the card (stronger under the pointer, stronger still when pressed), a
/// white wash on hover, and the text colour. Pressing changes the fill, never the text's opacity, so contrast holds.
/// The app draws these; the tests prove the text keeps WCAG AA (4.5:1) on them.
public struct HoverCardButtonPaint: Equatable, Sendable {
    public var fill: RGB
    public var fillOpacity: Double
    public var hoverFillOpacity: Double
    public var pressedFillOpacity: Double
    public var hoverWash: Double
    public var text: RGB

    public static let cherry = Palette.cherry
    public static let cherryLight = Palette.cherryLight
    public static let white = RGB(white: 1)

    public static func of(_ role: HoverCardButtonRole) -> HoverCardButtonPaint {
        switch role {
        // Only white text on a cherry fill, as everywhere else in the app.
        case .primary: HoverCardButtonPaint(fill: cherry, fillOpacity: 1, hoverFillOpacity: 1, pressedFillOpacity: 0.85, hoverWash: 0.08, text: white)
        // SoftButton's look: a faint white plate that brightens on hover.
        case .secondary: HoverCardButtonPaint(fill: white, fillOpacity: 0.08, hoverFillOpacity: 0.16, pressedFillOpacity: 0.22, hoverWash: 0, text: white)
        // Red, but light text on a cherry tint so it stays readable on the dark card; hover deepens the tint, since a
        // white wash would lift the background towards the text.
        case .destructive: HoverCardButtonPaint(fill: cherry, fillOpacity: 0.16, hoverFillOpacity: 0.30, pressedFillOpacity: 0.38, hoverWash: 0, text: cherryLight)
        }
    }

    /// What the button's background looks like over `card`: at rest, under the pointer, or pressed. Pressed, the
    /// hover wash goes and the fill changes, so the press shows even with Reduce Motion (no scale).
    public func background(on card: RGB, hovered: Bool, pressed: Bool = false) -> RGB {
        if pressed { return fill.over(card, opacity: pressedFillOpacity) }
        guard hovered else { return fill.over(card, opacity: fillOpacity) }
        return HoverCardButtonPaint.white.over(fill.over(card, opacity: hoverFillOpacity), opacity: hoverWash)
    }
}
