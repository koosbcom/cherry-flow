import CherryCore
import Foundation
import Testing
#if canImport(CoreText)
import CoreText
#endif

/// CF-313: the card panel stays readable whatever the length of the feature name and the window's width.
@Suite struct CardPanelLayoutTests {
    /// A feature name of more than 60 characters, as the sample board uses.
    static let longFeature = "Remember every delivery address a shopper used on any device"
    /// The window widths the app opens at: its smallest and its default.
    static let narrowContent = CardPanelLayout.minWindowWidth - CardPanelLayout.sidebarWidth
    static let wideContent = 1440 - CardPanelLayout.sidebarWidth
    /// What a glass button adds around its label: measured on the panel's screenshots, rounded up.
    static let buttonChrome = 32.0

    /// The three move labels as the panel shows them, in English or in Brazilian Portuguese, read from the Shell catalog.
    static func moveLabels(_ language: String) throws -> [String] {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Shell.xcstrings"))
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        func text(_ key: String) -> String {
            guard language != "en" else { return key }
            let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return ((entry?[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String ?? key
        }
        return [ListKind.ready, .backlog, .discarded].map { text("Move to %@").replacingOccurrences(of: "%@", with: text($0.rawValue)) }
    }

    #if canImport(CoreText)
    /// The width of a label in the panel's button font (system, 13 pt), plus the button around it.
    static func buttonWidth(_ label: String) -> Double {
        let font = CTFontCreateUIFontForLanguage(.system, 13, nil)!
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        return CTLineGetTypographicBounds(line, nil, nil, nil) + buttonChrome
    }

    /// No button is narrowed: each keeps its own width, and no row is wider than the panel.
    static func noneCut(_ labels: [String]) -> Bool {
        let widths = labels.map(buttonWidth), inner = CardPanelLayout.innerWidth
        let rows = FlowRows.arrange(widths, in: inner, spacing: 8)
        return widths.allSatisfy { $0 <= inner } && Set(rows.flatMap { $0 }) == Set(widths.indices)
            && rows.allSatisfy { row in row.map { widths[$0] }.reduce(0, +) + 8 * Double(row.count - 1) <= inner }
    }

    @Test("CF-313 S1 AC1 the three move buttons keep their whole label in a narrow window")
    func s1MoveLabelsWhole() throws {
        let labels = try Self.moveLabels("pt-BR")
        #expect(labels == ["Mover para Prontas", "Mover para Backlog", "Mover para Descartadas"])
        // On one row they would not fit: this is the panel that cut them before.
        #expect(labels.map(Self.buttonWidth).reduce(0, +) + 16 > CardPanelLayout.innerWidth)
        #expect(Self.noneCut(labels))
        #expect(FlowRows.arrange(labels.map(Self.buttonWidth), in: CardPanelLayout.innerWidth, spacing: 8).count >= 2)
    }

    @Test("CF-313 S5 the move buttons show their whole label in English and in pt-BR")
    func s5BothLanguages() throws {
        let english = try Self.moveLabels("en")
        // Even in English the three whole labels are wider than the panel's 362: one row could only cut them.
        #expect(english.map(Self.buttonWidth).reduce(0, +) + 16 > CardPanelLayout.innerWidth)
        #expect(Self.noneCut(english))
        #expect(Self.noneCut(try Self.moveLabels("pt-BR")))
    }
    #endif

    @Test("CF-313 wrapping keeps each item's width and only breaks when the row is full")
    func flowRows() {
        #expect(FlowRows.arrange([100, 100, 100], in: 362, spacing: 8) == [[0, 1, 2]])
        #expect(FlowRows.arrange([150, 160, 170], in: 362, spacing: 8) == [[0, 1], [2]])
        #expect(FlowRows.arrange([200, 200, 200], in: 362, spacing: 8) == [[0], [1], [2]])
        #expect(FlowRows.arrange([], in: 362, spacing: 8).isEmpty)
    }

    @Test("CF-313 S2 AC2 a cut feature chip gives its full name; S4 a short one stays as it is")
    func focusTip() {
        #expect(CardPanelLayout.focusTip(for: Self.longFeature, shownWidth: 180, fullWidth: 410) == Self.longFeature)
        #expect(CardPanelLayout.focusTip(for: "Checkout", shownWidth: 58, fullWidth: 58) == nil)
        #expect(CardPanelLayout.focusTip(for: "Checkout", shownWidth: 0, fullWidth: 58) == nil) // not measured yet
    }

    @Test("CF-313 AC3 at the smallest window the panel stands beside the screen, which scrolls instead of being clipped")
    func narrowWindowDocks() {
        let content = Self.narrowContent
        #expect(CardPanelLayout.docks(contentWidth: content, panelOpen: true))
        let room = CardPanelLayout.room(contentWidth: content, panelOpen: true)
        // The screen and the panel share the width: the panel covers none of it.
        #expect(room + CardPanelLayout.reserved == content)
        // Every screen keeps the width it needs and scrolls sideways within its room.
        #expect(CardPanelLayout.layoutWidth(room: room, board: true) == CardPanelLayout.boardMinWidth)
        #expect(CardPanelLayout.layoutWidth(room: room, board: false) == CardPanelLayout.screenMinWidth)
        // The board's six columns of 150 never squeeze below their minimum, panel or not.
        #expect(CardPanelLayout.layoutWidth(room: content, board: true) >= CardPanelLayout.boardMinWidth)
    }

    @Test("CF-313 S3 AC4 a wide window keeps today's layout: the panel floats over the screen, nothing scrolls")
    func wideWindowUnchanged() {
        let content = Self.wideContent
        #expect(!CardPanelLayout.docks(contentWidth: content, panelOpen: true))
        #expect(CardPanelLayout.room(contentWidth: content, panelOpen: true) == content)
        #expect(CardPanelLayout.layoutWidth(room: content, board: true) == content)
        #expect(CardPanelLayout.layoutWidth(room: content, board: false) == content)
        // A closed panel never takes room.
        #expect(CardPanelLayout.room(contentWidth: Self.narrowContent, panelOpen: false) == Self.narrowContent)
    }
}
