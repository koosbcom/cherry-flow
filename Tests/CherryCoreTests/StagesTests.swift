import Foundation
import Testing
@testable import CherryCore

// Step 8, Part E (R170–R174): a deliverable in up to three stages, local, dev and prod, each approved by Sergio before the next.

private let settings = ProjectSettings(stages: [.local, .dev, .prod], devName: "staging", devURL: "https://staging.example.com", prodName: "production", prodURL: "https://example.com")

private func staged(skipDev: Bool = false) -> Deliverable {
    var choices = defaultStageChoices(settings)
    if skipDev { choices[1] = StageChoice(kind: .dev, on: false, reason: "Nothing on staging uses it") }
    let draft = DeliverableDraft(feature: "Saved cart", name: "Saved cart", promise: "People find their cart again.", stages: choices)
    return Deliverable(draft: draft, project: "Storefront", rollout: nil, estimate: nil, at: noon,
                       stageCards: [.local: "CF-10", .dev: "CF-12", .prod: "CF-13"], settings: settings)
}

/// Board cards of the feature: the build card CF-9, the stage cards and any fix card, at the given stages.
private func board(_ stages: [String: CardStage]) -> [FeatureCard] {
    stages.sorted { $0.key < $1.key }.map { id, stage in
        FeatureCard(id: id, project: "Storefront", feature: "Saved cart", seen: SeenCard(title: id, shortLink: id, stage: stage, started: stage != .resting))
    }
}
private func bookOf(_ d: Deliverable) -> DeliverableBook {
    var b = DeliverableBook(); _ = b.save(d, board: [], dispatcher: DispatcherData()); return b
}

@Suite struct StagesTests {
    @Test("R170 a staged deliverable holds its chosen stages in order, a dropped default kept as skipped with its reason") func stagesInOrder() {
        let d = staged(skipDev: true)
        #expect(d.stages.map(\.kind) == [.local, .dev, .prod])
        #expect(d.stages.map(\.decided) == [nil, .skipped, nil])
        #expect(d.stages[1].reason == "Nothing on staging uses it")
        #expect(d.stages[0].card == "CF-10" && d.stages[1].card == nil)
        #expect(d.stages[1].environment == "staging")
        #expect(d.hints.contains("Dev skipped: Nothing on staging uses it"))
    }

    @Test("R171 a deliverable saved before step 8 has no stages and keeps its single rollout") func oldFiles() throws {
        let old = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart", rollout: "CF-3")
        var raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        raw["stages"] = nil
        let back = try JSONDecoder().decode(Deliverable.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(back.stages.isEmpty && back.rollout == "CF-3")
    }

    @Test("R171 a stage card that asks him makes it Ready, worded for that stage") func readyPerStage() {
        var book = bookOf(staged())
        _ = book.look(board(["CF-9": .done, "CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        var d = book.deliverables[0]
        #expect(d.status == .ready)
        #expect(d.stageLine == "Ready to try locally")
        #expect(d.awaiting?.kind == .local)
        book.approveStage(d.id, pins: ["acme/storefront@abc1234"], link: "http://localhost:3000", now: noon)
        d = book.deliverables[0]
        #expect(d.stages[0].decided == .approved && d.stages[0].pins == ["acme/storefront@abc1234"] && d.acceptedAt == nil)
        _ = book.look(board(["CF-9": .done, "CF-10": .done, "CF-12": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
        #expect(book.deliverables[0].stageLine == "Ready on staging")
    }

    @Test("R171 approving the last chosen stage accepts the deliverable") func lastAccepts() {
        var book = bookOf(staged(skipDev: true))
        _ = book.look(board(["CF-9": .done, "CF-10": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
        book.approveStage(book.deliverables[0].id, pins: ["acme/storefront@abc1234"], link: nil, now: noon)
        _ = book.look(board(["CF-9": .done, "CF-10": .done, "CF-13": .needsYou]), dispatcher: DispatcherData())
        #expect(book.deliverables[0].stageLine == "Ready in production")
        book.approveStage(book.deliverables[0].id, pins: ["acme/storefront@abc1234"], link: nil, now: noon.addingTimeInterval(60))
        #expect(book.deliverables[0].status == .accepted && book.deliverables[0].acceptedAt == noon.addingTimeInterval(60))
    }

    @Test("R172 nothing is approved unless a stage is waiting for him") func approveOnlyWhenAsked() {
        var book = bookOf(staged())
        _ = book.look(board(["CF-9": .moving, "CF-10": .resting, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        book.approveStage(book.deliverables[0].id, pins: [], link: nil, now: noon)
        #expect(book.deliverables[0].stages.allSatisfy { $0.decided == nil })
    }

    @Test("R173 a rejection waits for a fix card; once it is done every stage starts again in a new round") func rejectRestart() {
        var book = bookOf(staged())
        let id = book.deliverables[0].id
        _ = book.look(board(["CF-9": .done, "CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        book.approveStage(id, pins: ["acme/storefront@abc1234"], link: nil, now: noon)
        _ = book.look(board(["CF-9": .done, "CF-10": .done, "CF-12": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
        book.rejectStage(id, text: "The cart is empty on staging", now: noon)
        var d = book.deliverables[0]
        #expect(d.stages[1].decided == .rejected && d.stages[1].reason == "The cart is empty on staging")
        #expect(d.complaint?.text == "The cart is empty on staging" && d.status == .inProgress && !d.needsRestart)
        _ = book.look(board(["CF-9": .done, "CF-10": .done, "CF-12": .needsYou, "CF-13": .resting, "CF-20": .moving]), dispatcher: DispatcherData())
        #expect(!book.deliverables[0].needsRestart)
        _ = book.look(board(["CF-9": .done, "CF-10": .done, "CF-12": .needsYou, "CF-13": .resting, "CF-20": .done]), dispatcher: DispatcherData())
        #expect(book.deliverables[0].needsRestart)
        #expect(book.deliverables[0].staleStageCards == ["CF-12", "CF-13"])
        book.restartStages(id, cards: [.local: "CF-21", .dev: "CF-22", .prod: "CF-23"])
        d = book.deliverables[0]
        #expect(d.stages.map(\.round) == [2, 2, 2] && d.stages.map(\.card) == ["CF-21", "CF-22", "CF-23"])
        #expect(d.stages.allSatisfy { $0.decided == nil } && d.complaint == nil && !d.needsRestart)
        #expect(d.history.map(\.decided) == [.void, .void])
    }

    @Test("R182 his answer to a stage card: approve with the pins, or reject with what is wrong") func answers() {
        #expect(stageApprovalAnswer(pins: ["acme/a@abc1234", "acme/b@def5678"]) == "approve\nApproved pins:\nacme/a@abc1234\nacme/b@def5678")
        #expect(stageRejectAnswer("The cart is empty\non staging") == "reject: The cart is empty on staging")
        let note = "Link: http://localhost:3000\nSteps: open it\nPinned: acme/a@abc1234\nPinned: acme/b@def5678\nEvidence: S1 passed"
        #expect(pinsIn(note) == ["acme/a@abc1234", "acme/b@def5678"])
        #expect(stageLinkIn(note) == "http://localhost:3000")
    }

    @Test("R174 project defaults: missing means production only; they round-trip") func defaults() throws {
        #expect(defaultStageChoices(nil).map(\.on) == [false, false, true])
        #expect(defaultStageChoices(settings).map(\.kind) == [.local, .dev, .prod])
        var book = ProjectBook(); book.projects["Storefront"] = settings
        #expect(try JSONDecoder().decode(ProjectBook.self, from: JSONEncoder().encode(book)) == book)
    }
}
