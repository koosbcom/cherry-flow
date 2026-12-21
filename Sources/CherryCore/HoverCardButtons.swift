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

/// The project hover card's buttons: one primary (Rules…), the rest secondary, Delete… apart in red.
public enum HoverCardButtonRole: CaseIterable, Sendable {
    case primary, secondary, destructive

    public static func of(_ action: ProjectCardAction) -> HoverCardButtonRole {
        switch action {
        case .rules: .primary
        case .credentials, .rename, .addRepo: .secondary
        case .delete: .destructive
        }
    }
}

/// The sidebar's button look (`SoftButton` in the app, as on Overview, Decisions and the project rows): no fill at rest,
/// a white plate at `hoverWash` under the pointer, a 10 pt radius, and a press that only scales (none with Reduce Motion).
public enum SoftButtonPaint {
    public static let radius: Double = 10
    public static let hoverWash: Double = 0.08
    public static let white = RGB(white: 1)

    /// What the button's background looks like over `card`: the card itself at rest, the white plate under the pointer.
    /// Pressing never changes the fill or the text's opacity, only the scale, so a press shows what is under the pointer.
    public static func background(on card: RGB, hovered: Bool, pressed: Bool = false) -> RGB {
        hovered ? white.over(card, opacity: hoverWash) : card
    }
}

/// CF-480: the hover card's buttons draw `SoftButton` like the sidebar; a role changes only the text. Rules… is white and
/// semibold, the others white, Delete… light pink so it still reads as danger. The tests prove the text keeps WCAG AA
/// (4.5:1) on the card at rest and on hover.
public struct HoverCardButtonPaint: Equatable, Sendable {
    public var text: RGB
    public var semibold: Bool

    /// Delete…'s text: a touch lighter than `Palette.cherryLight`, which falls to 4.25:1 on the lightest card under the
    /// hover plate, since SoftButton has no cherry tint behind it.
    public static let danger = RGB(1.00, 0.78, 0.80)

    public static func of(_ role: HoverCardButtonRole) -> HoverCardButtonPaint {
        switch role {
        case .primary: HoverCardButtonPaint(text: SoftButtonPaint.white, semibold: true)
        case .secondary: HoverCardButtonPaint(text: SoftButtonPaint.white, semibold: false)
        case .destructive: HoverCardButtonPaint(text: danger, semibold: false)
        }
    }
}
