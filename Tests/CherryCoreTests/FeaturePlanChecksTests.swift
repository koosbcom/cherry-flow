import Foundation
import Testing
@testable import CherryCore

@Suite struct FeaturePlanChecksTests {
    let repos: Set<String> = ["acme/shop-api", "acme/shop-app"]
    let existing: Set<String> = ["CF-12"]
    let deliverable = DeliverableDraft(feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart",
                                       scenarios: [AcceptanceScenario(id: "S1", text: "I open the shop, add a book, restart, I see the book"),
                                                   AcceptanceScenario(id: "S2", text: "I open the cart, empty it, restart, I see it empty")])

    /// A card whose desc follows the contract, with `Depends on:` written from `deps`.
    func card(_ ref: String, repo: String = "acme/shop-api", deps: [String] = [], scenarios: [String] = ["S1"], e2e: Bool = false, rollout: Bool = false,
              topic: String = "Saved carts", acs: [String] = ["`swift test` passes with a test for the saved cart"], extra: String = "") -> CardDraft {
        let line = deps.isEmpty ? "none" : deps.map { $0.hasPrefix("CF-") ? "D9 \($0)" : "\($0) {{\($0)}}" }.joined(separator: ", ")
        let desc = """
        Topic: \(topic)
        Repo: \(repo) · Path: Sources · Spec: none
        Depends on: \(line)
        \(extra)
        ## Acceptance criteria
        \(acs.map { "- " + $0 }.joined(separator: "\n"))

        ## Out of scope
        - Sergio decides the colours later
        """
        return CardDraft(ref: ref, title: "[Shop] Card \(ref)", repo: repo, desc: desc, dependsOn: deps, scenarios: scenarios, isEndToEnd: e2e, isRollout: rollout)
    }

    var good: FeaturePlan {
        FeaturePlan(cards: [
            card("D1", scenarios: ["S1", "S2"]),
            card("D2", repo: "acme/shop-app", deps: ["D1", "CF-12"], scenarios: ["S2"]),
            card("D3", repo: "acme/shop-app", deps: ["D1", "D2"], scenarios: ["S1", "S2"], e2e: true),
            card("D4", deps: ["D3"], scenarios: [], rollout: true),
        ])
    }

    func check(_ plan: FeaturePlan) -> [PlanProblem] { checkPlan(plan, deliverable: deliverable, project: "Shop", repos: repos, existing: existing) }
    func problems(_ plan: FeaturePlan, card ref: String? = nil, containing text: String) -> [PlanProblem] {
        check(plan).filter { (ref == nil || $0.card == ref) && $0.message.localizedCaseInsensitiveContains(text) }
    }
    func with(_ ref: String, _ change: (inout CardDraft) -> Void) -> FeaturePlan {
        var p = good
        change(&p.cards[p.cards.firstIndex { $0.ref == ref }!])
        return p
    }

    @Test("S3 plano com PR único passa nas checagens") func singlePRPlan() {
        var d = deliverable
        d.stages = StageKind.allCases.map { StageChoice(kind: $0, on: $0 != .dev, reason: $0 == .dev ? "not needed" : nil) }
        d.singlePR = true
        var planner = good
        planner.cards.removeAll(where: \.isRollout)
        let p = withStages(planner, deliverable: d, project: "Shop", settings: ProjectSettings(stages: [.local, .dev, .prod]))
        #expect(!p.cards.contains { $0.promotes != nil } && p.cards.filter { $0.stage != nil }.count == 2)
        #expect(shapeProblems(p, scenarios: ["S1", "S2"], stages: d.stages).isEmpty)
        #expect(checkPlan(p, deliverable: d, project: "Shop", repos: repos, existing: existing).filter { $0.message.contains("Base") || $0.message.contains("stage") }.isEmpty)
        #expect(blockingProblems(checkPlan(p, deliverable: d, project: "Shop", repos: repos, existing: existing)).isEmpty)
    }

    @Test("R71.a a good plan has no problems") func goodPlan() {
        #expect(check(good) == [])
    }

    @Test("R71.b title starts with [project]") func title() {
        #expect(!problems(with("D1") { $0.title = "Card D1" }, card: "D1", containing: "title").isEmpty)
        #expect(!problems(with("D1") { $0.title = "[Other] Card D1" }, card: "D1", containing: "title").isEmpty)
        #expect(!problems(with("D1") { $0.title = "[Shop]" }, card: "D1", containing: "title").isEmpty)
    }

    @Test("R71.b Repo line names the card's repo, which is one of the project's") func repo() {
        #expect(!problems(with("D1") { $0.desc = $0.desc.replacingOccurrences(of: "Repo: acme/shop-api", with: "Repository: acme/shop-api") }, card: "D1", containing: "Repo:").isEmpty)
        #expect(!problems(with("D1") { $0.desc = $0.desc.replacingOccurrences(of: "Repo: acme/shop-api", with: "Repo: acme/shop-app") }, card: "D1", containing: "Repo:").isEmpty)
        let elsewhere = with("D1") { $0.repo = "acme/other"; $0.desc = $0.desc.replacingOccurrences(of: "acme/shop-api", with: "acme/other") }
        #expect(!problems(elsewhere, card: "D1", containing: "acme/other").isEmpty)
    }

    @Test("R71.b acceptance criteria and Depends on line are required") func sections() {
        #expect(!problems(with("D1") { $0.desc = $0.desc.replacingOccurrences(of: "## Acceptance criteria", with: "## Criteria") }, card: "D1", containing: "Acceptance criteria").isEmpty)
        #expect(!problems(with("D1") { $0.desc = $0.desc.replacingOccurrences(of: "Depends on: none", with: "") }, card: "D1", containing: "Depends on:").isEmpty)
    }

    @Test("R71.b at most 8,000 UTF-16 units after placeholders become CF-9999999") func size() {
        let header = card("D2", repo: "acme/shop-app", deps: ["D1", "CF-12"], scenarios: ["S2"]).desc
        let fits = header + String(repeating: "é", count: 8_000 - header.replacingOccurrences(of: "{{D1}}", with: "CF-9999999").utf16.count)
        #expect(check(with("D2") { $0.desc = fits }) == [])
        #expect(!problems(with("D2") { $0.desc = fits + "x" }, card: "D2", containing: "8,000").isEmpty)
        let emoji = header + String(repeating: "😀", count: (8_001 - header.utf16.count) / 2 + 1) // 2 UTF-16 units each
        #expect(!problems(with("D2") { $0.desc = emoji }, card: "D2", containing: "8,000").isEmpty)
    }

    @Test("R71.b Topic line equals the feature, case-insensitive") func topicLine() {
        #expect(check(with("D1") { $0.desc = $0.desc.replacingOccurrences(of: "Topic: Saved carts", with: "Topic: saved CARTS") }) == [])
        #expect(!problems(with("D1") { $0.desc = $0.desc.replacingOccurrences(of: "Topic: Saved carts", with: "Topic: Carts") }, card: "D1", containing: "Topic").isEmpty)
        #expect(!problems(with("D1") { $0.desc = $0.desc.replacingOccurrences(of: "Topic: Saved carts\n", with: "") }, card: "D1", containing: "Topic").isEmpty)
    }

    @Test("R71.c dependsOn names planned refs or existing ids only") func unknownDependency() {
        let p = with("D2") { $0.dependsOn = ["D1", "CF-77"]; $0.desc = $0.desc.replacingOccurrences(of: "D9 CF-12", with: "D9 CF-77") }
        #expect(!problems(p, card: "D2", containing: "CF-77").isEmpty)
        let q = with("D2") { $0.dependsOn = ["D1", "D8", "CF-12"]; $0.desc = $0.desc.replacingOccurrences(of: "D1 {{D1}}", with: "D1 {{D1}}, D8 {{D8}}") }
        #expect(!problems(q, card: "D2", containing: "D8").isEmpty)
    }

    @Test("R71.c Depends on line names exactly the dependsOn set") func dependsLine() {
        // Missing from the line.
        #expect(!problems(with("D2") { $0.desc = $0.desc.replacingOccurrences(of: ", D9 CF-12", with: "") }, card: "D2", containing: "CF-12").isEmpty)
        // On the line but not in dependsOn.
        #expect(!problems(with("D2") { $0.dependsOn = ["D1"] }, card: "D2", containing: "CF-12").isEmpty)
        // A planned card written as an id, or under another label.
        #expect(!problems(with("D2") { $0.desc = $0.desc.replacingOccurrences(of: "D1 {{D1}}", with: "D1 CF-5") }, card: "D2", containing: "D1").isEmpty)
        #expect(!problems(with("D2") { $0.desc = $0.desc.replacingOccurrences(of: "D1 {{D1}}", with: "D3 {{D1}}") }, card: "D2", containing: "D1").isEmpty)
        // "none" while it depends on something.
        #expect(!problems(with("D2") { $0.desc = $0.desc.replacingOccurrences(of: "D1 {{D1}}, D9 CF-12", with: "none") }, card: "D2", containing: "Depends on").isEmpty)
    }

    @Test("R71.c cycles are named") func cycles() {
        var p = good
        p.cards[0] = card("D1", deps: ["D2"], scenarios: ["S1", "S2"])
        let cycle = check(p).filter { $0.message.contains("cycle") }
        #expect(cycle.count == 1)
        #expect(cycle.first?.message.contains("D1 → D2 → D1") == true)
        var selfLoop = good
        selfLoop.cards[0] = card("D1", deps: ["D1"], scenarios: ["S1", "S2"])
        #expect(check(selfLoop).contains { $0.message.contains("D1 → D1") })
    }

    @Test("R71.c refs are unique and written D<n>") func refs() {
        var dup = good
        dup.cards.append(card("D2", repo: "acme/shop-app", scenarios: ["S2"]))
        #expect(!problems(dup, containing: "D2").filter { $0.message.localizedCaseInsensitiveContains("more than one") }.isEmpty)
        #expect(!problems(with("D1") { $0.ref = "A1" }, containing: "A1").isEmpty)
    }

    @Test("R71.d every scenario is covered, and by the e2e card") func coverage() {
        var p = good
        p.cards[0].scenarios = ["S1"]; p.cards[1].scenarios = ["S1"]
        #expect(!problems(p, containing: "S2").isEmpty)
        #expect(!problems(with("D3") { $0.scenarios = ["S1"] }, card: "D3", containing: "S2").isEmpty)
        #expect(!problems(with("D1") { $0.scenarios = ["S1", "S2", "S7"] }, card: "D1", containing: "S7").isEmpty)
    }

    @Test("R71.d exactly one e2e card and one rollout card") func specialCards() {
        #expect(!problems(with("D3") { $0.isEndToEnd = false }, containing: "end-to-end").isEmpty)
        #expect(!problems(with("D2") { $0.isEndToEnd = true; $0.scenarios = ["S1", "S2"] }, containing: "end-to-end").isEmpty)
        #expect(!problems(with("D4") { $0.isRollout = false }, containing: "rollout").isEmpty)
        #expect(!problems(with("D1") { $0.isRollout = true }, containing: "rollout").isEmpty)
    }

    @Test("R71.d rollout comes after every card and nothing depends on it") func rolloutLast() {
        // D4 waits for D3 directly and for D1, D2 through it: fine. Without D3 it misses D1, D2, D3.
        let early = with("D4") { $0.dependsOn = []; $0.desc = $0.desc.replacingOccurrences(of: "D3 {{D3}}", with: "none") }
        #expect(!problems(early, card: "D4", containing: "D3").isEmpty)
        var after = good
        after.cards.append(card("D5", deps: ["D4"], scenarios: ["S1"]))
        #expect(!problems(after, containing: "rollout").filter { $0.card == "D5" || $0.message.contains("D5") }.isEmpty)
    }

    @Test("R71.d e2e card depends on every non-rollout card") func e2eDepends() {
        let p = with("D3") { $0.dependsOn = ["D2"]; $0.desc = $0.desc.replacingOccurrences(of: "D1 {{D1}}, ", with: "") }
        #expect(!problems(p, card: "D3", containing: "D1").isEmpty)
    }

    @Test("R71.e only Sergio by name blocks; other people in ACs are warnings") func needsSergio() {
        func found(_ ac: String) -> [PlanProblem] {
            check(with("D1") { $0.desc = card("D1", scenarios: ["S1", "S2"], acs: ["tests pass", ac]).desc }).filter { $0.card == "D1" && $0.message.contains(ac) }
        }
        for ac in ["Sergio signs off", "Approved by Sergio", "Sérgio confirms", "Sergio confirms the cart looks right", "sergio approves"] {
            #expect(found(ac).map(\.blocking) == [true], "\(ac)")
        }
        for ac in ["Ana reviews the PR", "Reviewed by Ana", "Verify manually on a phone", "Manually verify the copy", "Ask Ana to check the copy", "Manual QA passes",
                   "Product sign-off on the copy", "QA team confirms the flow", "The PR is approved", "Tested manually on iOS 18", "The designer signs off on the colours"] {
            let f = found(ac)
            #expect(f.count == 1 && f.first?.blocking == false && f.first?.message == "May need a person: \(ac)", "\(ac)")
        }
        // Tools and things in the app or the code are not people.
        for ac in ["The approval list is sorted by age", "The Approvals column shows the card", "`approve()` returns 200", "The asking/approval split in cycleTime matches",
                   "Review Findings panel lists the finding", "The sign-off dialog test passes", "Lint checks pass", "The CI job is green",
                   "Playwright checks the toast", "Jest checks the reducer", "Vitest checks the store", "Zod checks the payload", "Node checks the version",
                   "Express checks the header", "Postgres checks the constraint", "Prettier checks the format", "Danger checks the PR size", "Renovate checks the lockfile",
                   "The middleware approves requests", "The commit has a Signed-off-by trailer", "The sign-off modal closes on Esc"] {
            #expect(found(ac).isEmpty, "\(ac)")
        }
        // Outside the section (Out of scope mentions Sergio) and plain test ACs are fine.
        #expect(check(with("D1") { $0.desc = card("D1", scenarios: ["S1", "S2"], acs: ["the CI job is green", "the log shows `cart saved`"]).desc }) == [])
    }

    @Test("R71.e warnings do not block a plan") func warningsDoNotBlock() {
        let p = with("D1") { $0.desc = card("D1", scenarios: ["S1", "S2"], acs: ["Playwright checks the toast", "Ana reviews the PR"]).desc }
        #expect(blockingProblems(check(p)) == [])
        #expect(check(p).count == 1)
        #expect(PlanProblem(card: nil, message: "x").blocking)
    }

    @Test("R71.e CRLF descriptions are read line by line") func crlf() {
        let p = with("D1") { $0.desc = card("D1", scenarios: ["S1", "S2"], acs: ["tests pass", "Sergio approves"]).desc.replacingOccurrences(of: "\n", with: "\r\n") }
        let all = check(p)
        #expect(all.count == 1 && all.first?.blocking == true && all.first?.message.contains("Sergio approves") == true)
    }

    @Test("R71.c a placeholder names a card it waits for, directly or not") func placeholderNotWaitedFor() {
        // D1 waits for nothing, so {{D2}} would reach the store unresolved.
        #expect(!problems(with("D1") { $0.desc += "\nThe app side is {{D2}}." }, card: "D1", containing: "{{D2}}").isEmpty)
        // D4 waits for D1 through D3: fine.
        #expect(check(with("D4") { $0.desc += "\nThe API came in {{D1}}." }) == [])
    }

    @Test("R71.f waves group refs by dependency depth") func wavesByDepth() {
        var p = good
        p.cards.insert(card("D10", scenarios: ["S1"]), at: 0)
        #expect(waves(p) == [["D1", "D10"], ["D2"], ["D3"], ["D4"]])
        let wide = FeaturePlan(cards: [card("D3", deps: ["D1"]), card("D2"), card("D1"), card("D4", deps: ["D2", "D3"])])
        #expect(waves(wide) == [["D1", "D2"], ["D3"], ["D4"]])
    }

    @Test("R71.g creation order and placeholder resolution") func creation() {
        let p = FeaturePlan(cards: [card("D3", deps: ["D1", "D2"]), card("D2", deps: ["D1"]), card("D1")])
        #expect(orderForCreation(p) == ["D1", "D2", "D3"])
        #expect(resolve(desc: "Depends on: D1 {{D1}}, D2 {{D2}}\nsee {{D1}} and {{D7}}, {{D1}} with {{D10}}", ids: ["D1": "CF-210", "D2": "CF-211", "D10": "CF-219"])
                == "Depends on: D1 CF-210, D2 CF-211\nsee CF-210 and {{D7}}, CF-210 with CF-219")
    }

    @Test("R71.g an unknown placeholder is reported") func unknownPlaceholder() {
        #expect(!problems(with("D1") { $0.desc += "\nSee {{D7}} for the API." }, card: "D1", containing: "{{D7}}").isEmpty)
    }
}
