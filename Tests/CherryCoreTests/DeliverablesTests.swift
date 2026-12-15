import Foundation
import Testing
@testable import CherryCore

/// A pretend board with one feature, and the book that follows it.
private struct Desk {
    var book = DeliverableBook()
    var lists: [String: [TrelloCard]] = [:]
    var states: [String: CardState] = [:]
    var repos: Set<String>? = ["acme/storefront"]

    mutating func put(_ link: String, _ list: String, feature: String = "PI-33", project: String = "Storefront", desc: String = "", phase: Phase? = nil, active: Date = noon) {
        for k in lists.keys { lists[k]?.removeAll { $0.shortLink == link } }
        lists[list, default: []].append(card(link, "[\(project)] Task \(link)", desc: "Repo: acme/storefront\n" + desc, labels: feature.isEmpty ? [] : [feature], active: active))
        states["id-\(link)"] = phase.map { CardState(shortLink: link, repo: "acme/storefront", phase: $0, phaseAt: ago(5)) }
    }
    mutating func archive(_ link: String) { for k in lists.keys { lists[k]?.removeAll { $0.shortLink == link } } }
    var data: DispatcherData { DispatcherData(cards: states) }
    var board: [FeatureCard] { featureCards(lists.map { TrelloList(name: $0.key, cards: $0.value) }, dispatcher: data, repos: repos, features: book.features) }
    mutating func make(rollout: String? = "ROLL0001") -> Bool { book.save(Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "Background upload", rollout: rollout.map { "id-\($0)" }), board: board, dispatcher: data) }
    mutating func look() -> [String] { book.look(board, dispatcher: data).map(\.id) }
    var d: Deliverable { book.deliverables.first ?? Deliverable(project: "", feature: "", name: "missing") }
    mutating func status() -> DeliverableStatus { _ = look(); return d.status }
}

@Suite struct DeliverablesTests {
    @Test("F1 cards join by project and feature") func join() {
        var k = Desk()
        k.put("AAAA1111", "Ready"); k.put("BBBB2222", "Ready", feature: "pi-33"); k.put("CCCC3333", "Ready", feature: "PI-34"); k.put("DDDD4444", "Ready", project: "Billing"); k.put("EEEE5555", "Ready", feature: "")
        let made = k.make()
        #expect(made && Set(k.d.cards.keys) == ["id-AAAA1111", "id-BBBB2222"])
        k.put("FFFF6666", "To Do"); _ = k.look()
        #expect(k.d.cards.count == 3 && k.d.cards["id-FFFF6666"]?.title == "Task FFFF6666")
        let second = k.book.save(Deliverable(id: "other", project: "storefront", feature: "pi-33 ", name: "Twice"), board: k.board, dispatcher: k.data)
        #expect(!second && k.book.deliverables.count == 1)
        var same = k.d; same.name = "Renamed"
        let again = k.book.save(same, board: k.board, dispatcher: k.data)
        #expect(again && k.d.name == "Renamed" && k.book.deliverables.count == 1)
        k.book.remove("d")
        #expect(k.book.deliverables.isEmpty)
    }

    @Test("F2 a feature set by hand wins everywhere") func byHand() {
        var k = Desk()
        k.put("AAAA1111", "Ready"); k.put("BBBB2222", "Ready", feature: "")
        _ = k.make()
        k.book.setFeature("", card: "id-AAAA1111"); k.book.setFeature(" PI-33 ", card: "id-BBBB2222"); _ = k.look()
        #expect(Set(k.d.cards.keys) == ["id-BBBB2222"])
        let s = buildSnapshot(trello: k.lists.map { TrelloList(name: $0.key, cards: $0.value) }, dispatcher: k.data, t3: nil, features: k.book.features, now: noon)
        #expect(s.tasks.first { $0.id == "id-AAAA1111" }?.topic == nil && s.tasks.first { $0.id == "id-BBBB2222" }?.topic == "PI-33")
        k.book.setFeature(nil, card: "id-AAAA1111"); _ = k.look()
        #expect(k.d.cards.count == 2)
    }

    @Test("F3 finished cards stay finished, others can leave") func leaving() {
        var k = Desk()
        k.put("OLD00001", "Done", active: ago(60 * 24 * 30)); k.put("DISP0001", "Building", phase: .building); k.put("OPEN0001", "Backlog"); k.put("DISC0001", "Discarded"); k.put("MOVE0001", "Ready")
        _ = k.make()
        #expect(k.d.cards["id-OLD00001"]?.stage == .done && k.d.cards["id-DISC0001"]?.stage == .dropped)
        #expect(k.d.progress.done == 1 && k.d.progress.all == 4)
        for l in ["OLD00001", "DISP0001", "OPEN0001"] { k.archive(l) }
        k.states["id-DISP0001"]?.phase = .done // it was finished and archived while nobody looked
        k.put("MOVE0001", "Ready", feature: "PI-34"); _ = k.look()
        #expect(k.d.cards["id-OLD00001"]?.stage == .done && k.d.cards["id-DISP0001"]?.stage == .done && k.d.cards["id-OPEN0001"]?.stage == .dropped && k.d.cards["id-MOVE0001"] == nil)
    }

    @Test("F4 works out the status from the cards") func status() {
        var k = Desk()
        _ = k.make()
        var now = k.status(); #expect(now == .planned)
        k.put("AAAA1111", "Backlog"); k.put("BBBB2222", "To Do"); k.put("ROLL0001", "Backlog")
        now = k.status(); #expect(now == .planned)
        k.put("AAAA1111", "Building", phase: .building)
        now = k.status(); #expect(now == .inProgress)
        k.put("AAAA1111", "Needs Sergio", phase: .asking)
        now = k.status(); #expect(now == .inProgress) // the other one can still start
        k.put("BBBB2222", "Needs Sergio", phase: .approval)
        now = k.status(); #expect(now == .waitingForYou && k.d.progress.needYou == 2)
        k.put("AAAA1111", "Done", phase: .done); k.put("BBBB2222", "Done", phase: .done)
        now = k.status(); #expect(now == .rollingOut)
        k.put("ROLL0001", "Needs Sergio", phase: .asking)
        now = k.status(); #expect(now == .waitingForYou)
        k.put("ROLL0001", "Done")
        now = k.status(); #expect(now == .ready && k.d.progress.done == 3 && k.d.progress.all == 3)
        k.put("CCCC3333", "Discarded")
        now = k.status(); #expect(now == .ready)
        k.put("DDDD4444", "Backlog")
        now = k.status(); #expect(now == .inProgress)
    }

    @Test("F5 knows which cards can move") func moving() {
        func stage(_ list: String, desc: String = "", phase: Phase? = nil, repos: Set<String>? = ["acme/storefront"], dep: String? = nil) -> CardStage? {
            var k = Desk(); k.repos = repos
            if let dep { k.put("DEPS0001", dep, feature: "") }
            k.put("AAAA1111", list, desc: desc, phase: phase)
            return k.board.first { $0.id == "id-AAAA1111" }?.seen.stage
        }
        for p in [Phase.starting, .building, .ci, .verifying, .deciding, .waiting] { #expect(stage("Building", phase: p) == .moving, "\(p)") }
        #expect(stage("Building", phase: .stopped) == .resting && stage("Building") == .resting && stage("Backlog") == .resting)
        #expect(stage("Ready") == .moving && stage("To Do") == .moving && stage("Ready", repos: []) == .resting && stage("To Do", repos: nil) == .moving)
        #expect(stage("Needs Sergio", phase: .asking) == .needsYou && stage("Needs Sergio") == .needsYou)
        let needs = "Depends on: D1 DEPS0001 merged"
        #expect(stage("To Do", desc: needs, dep: "Done") == .moving && stage("To Do", desc: needs, dep: "Building") == .resting && stage("To Do", desc: needs) == .resting)
    }

    @Test("F6 is never ready without its rollout card") func rollout() {
        var k = Desk()
        k.put("AAAA1111", "Done")
        _ = k.make(rollout: nil)
        var now = k.status(); #expect(now == .inProgress && k.d.hints.contains { $0.contains("rollout") })
        _ = k.make(rollout: "ELSE0001")
        now = k.status(); #expect(now == .inProgress && !k.d.hints.isEmpty)
        k.put("ROLL0001", "Discarded"); _ = k.make()
        now = k.status(); #expect(now == .inProgress && !k.d.hints.isEmpty)
        k.put("ROLL0001", "Done")
        now = k.status(); #expect(now == .ready && k.d.hints.isEmpty)
    }

    @Test("F7 announces it once each time it becomes ready") func announce() throws {
        var k = Desk()
        k.put("AAAA1111", "Done"); k.put("ROLL0001", "Building", phase: .building)
        _ = k.make()
        var found = k.look(); #expect(found.isEmpty)
        k.put("ROLL0001", "Done")
        found = k.look(); #expect(found == ["d"])
        k.book = try JSONDecoder().decode(DeliverableBook.self, from: JSONEncoder().encode(k.book))
        found = k.look(); #expect(found.isEmpty)
        k.put("BBBB2222", "Ready")
        found = k.look(); #expect(found.isEmpty && k.d.status == .inProgress && k.d.hints.contains { $0.contains("1 ") })
        k.put("BBBB2222", "Done")
        found = k.look(); #expect(found == ["d"])
        var old = Desk()
        old.put("ROLL0001", "Done"); _ = old.make()
        found = old.look(); #expect(found.isEmpty && old.d.status == .ready) // it was complete before he described it
    }

    @Test("F8 an accepted one stays accepted") func accepted() {
        var k = Desk()
        k.put("AAAA1111", "Building", phase: .building); _ = k.make()
        k.book.accept("d", now: noon)
        #expect(k.d.status == .inProgress) // only what is ready can be accepted
        k.put("AAAA1111", "Done"); k.put("ROLL0001", "Done"); _ = k.look()
        k.book.accept("d", now: noon)
        #expect(k.d.status == .accepted && k.d.acceptedAt == noon && k.d.hints.isEmpty)
        k.put("BBBB2222", "Ready"); let found = k.look()
        #expect(found.isEmpty && k.d.status == .accepted && k.d.hints.contains { $0.contains("1 new card") })
        k.book.reopen("d")
        #expect(k.d.status == .inProgress && k.d.acceptedAt == nil)
    }

    @Test("F9 a problem waits for a new card") func complaint() {
        var k = Desk()
        k.put("ROLL0001", "Done"); _ = k.make()
        k.book.complain("d", "  ")
        #expect(k.d.status == .ready)
        k.book.complain("d", "The bar stops at 90%")
        var found = k.look()
        #expect(found.isEmpty && k.d.status == .inProgress && k.d.complaint?.text == "The bar stops at 90%" && k.d.hints.contains { $0.contains("fix card") })
        k.put("FIXX0001", "Ready")
        found = k.look(); #expect(found.isEmpty && !k.d.hints.contains { $0.contains("fix card") } && k.d.complaint != nil)
        k.put("FIXX0001", "Discarded") // a dropped one fixes nothing
        found = k.look(); #expect(found.isEmpty && k.d.status == .inProgress)
        k.put("FIXX0001", "Done")
        found = k.look(); #expect(found == ["d"] && k.d.status == .ready && k.d.complaint == nil)
    }

    @Test("F10 reads back what it wrote, and older files") func stored() throws {
        var k = Desk()
        k.put("ROLL0001", "Done"); _ = k.make(); k.book.setFeature("PI-9", card: "x"); k.book.complain("d", "no")
        #expect(try JSONDecoder().decode(DeliverableBook.self, from: JSONEncoder().encode(k.book)) == k.book && !k.book.deliverables.isEmpty)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(DeliverableBook.self, from: json("{\"deliverables\":3}")) }
        #expect(Deliverable(project: "", feature: "", name: "", link: "https://app.example.com/x?a=1").url?.host == "app.example.com")
        for bad in ["", "app", "javascript:alert(1)", "file:///etc/passwd", "https://", "ftp://example.com"] { #expect(Deliverable(project: "", feature: "", name: "", link: bad).url == nil, "\(bad)") }
    }

    @Test("S1 entrega antiga sem singlePR segue no fluxo de hoje") func oldDeliverableHasNoSinglePR() throws {
        let old = json(#"{"id":"d","project":"Storefront","feature":"PI-33","name":"Background upload","promise":"","steps":"","link":"","suggested":[],"cards":{},"finishTried":false,"announced":false}"#)
        let d = try JSONDecoder().decode(Deliverable.self, from: old)
        #expect(d.singlePR == nil && !d.isSinglePR && d.singlePRs.isEmpty)
    }

    @Test("S1 singlePR e singlePRs ida e volta") func singlePRRoundTrip() throws {
        var d = Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "Background upload")
        d.singlePR = true
        d.singlePRs = ["acme/storefront": URL(string: "https://github.com/acme/storefront/pull/7")!]
        let back = try JSONDecoder().decode(Deliverable.self, from: JSONEncoder().encode(d))
        #expect(back == d && back.isSinglePR && back.singlePRs["acme/storefront"]?.absoluteString == "https://github.com/acme/storefront/pull/7")
    }
}
