import Foundation
import Testing
@testable import CherryCore

@Test("changing the feature leaves the old cards behind, also archived ones") func otherFeature() {
    func board(_ links: [(String, String)]) -> [FeatureCard] { featureCards([TrelloList(name: "Done", cards: links.map { card($0.0, "[Storefront] T", labels: [$0.1]) })], dispatcher: DispatcherData()) }
    var book = DeliverableBook()
    _ = book.save(Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "A", rollout: "id-AAAA1111"), board: board([("AAAA1111", "PI-33"), ("GONE0001", "PI-33"), ("BBBB2222", "PI-34")]), dispatcher: DispatcherData())
    let later = board([("AAAA1111", "PI-33"), ("BBBB2222", "PI-34")])
    _ = book.look(later, dispatcher: DispatcherData())
    #expect(book.deliverables[0].cards.count == 2 && book.deliverables[0].status == .ready)
    var d = book.deliverables[0]; d.feature = "PI-34"
    _ = book.save(d, board: later, dispatcher: DispatcherData())
    #expect(Set(book.deliverables[0].cards.keys) == ["id-BBBB2222"] && book.deliverables[0].status == .inProgress)
    d = book.deliverables[0]; d.rollout = "id-BBBB2222"
    _ = book.save(d, board: later, dispatcher: DispatcherData())
    let found = book.look(later, dispatcher: DispatcherData())
    #expect(found.map(\.id) == ["d"])
}
