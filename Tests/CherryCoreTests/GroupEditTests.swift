import Foundation
import Testing
@testable import CherryCore

// Step 5: rename and delete projects and features. Decided 2026-12-10: deleting discards every open card, running ones too,
// and Done cards stay; renaming rewrites every card, Done too. Every sample is invented.

private func fc(_ id: String, _ project: String, _ feature: String?, _ stage: CardStage = .resting) -> FeatureCard {
    FeatureCard(id: id, project: project, feature: feature, seen: SeenCard(title: id, shortLink: id, stage: stage, started: false))
}

@Suite struct GroupEditTests {
    @Test("R80 a title keeps everything but its project") func title() {
        #expect(renamedTitle("[Shop] Keep the cart · to do", from: "shop", to: "Store") == "[Store] Keep the cart · to do")
        #expect(renamedTitle("[ Shop ] Keep", from: "Shop", to: "Store") == "[Store] Keep")
        #expect(renamedTitle("[Shopping] Keep", from: "Shop", to: "Store") == nil)
        #expect(renamedTitle("Keep [Shop]", from: "Shop", to: "Store") == nil)
        #expect(renamedTitle("No project", from: "Other", to: "Store") == nil)
    }

    @Test("R81 only the Topic: line's value changes, and only when it names the feature") func topicLine() {
        let desc = "Topic: Gift cards\r\nRepo: acme/shop\n\n## Goal\nTopic: Gift cards is mentioned here too"
        #expect(renamedTopic(desc, from: "gift cards", to: "Vouchers") == "Topic: Vouchers\r\nRepo: acme/shop\n\n## Goal\nTopic: Gift cards is mentioned here too")
        #expect(renamedTopic("Topic: Search\nRepo: a/b", from: "Gift cards", to: "Vouchers") == nil)
        #expect(renamedTopic("Repo: a/b", from: "Gift cards", to: "Vouchers") == nil)
    }

    @Test("R82 names are checked before anything is written") func names() {
        #expect(groupNameProblem("  ", .project) != nil)
        #expect(groupNameProblem("Sh]op", .project) != nil)
        #expect(groupNameProblem("Shop\nTwo", .feature) != nil)
        #expect(groupNameProblem(String(repeating: "a", count: 81), .feature) != nil)
        #expect(groupNameProblem("other", .project) != nil)
        #expect(groupNameProblem("Store", .project) == nil)
        #expect(groupNameProblem("Gift [cards]", .feature) == nil)
    }

    @Test("R83 deleting discards open cards only: Done and Discarded stay") func dropping() {
        let cards = [fc("a", "Shop", "Gift", .moving), fc("b", "Shop", "Gift", .done), fc("c", "Shop", "Gift", .dropped),
                     fc("d", "Shop", "Search", .needsYou), fc("e", "Blog", "Gift", .resting)]
        #expect(cardsToDiscard(cards, project: "shop", feature: nil).map(\.id) == ["a", "d"])
        #expect(cardsToDiscard(cards, project: "Shop", feature: "gift").map(\.id) == ["a"])
    }

    @Test("R81 a feature's Topic: lines go to the store; set by hand or from a label, to the book") func split() {
        let cards = [fc("a", "Shop", "Gift"), fc("b", "Shop", "Gift"), fc("c", "Shop", "Gift")]
        let descs = ["a": "Topic: Gift\nRepo: x/y", "b": "Repo: x/y", "c": "Topic: Gift"]
        let split = featureRenameSplit(cards, descs: descs, handSet: ["c": "Gift"], from: "Gift")
        #expect(split.store == ["a", "c"])
        #expect(split.book == ["b", "c"])
    }

    @Test("R84 renaming a project moves its deliverables and keeps the hand-set features") func bookProject() {
        var book = DeliverableBook()
        _ = book.save(Deliverable(project: "Shop", feature: "Gift", name: "Gift cards"), board: [], dispatcher: DispatcherData())
        _ = book.save(Deliverable(project: "Blog", feature: "Gift", name: "Other gift"), board: [], dispatcher: DispatcherData())
        #expect(book.renameProblem(project: "Shop", to: "blog") != nil) // both have a deliverable for Gift
        #expect(book.renameProblem(project: "Shop", to: "shop") == nil) // only the case changes
        #expect(book.renameProblem(project: "Shop", to: "Store") == nil)
        book.renameProject("Shop", to: "Store")
        #expect(book.deliverables.map(\.project) == ["Store", "Blog"])
    }

    @Test("R84 renaming a feature moves its deliverable and the cards the book names") func bookFeature() {
        var book = DeliverableBook()
        _ = book.save(Deliverable(project: "Shop", feature: "Gift", name: "Gift cards"), board: [], dispatcher: DispatcherData())
        _ = book.save(Deliverable(project: "Shop", feature: "Search", name: "Search"), board: [], dispatcher: DispatcherData())
        book.setFeature("Gift", card: "c")
        #expect(book.renameProblem(feature: "Gift", in: "Shop", to: "search") != nil)
        #expect(book.renameProblem(feature: "Gift", in: "Blog", to: "Search") == nil)
        book.renameFeature("Gift", in: "Shop", to: "Vouchers", cards: ["b", "c"])
        #expect(book.deliverables.map(\.feature) == ["Vouchers", "Search"])
        #expect(book.features == ["b": "Vouchers", "c": "Vouchers"])
    }

    @Test("R85 deleting drops deliverables not yet accepted and hides the project until an open card comes back") func bookDrop() throws {
        var book = DeliverableBook()
        _ = book.save(Deliverable(project: "Shop", feature: "Gift", name: "Gift"), board: [], dispatcher: DispatcherData())
        _ = book.save(Deliverable(project: "Shop", feature: "Done one", name: "Done"), board: [], dispatcher: DispatcherData())
        let accepted = book.deliverables[1].id
        book.change(accepted) { $0.acceptedAt = Date() }
        _ = book.save(Deliverable(project: "Blog", feature: "Gift", name: "Blog gift"), board: [], dispatcher: DispatcherData())
        book.dropFeature("gift", in: "Shop")
        #expect(book.deliverables.map(\.name) == ["Done", "Blog gift"])
        book.dropProject("Shop")
        #expect(book.deliverables.map(\.name) == ["Done", "Blog gift"])
        #expect(book.hiddenProjects == ["Shop"])
        book.unhide(openProjects: ["Blog"])
        #expect(book.hiddenProjects == ["Shop"])
        book.unhide(openProjects: ["shop"])
        #expect(book.hiddenProjects.isEmpty)
        // Files saved before step 5 still open.
        let old = Data(#"{"deliverables":[],"features":{"x":"Gift"}}"#.utf8)
        #expect(try JSONDecoder().decode(DeliverableBook.self, from: old).features == ["x": "Gift"])
        let round = try JSONDecoder().decode(DeliverableBook.self, from: JSONEncoder().encode(book))
        #expect(round == book)
    }

    @Test("R86 a renamed project or topic keeps its color") func colors() {
        var c = TopicColors()
        _ = c.color(project: "Shop", topic: "Gift"); let search = c.color(project: "Shop", topic: "Search")
        c.rename(project: "Shop", to: "Store")
        #expect(c.color(project: "Store", topic: "Search") == search)
        c.rename(topic: "Search", to: "Find", project: "Store")
        #expect(c.color(project: "Store", topic: "Find") == search)
    }
}
