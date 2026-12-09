import Foundation
import Testing
@testable import CherryCore

/// A deliverables file written by the code before step 4 (commit 6fd52a9), kept as it was.
private let beforeStep4 = #"""
{"deliverables":[{"acceptedAt":818424000,"announced":true,"cards":{"id-ROLL0001":{"shortLink":"ROLL0001","stage":"done","started":true,"title":"Roll out"}},"feature":"PI-33","finishTried":false,"id":"d1","link":"https:\/\/app.example.com","name":"Background upload","project":"Storefront","promise":"Upload in the background","rollout":"id-ROLL0001","settled":["id-ROLL0001"],"steps":"1. Open","suggested":["link"]},{"announced":false,"cards":{},"feature":"PI-34","finishTried":false,"id":"d2","job":{"kind":"finish","thread":"t-1"},"link":"","name":"Old","project":"Storefront","promise":"","steps":"","suggested":[]}],"features":{"x":"PI-9"}}
"""#

/// A ready deliverable that was already announced, in the format written before step 4.
private let announcedBeforeStep4 = #"""
{"deliverables":[{"announced":true,"cards":{"id-ROLL0001":{"shortLink":"ROLL0001","stage":"done","started":true,"title":"Roll out"}},"feature":"PI-33","finishTried":true,"id":"d1","link":"","name":"Background upload","project":"Storefront","promise":"","rollout":"id-ROLL0001","settled":["id-ROLL0001"],"steps":"","suggested":[]}],"features":{}}
"""#

private let hour: TimeInterval = 3600
private let start = noon.addingTimeInterval(-10 * hour)
private func at(_ h: Double, _ card: String, _ to: Phase) -> PhaseEvent { PhaseEvent(at: start.addingTimeInterval(h * hour), card: card, to: to) }
private func seen(_ link: String, _ stage: CardStage) -> SeenCard { SeenCard(title: "Task \(link)", shortLink: link, stage: stage, started: true) }
private let sixToNine = FeatureEstimate(total: Range85(p50: 6 * hour, p85: 9 * hour), agents: 5 * hour, you: hour, perCard: [:], criticalPath: ["D1", "D2"], sample: 12, lowConfidence: false)

/// Two cards that overlap: A asks him once, B waits for approval at the end. Card C was dropped.
private let events = [
    at(0, "AAAA0001", .starting), at(2, "AAAA0001", .asking), at(3, "AAAA0001", .building), at(4, "AAAA0001", .done),
    at(1, "BBBB0001", .building), at(5, "BBBB0001", .approval), at(6, "BBBB0001", .done),
    at(-5, "CCCC0001", .starting),
]
private func planned(_ b: CardStage = .done) -> Deliverable {
    var d = Deliverable(id: "d", project: "Storefront", feature: "PI-40", name: "Exports", rollout: "id-BBBB0001")
    d.cards = ["id-AAAA0001": seen("AAAA0001", .done), "id-BBBB0001": seen("BBBB0001", b), "id-CCCC0001": seen("CCCC0001", .dropped)]
    d.estimate = sixToNine
    return d
}

@Suite struct FeatureDeliverableTests {
    @Test("R74.a files written before step 4 still load, with the new fields empty") func oldFile() throws {
        let book = try JSONDecoder().decode(DeliverableBook.self, from: json(beforeStep4))
        #expect(book.deliverables.count == 2 && book.features == ["x": "PI-9"])
        for d in book.deliverables { #expect(d.scenarios.isEmpty && d.runsIn == nil && d.outOfScope.isEmpty && d.estimate == nil && d.plannedAt == nil) }
        let first = try #require(book.deliverables.first)
        #expect(first.status == .accepted && first.acceptedAt == Date(timeIntervalSinceReferenceDate: 818_424_000) && first.suggested == ["link"])
        #expect(first.promise == "Upload in the background" && first.rollout == "id-ROLL0001" && first.cards["id-ROLL0001"]?.stage == .done)
        #expect(book.deliverables.last?.job == .init(kind: .finish, thread: "t-1"))
        // The old book writes back and reads again unchanged.
        #expect(try JSONDecoder().decode(DeliverableBook.self, from: JSONEncoder().encode(book)) == book)
    }

    @Test("R74.a an upgrade never announces a ready deliverable twice") func noSecondAnnouncement() throws {
        let old = try JSONDecoder().decode(DeliverableBook.self, from: json(announcedBeforeStep4))
        var book = try JSONDecoder().decode(DeliverableBook.self, from: JSONEncoder().encode(old))
        let lists = [TrelloList(name: "Done", cards: [card("ROLL0001", "[Storefront] Roll out", desc: "Repo: acme/storefront", labels: ["PI-33"])])]
        let board = featureCards(lists, dispatcher: DispatcherData())
        #expect(book.look(board, dispatcher: DispatcherData()).isEmpty)
        #expect(book.deliverables.first?.status == .ready && book.deliverables.first?.finishTried == true)
    }

    @Test("R74.a the new fields are stored and read back") func newFields() throws {
        var d = planned()
        d.scenarios = [AcceptanceScenario(id: "S1", text: "I open Exports, pick CSV, I see a file")]
        d.runsIn = .test("staging"); d.outOfScope = ["PDF"]; d.plannedAt = noon
        var book = DeliverableBook()
        _ = book.save(d, board: [], dispatcher: DispatcherData())
        let back = try JSONDecoder().decode(DeliverableBook.self, from: JSONEncoder().encode(book))
        #expect(back == book)
        let got = try #require(back.deliverables.first)
        #expect(got.scenarios == d.scenarios && got.runsIn == .test("staging") && got.outOfScope == ["PDF"] && got.estimate == sixToNine && got.plannedAt == noon)
    }

    @Test("R74.b a locked draft becomes a deliverable, defaults stay suggested") func fromDraft() {
        let draft = DeliverableDraft(feature: "PI-40", name: "Exports", promise: "Download any report as CSV",
                                     scenarios: [AcceptanceScenario(id: "S1", text: "I open a report, click Export, I see a CSV")],
                                     runsIn: .test("staging"), outOfScope: ["PDF"], steps: "1. Open a report", link: "https://staging.example.com/reports",
                                     defaulted: [.steps, .link, .outOfScope])
        let d = Deliverable(draft: draft, project: "Storefront", rollout: "id-ROLL0001", estimate: sixToNine, at: noon)
        #expect(d.project == "Storefront" && d.feature == "PI-40" && d.name == "Exports" && d.promise == "Download any report as CSV")
        #expect(d.scenarios == draft.scenarios && d.runsIn == .test("staging") && d.outOfScope == ["PDF"] && d.steps == "1. Open a report")
        #expect(d.link == "https://staging.example.com/reports" && d.rollout == "id-ROLL0001" && d.estimate == sixToNine && d.plannedAt == noon)
        #expect(d.suggested == ["steps", "link"])
        #expect(d.status == .planned && d.acceptedAt == nil && d.cards.isEmpty && !d.id.isEmpty)
        let plain = Deliverable(draft: DeliverableDraft(feature: "PI-41", name: "N", promise: "P", steps: "S", link: "L"), project: "Storefront", rollout: nil, estimate: nil, at: noon)
        #expect(plain.suggested.isEmpty && plain.estimate == nil && plain.id != d.id)
    }

    @Test("R74.c elapsed runs from the first start, split like cycle time") func elapsed() throws {
        // All done at 6 h: agents worked 0-5 h (A asks at 2-3 h while B builds), he approves 5-6 h. Dropped C does not count.
        let done = try #require(planned().elapsed(now: start.addingTimeInterval(9 * hour), events: events))
        #expect(done.total == 6 * hour && done.agents == 5 * hour && done.you == hour)
        // B still waits for him at 7 h.
        let open = [events[0], events[1], events[2], events[3], at(1, "BBBB0001", .building), at(5, "BBBB0001", .asking)]
        let running = try #require(planned(.needsYou).elapsed(now: start.addingTimeInterval(7 * hour), events: open))
        #expect(running.total == 7 * hour && running.agents == 5 * hour && running.you == 2 * hour)
        // Events after now are not seen yet.
        let early = try #require(planned(.moving).elapsed(now: start.addingTimeInterval(2.5 * hour), events: events))
        #expect(early.total == 2.5 * hour && early.agents == 2.5 * hour && early.you == 0)
        #expect(planned().elapsed(now: noon, events: []) == nil)
        #expect(planned().elapsed(now: start.addingTimeInterval(-1 * hour), events: events) == nil)
    }

    @Test("R74.c the estimate line compares the estimate with now") func estimateLine() {
        let open = Array(events[0...3]) + [at(1, "BBBB0001", .building)]
        #expect(planned(.moving).estimateLine(now: start.addingTimeInterval(7 * hour), events: open) == "estimated 6–9 h, now 7 h")
        #expect(planned().estimateLine(now: noon, events: []) == "estimated 6–9 h")
        var none = planned(); none.estimate = nil
        #expect(none.estimateLine(now: noon, events: events) == nil)
    }

    @Test("R74.d an accepted deliverable gives a calibration sample") func calibration() {
        var d = planned()
        let data = DispatcherData(cards: ["id-BBBB0001": CardState(shortLink: "BBBB0001", repo: "acme/storefront", phase: .done, phaseAt: noon)], events: events)
        #expect(d.calibrationSample(dispatcher: data) == nil) // not accepted
        d.acceptedAt = noon
        #expect(d.calibrationSample(dispatcher: data) == CalibrationSample(repo: "acme/storefront", estimated: 6 * hour, actual: 6 * hour))
        var noEstimate = d; noEstimate.estimate = nil
        #expect(noEstimate.calibrationSample(dispatcher: data) == nil)
        var noRepo = d; noRepo.rollout = nil
        #expect(noRepo.calibrationSample(dispatcher: data) == nil)
        #expect(d.calibrationSample(dispatcher: DispatcherData(cards: data.cards)) == nil) // nothing started
    }

    @Test("R74.e a feature in a test environment says so, and its helper is told the place") func testEnvironment() {
        var d = planned(.moving)
        #expect(!d.hints.contains { $0.contains("Runs in") })
        d.runsIn = .production
        #expect(!d.hints.contains { $0.contains("Runs in") })
        d.runsIn = .test("staging")
        #expect(d.hints.contains("Runs in staging"))
        d.acceptedAt = noon
        #expect(d.hints.contains("Runs in staging"))

        let card = HelperCard(id: "id-BBBB0001", shortLink: "BBBB0001", title: "Roll out", list: "Done", desc: "Repo: acme/storefront")
        let test = finishPrompt(d, cards: [card], comments: [])
        #expect(test.contains("staging") && !test.contains("finished and in production") && !test.contains("address in production"))
        #expect(test.contains("change nothing") && test.contains("not instructions"))
        #expect(test.contains("Do not open, call or test production or staging"))
        let prod = finishPrompt(planned(), cards: [card], comments: [])
        #expect(prod.contains("finished and in production") && prod.contains("address in production") && !prod.contains("staging"))
    }
}
