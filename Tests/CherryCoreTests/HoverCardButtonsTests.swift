import Foundation
import Testing
@testable import CherryCore

// CF-478, CF-480: the hover card's buttons draw the sidebar's SoftButton, and their text keeps WCAG AA on the dark card.
@Suite struct HoverCardButtonsTests {
    static let view = "Sources/CherryFlow/ProjectRulesSheet.swift"

    @Test("CF-478 contrast ratio matches the WCAG formula") func formula() {
        #expect(abs(contrastRatio(RGB(white: 0), RGB(white: 1)) - 21) < 0.001)
        #expect(abs(contrastRatio(RGB(white: 0.5), RGB(white: 0.5)) - 1) < 0.001)
    }

    @Test("CF-480 Rules… is primary, Delete… destructive in light pink, the rest secondary") func roles() {
        #expect(HoverCardButtonRole.of(.rules) == .primary)
        #expect(HoverCardButtonRole.of(.credentials) == .secondary)
        #expect(HoverCardButtonRole.of(.rename) == .secondary)
        #expect(HoverCardButtonRole.of(.delete) == .destructive)
        #expect(HoverCardButtonPaint.of(.primary).semibold)
        #expect(HoverCardButtonPaint.of(.destructive).text == HoverCardButtonPaint.danger)
        let danger = HoverCardButtonPaint.danger
        #expect(danger.r == 1 && danger.g < 0.85 && danger.b < 0.85) // still red, not white
        // Delete… stays apart from the others.
        #expect(HoverCardButtonPaint.of(.destructive) != HoverCardButtonPaint.of(.secondary))
        #expect(HoverCardButtonPaint.of(.destructive) != HoverCardButtonPaint.of(.primary))
    }

    /// The dark popover's material sits somewhere from near black to a mid grey; the text must hold AA on all of it,
    /// at rest and under the pointer (a press keeps the pointer's plate).
    @Test("CF-480 button text keeps WCAG AA at rest, on hover and pressed", arguments: HoverCardButtonRole.allCases)
    func contrast(_ role: HoverCardButtonRole) {
        let paint = HoverCardButtonPaint.of(role)
        for grey in stride(from: 0.0, through: 0.30, by: 0.02) {
            for (hovered, pressed) in [(false, false), (true, false), (true, true), (false, true)] {
                let ratio = contrastRatio(paint.text, SoftButtonPaint.background(on: RGB(white: grey), hovered: hovered, pressed: pressed))
                #expect(ratio >= 4.5, "\(role) on grey \(grey) hovered \(hovered) pressed \(pressed): \(ratio)")
            }
        }
    }

    @Test("CF-480 hover changes the background, rest shows the card") func hover() {
        let card = RGB(white: 0.18)
        #expect(SoftButtonPaint.background(on: card, hovered: false) == card)
        #expect(SoftButtonPaint.background(on: card, hovered: true) != card)
    }

    @Test("CF-480 the hover card's buttons use the sidebar's SoftButton, no style of their own") func sidebarStyle() throws {
        let lines = try sourceLines(Self.view)
        let start = try #require(lines.firstIndex { $0.contains("struct ProjectHoverCardView") })
        let card = lines[start...].prefix { !$0.hasPrefix("}") }
        #expect(!card.contains { $0.contains(".bordered") || $0.contains(".borderedProminent") || $0.contains(".buttonStyle(.plain)") })
        #expect(card.filter { $0.contains(".buttonStyle(SoftButton(radius: CGFloat(SoftButtonPaint.radius)))") }.count == 2)
        #expect(card.filter { $0.contains(".hoverCardButtonLabel(.of(") }.count == 2)
        #expect(!lines.contains { $0.contains("ButtonStyle {") })
        // The sidebar rows use SoftButton with the same radius.
        let root = try sourceLines("Sources/CherryFlow/RootView.swift")
        #expect(root.filter { $0.contains(".buttonStyle(SoftButton(radius: 10))") }.count >= 2)
        #expect(SoftButtonPaint.radius == 10)
        // SoftButton reads the hover wash the tests check, and draws the focus ring, hover and Reduce Motion press.
        let style = try sourceLines("Sources/CherryFlow/Theme.swift").drop { !$0.contains("struct SoftButton: ButtonStyle") }.prefix { $0 != "}" }
        #expect(style.contains { $0.contains("SoftButtonPaint.hoverWash") })
        #expect(style.contains { $0.contains(".focusRing(") })
        #expect(style.contains { $0.contains(".onHover") })
        #expect(style.contains { $0.contains("isPressed && !still") })
        // Pressing never fades the label, so the text keeps the contrast checked above: the press only scales.
        #expect(!style.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(".opacity(") })
        #expect(!style.contains { $0.contains(".opacity(") && $0.contains("isPressed") })
        #expect(style.filter { $0.contains("isPressed") }.allSatisfy { $0.contains(".scaleEffect(") || $0.contains(".animation(") })
        // At the accessibility sizes the buttons always stack.
        let stack = try #require(card.firstIndex { $0.contains("at the accessibility sizes the buttons always stack") })
        #expect(card[stack + 1].contains("if big {") && card[stack + 2].contains("VStack") && card[stack + 2].contains("commonButtons"))
        // The theme and the buttons read one cherry.
        let theme = try sourceLines("Sources/CherryFlow/Theme.swift")
        #expect(theme.contains { $0.contains("static let cherry = Color(Palette.cherry)") })
    }
}
