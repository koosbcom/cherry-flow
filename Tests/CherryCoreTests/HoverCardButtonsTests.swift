import Foundation
import Testing
@testable import CherryCore

// CF-478: the hover card's buttons take the app's style, and their text keeps WCAG AA on the dark card.
@Suite struct HoverCardButtonsTests {
    static let view = "Sources/CherryFlow/ProjectRulesSheet.swift"

    @Test("CF-478 contrast ratio matches the WCAG formula") func formula() {
        #expect(abs(contrastRatio(RGB(white: 0), RGB(white: 1)) - 21) < 0.001)
        #expect(abs(contrastRatio(RGB(white: 0.5), RGB(white: 0.5)) - 1) < 0.001)
    }

    @Test("CF-478 Rules… is primary, Delete… destructive, the rest secondary") func roles() {
        #expect(HoverCardButtonRole.of(.rules) == .primary)
        #expect(HoverCardButtonRole.of(.credentials) == .secondary)
        #expect(HoverCardButtonRole.of(.rename) == .secondary)
        #expect(HoverCardButtonRole.of(.delete) == .destructive)
        #expect(HoverCardButtonPaint.of(.primary).fill == Palette.cherry)
        #expect(HoverCardButtonPaint.of(.destructive).text == Palette.cherryLight)
    }

    /// The dark popover's material sits somewhere from near black to a mid grey; the text must hold AA on all of it,
    /// at rest and under the pointer.
    @Test("CF-478 button text keeps WCAG AA at rest, on hover and pressed", arguments: HoverCardButtonRole.allCases)
    func contrast(_ role: HoverCardButtonRole) {
        let paint = HoverCardButtonPaint.of(role)
        for grey in stride(from: 0.0, through: 0.30, by: 0.02) {
            for (hovered, pressed) in [(false, false), (true, false), (true, true), (false, true)] {
                let ratio = contrastRatio(paint.text, paint.background(on: RGB(white: grey), hovered: hovered, pressed: pressed))
                #expect(ratio >= 4.5, "\(role) on grey \(grey) hovered \(hovered) pressed \(pressed): \(ratio)")
            }
        }
    }

    @Test("CF-478 hover and press change every button's background") func hover() {
        for role in HoverCardButtonRole.allCases {
            let paint = HoverCardButtonPaint.of(role), card = RGB(white: 0.18)
            #expect(paint.background(on: card, hovered: true) != paint.background(on: card, hovered: false))
            #expect(paint.background(on: card, hovered: true, pressed: true) != paint.background(on: card, hovered: false))
        }
    }

    @Test("CF-478 the hover card uses the app's button style, not the system's bordered ones") func noBordered() throws {
        let lines = try sourceLines(Self.view)
        let start = try #require(lines.firstIndex { $0.contains("struct ProjectHoverCardView") })
        let card = lines[start...].prefix { !$0.hasPrefix("}") }
        #expect(!card.contains { $0.contains(".bordered") || $0.contains(".borderedProminent") || $0.contains(".buttonStyle(.plain)") })
        #expect(card.filter { $0.contains(".buttonStyle(HoverCardButton(") }.count == 2)
        // The style draws SoftButton's hover, focus ring and press, and drops the scale with Reduce Motion.
        let style = try sourceLines(Self.view).drop { !$0.contains("struct HoverCardButton: ButtonStyle") }
        #expect(style.contains { $0.contains(".focusRing(") })
        #expect(style.contains { $0.contains(".onHover") })
        #expect(style.contains { $0.contains("isPressed && !still") })
        // Pressing never fades the text (F2), and at the accessibility sizes the buttons always stack (F1).
        #expect(!style.contains { $0.contains("isPressed ? 0.85") })
        let stack = try #require(card.firstIndex { $0.contains("at the accessibility sizes the buttons always stack") })
        #expect(card[stack + 1].contains("if big {") && card[stack + 2].contains("VStack") && card[stack + 2].contains("commonButtons"))
        // The theme and the buttons read one cherry (F3).
        let theme = try sourceLines("Sources/CherryFlow/Theme.swift")
        #expect(theme.contains { $0.contains("static let cherry = Color(Palette.cherry)") })
    }
}
