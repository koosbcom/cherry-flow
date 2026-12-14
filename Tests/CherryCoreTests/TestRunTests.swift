import Foundation
import Testing
@testable import CherryCore

// Step 12, part A: his results per scenario, what they add up to, the reset on new pins, and the reports they make.

private let runSettings = ProjectSettings(stages: [.local, .dev, .prod], devName: "staging", prodName: "production")
private let runScenarios = [AcceptanceScenario(id: "S1", text: "I add a lamp, reload, and the lamp is still in the cart."),
                            AcceptanceScenario(id: "S2", text: "I open the shop on the iPad and see the same cart."),
                            AcceptanceScenario(id: "S3", text: "I empty the cart and it stays empty.")]

/// A staged deliverable whose dev stage (staging, CF-12) waits for him.
private func devWaiting() -> DeliverableBook {
    let draft = DeliverableDraft(feature: "Saved cart", name: "Saved cart", promise: "People find their cart again.", scenarios: runScenarios,
                                 steps: "Open the shop", stages: defaultStageChoices(runSettings))
    let d = Deliverable(draft: draft, project: "Storefront", rollout: nil, estimate: nil, at: noon,
                        stageCards: [.local: "CF-10", .dev: "CF-12", .prod: "CF-13"], settings: runSettings)
    var b = DeliverableBook(); _ = b.save(d, board: [], dispatcher: DispatcherData())
    func board(_ s: [String: CardStage]) -> [FeatureCard] {
        s.sorted { $0.key < $1.key }.map { FeatureCard(id: $0.key, project: "Storefront", feature: "Saved cart", seen: SeenCard(title: $0.key, shortLink: $0.key, stage: $0.value, started: true)) }
    }
    _ = b.look(board(["CF-9": .done, "CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
    b.approveStage(b.deliverables[0].id, pins: ["acme/cherry-flow@1111111"], link: nil, now: noon)
    _ = b.look(board(["CF-9": .done, "CF-10": .done, "CF-12": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
    return b
}
private let devNote = """
Builder | CARD NOTE:
Builder | Link: https://staging.example.com/cart
Builder | Steps: 1. Open the cart 2. Add a lamp
Builder | Pinned: acme/cherry-flow@abc1234aaaa
Builder | Try: S1: add a lamp, then reload
Builder | Expect: S1: the lamp stays in the cart
"""
private func plan(_ b: DeliverableBook, _ note: String = devNote) -> TestPlan { testPlan(b.deliverables[0], note: parseStageNote(note)) }
private func check(_ b: DeliverableBook, _ s: String) -> ScenarioCheck? { b.deliverables[0].testRun?.checks.first { $0.scenario == s } }

@Suite struct TestRunTests {
    @Test("outcome: no run is untested; one failure wins; then untested; then couldn't try; else all work") func outcomes() {
        let p = TestPlan(phase: .testing, items: runScenarios.map { TestPlan.Item(id: $0.id, text: $0.text) })
        #expect(testOutcome(nil, plan: p) == .untested(["S1", "S2", "S3"]))
        func run(_ r: [ScenarioResult], extra: [ScenarioCheck] = []) -> TestRun {
            TestRun(stage: nil, checks: zip(["S1", "S2", "S3"], r).map { ScenarioCheck(scenario: $0.0, result: $0.1) } + extra)
        }
        #expect(testOutcome(run([.works, .doesntWork, .notTested]), plan: p) == .someDontWork(["S2"]))
        #expect(testOutcome(run([.doesntWork, .couldntTry, .doesntWork]), plan: p) == .someDontWork(["S1", "S3"]))
        #expect(testOutcome(run([.works, .couldntTry, .notTested]), plan: p) == .untested(["S3"]))
        #expect(testOutcome(run([.works, .couldntTry, .couldntTry]), plan: p) == .someCouldntTry(["S2", "S3"]))
        #expect(testOutcome(run([.works, .works, .works], extra: [ScenarioCheck(scenario: "S9", result: .doesntWork)]), plan: p) == .allWork)
        // A check missing from the run counts as Not tested.
        #expect(testOutcome(run([.works, .works]), plan: p) == .untested(["S3"]))
    }

    @Test("record starts the run for the plan's stage, round and pins, one check per scenario, and ignores what is not testing") func record() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        b.record(id, scenario: "S9", result: .works, saw: "", plan: p, now: noon)
        #expect(b.deliverables[0].testRun == nil)
        b.record(id, scenario: "S2", result: .doesntWork, saw: "  The cart is empty on the iPad.\n", plan: p, now: noon)
        let run = b.deliverables[0].testRun
        #expect(run?.stage == .dev && run?.round == 1 && run?.pins == ["acme/cherry-flow@abc1234aaaa"])
        #expect(run?.checks.map(\.scenario) == ["S1", "S2", "S3"])
        #expect(check(b, "S2") == ScenarioCheck(scenario: "S2", result: .doesntWork, saw: "The cart is empty on the iPad.", at: noon))
        #expect(check(b, "S1")?.result == .notTested)
        let preview = TestPlan(phase: .preview(place: "in production"), stage: .prod, items: p.items)
        b.record(id, scenario: "S1", result: .works, saw: "", plan: preview, now: noon)
        #expect(check(b, "S1")?.result == .notTested)
    }

    @Test("works clears what he saw and his screenshots; doesn't work keeps them") func clearing() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        b.setScreenshots(id, scenario: "S1", paths: ["/shots/a.png", "/shots/a.png", "/shots/b.png"], plan: p)
        b.record(id, scenario: "S1", result: .doesntWork, saw: "Empty cart", plan: p, now: noon)
        #expect(check(b, "S1")?.screenshots == ["/shots/a.png", "/shots/b.png"] && check(b, "S1")?.saw == "Empty cart")
        b.record(id, scenario: "S1", result: .works, saw: "ignored", plan: p, now: noon.addingTimeInterval(60))
        #expect(check(b, "S1") == ScenarioCheck(scenario: "S1", result: .works, at: noon.addingTimeInterval(60)))
        b.record(id, scenario: "S2", result: .couldntTry, saw: "The iPad is not here", plan: p, now: noon)
        b.setScreenshots(id, scenario: "S2", paths: ["/shots/c.png"], plan: p)
        #expect(check(b, "S2")?.screenshots == ["/shots/c.png"] && check(b, "S2")?.saw == "The iPad is not here")
    }

    @Test("endTestRun forgets the run, so a send back without stages does not show old failures on the next ready plan") func ended() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        b.record(id, scenario: "S1", result: .doesntWork, saw: "Empty cart", plan: p, now: noon)
        #expect(b.deliverables[0].testRun != nil)
        b.endTestRun(id)
        #expect(b.deliverables[0].testRun == nil)
        b.endTestRun("nobody")
        #expect(b.deliverables.count == 1)
    }

    @Test("a run of another stage or round is replaced on the next result") func replaced() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        b.change(id) { $0.testRun = TestRun(stage: .local, round: 1, pins: ["acme/cherry-flow@1111111"], checks: [ScenarioCheck(scenario: "S1", result: .works)]) }
        #expect(testOutcome(b.deliverables[0].testRun, plan: p) == .untested(["S1", "S2", "S3"]))
        b.record(id, scenario: "S3", result: .works, saw: "", plan: p, now: noon)
        #expect(b.deliverables[0].testRun?.stage == .dev && check(b, "S1")?.result == .notTested && check(b, "S3")?.result == .works)
    }

    @Test("decision 6: new pins send every result back to Not tested and say why; the same pins keep them") func reset() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        b.record(id, scenario: "S1", result: .works, saw: "", plan: p, now: noon)
        b.record(id, scenario: "S2", result: .doesntWork, saw: "Empty", plan: p, now: noon)
        let done1 = b.syncTestRun(id, plan: p)
        #expect(!done1)
        #expect(check(b, "S1")?.result == .works)
        let newer = plan(b, devNote.replacingOccurrences(of: "abc1234aaaa", with: "def5678bbbb"))
        let done2 = b.syncTestRun(id, plan: newer)
        #expect(done2)
        let run = b.deliverables[0].testRun
        #expect(run?.pins == ["acme/cherry-flow@def5678bbbb"])
        #expect(run?.checks.allSatisfy { $0 == ScenarioCheck(scenario: $0.scenario) } == true)
        #expect(run?.resetBecause == "The agent posted new commits (cherry-flow@abc1234 → cherry-flow@def5678). Your earlier results were for the old ones.")
        // The next result clears the line.
        b.record(id, scenario: "S1", result: .works, saw: "", plan: newer, now: noon)
        #expect(b.deliverables[0].testRun?.resetBecause == nil)
        // A note without pins does not reset.
        let done3 = b.syncTestRun(id, plan: plan(b, "Link: https://staging.example.com"))
        #expect(!done3)
        #expect(check(b, "S1")?.result == .works)
    }

    @Test("a run started before the note had pins resets once pins appear") func pinsAppear() {
        var b = devWaiting()
        let id = b.deliverables[0].id
        let bare = plan(b, "Link: https://staging.example.com")
        b.record(id, scenario: "S1", result: .works, saw: "", plan: bare, now: noon)
        #expect(b.deliverables[0].testRun?.pins == [])
        let done4 = b.syncTestRun(id, plan: plan(b))
        #expect(done4)
        #expect(check(b, "S1")?.result == .notTested && b.deliverables[0].testRun?.pins == ["acme/cherry-flow@abc1234aaaa"])
        #expect(b.deliverables[0].testRun?.resetBecause?.isEmpty == false)
    }

    @Test("sync follows new and removed scenarios without resetting") func scenariosChange() {
        var b = devWaiting()
        let id = b.deliverables[0].id
        b.record(id, scenario: "S2", result: .works, saw: "", plan: plan(b), now: noon)
        b.keepScenarios(id, [runScenarios[1], AcceptanceScenario(id: "S4", text: "I share the cart.")])
        let done5 = b.syncTestRun(id, plan: plan(b))
        #expect(!done5)
        #expect(b.deliverables[0].testRun?.checks.map(\.scenario) == ["S2", "S4"])
        #expect(check(b, "S2")?.result == .works && check(b, "S4")?.result == .notTested)
    }

    @Test("decision 4: approve without needs only couldn't-try left and a reason; any change clears it") func approveWithout() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        let done6 = b.approveWithout(id, reason: "No iPad", plan: p)
        #expect(!done6)
        b.record(id, scenario: "S1", result: .works, saw: "", plan: p, now: noon)
        b.record(id, scenario: "S2", result: .couldntTry, saw: "The iPad is not here", plan: p, now: noon)
        let done7 = b.approveWithout(id, reason: "No iPad", plan: p)
        #expect(!done7) // S3 not tested
        b.record(id, scenario: "S3", result: .works, saw: "", plan: p, now: noon)
        let done8 = b.approveWithout(id, reason: "   ", plan: p)
        #expect(!done8)
        let done9 = b.approveWithout(id, reason: " The iPad is at the office. ", plan: p)
        #expect(done9)
        #expect(b.deliverables[0].testRun?.approvedWithout == "The iPad is at the office.")
        #expect(resultsLine(b.deliverables[0].testRun!, plan: p) == "S1 works, S2 couldn't try (The iPad is not here), S3 works. Approved without S2: The iPad is at the office.")
        b.record(id, scenario: "S3", result: .doesntWork, saw: "Empty", plan: p, now: noon)
        #expect(b.deliverables[0].testRun?.approvedWithout == nil)
        let done10 = b.approveWithout(id, reason: "No iPad", plan: p)
        #expect(!done10)
    }

    @Test("the results line: one clause per scenario, what he saw cut to 80 characters") func line() {
        let p = TestPlan(phase: .testing, items: ["S1", "S2", "S3", "S4"].map { TestPlan.Item(id: $0, text: "") })
        let long = String(repeating: "The cart shows nothing. ", count: 6)
        let run = TestRun(stage: .dev, checks: [ScenarioCheck(scenario: "S1", result: .works), ScenarioCheck(scenario: "S2", result: .doesntWork, saw: long),
                                                ScenarioCheck(scenario: "S3", result: .couldntTry), ScenarioCheck(scenario: "S9", result: .works)])
        let text = resultsLine(run, plan: p)
        let cut = String(long.prefix(79)).trimmingCharacters(in: .whitespaces) + "…"
        #expect(text == "S1 works, S2 doesn't work (\(cut)), S3 couldn't try, S4 not tested.")
        #expect(cut.count <= 80)
    }

    @Test("decision 8: the failure report names stage, round, pins, steps, expected, what he saw and the screenshots") func report() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        b.record(id, scenario: "S1", result: .doesntWork, saw: "After the reload the cart is empty.", plan: p, now: noon)
        b.setScreenshots(id, scenario: "S1", paths: ["/shots/s1-a.png", "/shots/s1-b.png"], plan: p)
        b.record(id, scenario: "S2", result: .works, saw: "", plan: p, now: noon)
        b.record(id, scenario: "S3", result: .couldntTry, saw: "No second account", plan: p, now: noon)
        let d = b.deliverables[0]
        #expect(failureReport(d, run: d.testRun!, plan: p) == """
        1 of 3 scenarios don't work on staging (round 1), testing cherry-flow@abc1234.

        S1: I add a lamp, reload, and the lamp is still in the cart.
        Steps given: 1. Open the cart 2. Add a lamp
        Try: add a lamp, then reload
        Expected: the lamp stays in the cart
        Sergio saw: After the reload the cart is empty.
        Screenshots: /shots/s1-a.png, /shots/s1-b.png

        Works: S2. Not tried: S3 (couldn't try: No second account).
        """)
    }

    @Test("the failure report without stages, with Haiku's line as the expected result") func reportNoStages() {
        var d = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart", steps: "Open the shop", rollout: "CF-3")
        d.scenarios = Array(runScenarios.prefix(2)); d.runsIn = .test("qa")
        var p = testPlan(d, note: nil)
        p.items[1].lookFor = "The same lamp on the iPad."
        let run = TestRun(stage: nil, checks: [ScenarioCheck(scenario: "S1", result: .notTested), ScenarioCheck(scenario: "S2", result: .doesntWork, saw: "Another cart")])
        #expect(failureReport(d, run: run, plan: p) == """
        1 of 2 scenarios don't work on qa.

        S2: I open the shop on the iPad and see the same cart.
        Steps given: 1. Open the shop
        Expected: The same lamp on the iPad.
        Sergio saw: Another cart

        Works: none. Not tried: S1.
        """)
    }

    @Test("screenshots before any result start the run; the scenario stays Not tested") func screenshotsFirst() {
        var b = devWaiting()
        let id = b.deliverables[0].id, p = plan(b)
        b.setScreenshots(id, scenario: "S2", paths: ["/shots/x.png"], plan: p)
        let run = b.deliverables[0].testRun
        #expect(run?.stage == .dev && run?.pins == ["acme/cherry-flow@abc1234aaaa"] && run?.checks.map(\.scenario) == ["S1", "S2", "S3"])
        #expect(check(b, "S2") == ScenarioCheck(scenario: "S2", screenshots: ["/shots/x.png"]))
        b.record(id, scenario: "S2", result: .doesntWork, saw: "Empty", plan: p, now: noon)
        #expect(check(b, "S2")?.screenshots == ["/shots/x.png"])
    }
}
