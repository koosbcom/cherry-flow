import Foundation
import Testing
@testable import CherryCore

@Suite struct CardParsingTests {
    @Test("T9 splits project and title") func titles() {
        let a = parseTitle("[Storefront] Keep the cart · to do (priority 3)")
        #expect(a.project == "Storefront" && a.title == "Keep the cart")
        let b = parseTitle("Dispatcher: access needed")
        #expect(b.project == "Other" && b.title == "Dispatcher: access needed")
    }

    @Test("T10 picks the topic") func topics() {
        let status = ["blocked:env", "aging", "type: build"]
        #expect(topic(desc: "Type: build\nTopic: Checkout\n\n## Goal", labels: ["PI-34"]) == "Checkout")
        #expect(topic(desc: "Type: build", labels: status + ["PI-34"]) == "PI-34")
        #expect(topic(desc: "Type: build", labels: status) == nil)
    }

    @Test("T11 topic colors are distinct and stable") func colors() throws {
        var colors = TopicColors()
        let names = (1...7).map { "Topic \($0)" }
        let first = names.map { colors.color(project: "Storefront", topic: $0) }
        #expect(Set(first).count == 7 && first.allSatisfy { (0..<TopicColors.count).contains($0) })
        var again = try JSONDecoder().decode(TopicColors.self, from: JSONEncoder().encode(colors))
        #expect(names.reversed().map { again.color(project: "Storefront", topic: $0) } == first.reversed())
    }
}
