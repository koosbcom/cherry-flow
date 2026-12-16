import Foundation
import Testing
@testable import CherryCore

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private func deliverablesView() throws -> [String] {
    try String(contentsOf: root.appendingPathComponent("Sources/CherryFlow/DeliverablesView.swift"), encoding: .utf8)
        .components(separatedBy: "\n")
}
private func line(_ lines: [String], _ marker: String) -> String? { lines.first { $0.contains(marker) } }

@Suite struct SingleLineFieldTests {
    @Test("CF-343 S3 a typed line break never reaches the saved value")
    func enterAddsNoBreak() {
        #expect(oneLineField("Pay with a gift card\n") == "Pay with a gift card")
        #expect(oneLineField("Pay with a\r\ngift card") == "Pay with a gift card")
        #expect(oneLineField("Pay with a \u{2028} gift card") == "Pay with a gift card")
    }

    @Test("CF-343 AC2 pasted text with breaks becomes one line")
    func pastedBreaks() {
        #expect(oneLineField("https://example.com/a/\nvery/long/\n\npath") == "https://example.com/a/ very/long/ path")
        #expect(oneLineField("\nleading and trailing\n") == "leading and trailing")
    }

    @Test("CF-343 text without breaks is kept as typed")
    func untouched() {
        #expect(oneLineField("  spaces  kept ") == "  spaces  kept ")
        #expect(oneLineField("") == "")
    }

    @Test("CF-343 S1 S2 S4 Name and Link wrap up to four lines and keep one line")
    func nameAndLinkWrap() throws {
        let lines = try deliverablesView()
        for key in ["field(\\.name, \"name\"", "field(\\.link, \"link\""] {
            let l = try #require(line(lines, key))
            #expect(l.contains("oneLine: "))
            #expect(l.contains("axis: .vertical"))
            #expect(l.contains(".lineLimit(1...4)"))
        }
        let save = try #require(line(lines, "d.name = trimmed("))
        #expect(save.contains("trimmed(oneLineField(d.name))"))
        #expect(save.contains("d.link = oneLineLink(d.link)"))
    }

    @Test("CF-343 AC3 fields that already wrapped are unchanged")
    func othersUnchanged() throws {
        let lines = try deliverablesView()
        #expect(line(lines, "field(\\.promise, \"promise\"), axis: .vertical")?.contains(".lineLimit(1...3)") == true)
        #expect(line(lines, "field(\\.steps, \"steps\"), axis: .vertical")?.contains(".lineLimit(2...8)") == true)
        #expect(line(lines, "Why is it fine to ship these commits?\", table: \"Deliverables\", bundle: .cherry), text: $reason, axis: .vertical") != nil)
    }

    @Test("CF-343 AC4 the feature id fields stay one line")
    func featureStaysOneLine() throws {
        let lines = try deliverablesView()
        #expect(line(lines, "TextField(text: $d.feature, prompt: Text(verbatim: \"PI-33\"))")?.contains("axis:") == false)
        #expect(line(lines, "TextField(text: $other)")?.contains("axis:") == false)
    }

    @Test("CF-343 F1 saving keeps where an existing link with a break goes")
    func existingLinkKeepsDestination() throws {
        let stored = "https://example.com/a\nb?q=1\n2"
        let before = try #require(Deliverable(project: "P", feature: "F", name: "n", link: stored).url)
        let saved = oneLineLink(stored)
        #expect(!saved.contains("\n") && !saved.contains("\r"))
        let after = Deliverable(project: "P", feature: "F", name: "n", link: saved).url
        #expect(after == before)
        #expect(oneLineLink("  https://example.com/x  ") == "https://example.com/x")
        #expect(oneLineLink("not a\nlink") == "not alink")
    }

    @Test("CF-343 S2 a link pasted across lines joins into one address")
    func pastedLinkJoins() {
        #expect(oneLineField("https://example.com/a?x=1\n&y=2", joiner: "") == "https://example.com/a?x=1&y=2")
        #expect(oneLineField("https://example.com/a \r\n  b", joiner: "") == "https://example.com/ab")
    }
}
