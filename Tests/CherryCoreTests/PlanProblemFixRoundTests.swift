import Foundation
import Testing
@testable import CherryCore

// CF-421 review round 1: title and ref problems go to the planner, cards sharing a ref both count, and a repo config.json
// gives another business names that project. Invented data only.

@Suite struct PlanProblemFixRoundTests {
    let deliverable = DeliverableDraft(feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart",
                                       scenarios: [AcceptanceScenario(id: "S1", text: "I add a book, restart, I see it")])

    func card(_ ref: String, repo: String = "acme/shop-api", title: String? = nil, deps: [String] = [], e2e: Bool = false, rollout: Bool = false) -> CardDraft {
        let line = deps.isEmpty ? "none" : deps.map { "\($0) {{\($0)}}" }.joined(separator: ", ")
        let desc = "Topic: Saved carts\nRepo: \(repo)\nDepends on: \(line)\n## Acceptance criteria\n- `swift test` passes"
        return CardDraft(ref: ref, title: title ?? "[Shop] Card \(ref)", repo: repo, desc: desc, dependsOn: deps,
                         scenarios: rollout ? [] : ["S1"], isEndToEnd: e2e, isRollout: rollout)
    }

    func check(_ cards: [CardDraft], repos: ProjectRepos = ProjectRepos(repos: ["acme/shop-api"], business: "shop")) -> [PlanProblem] {
        checkPlan(FeaturePlan(cards: cards), deliverable: deliverable, project: "Shop", repos: repos, existing: [])
    }

    func task(_ id: String, project: String, repo: String?) -> TaskItem {
        TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "https://example.com/\(id)")!, project: project, title: "A card",
                 topic: nil, list: .backlog, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: repo, pr: nil)
    }

    @Test("F1 title, bad ref and repeated ref send him to the planner, not to the text editor")
    func headingGoesToPlanner() {
        let plan = [card("D1", title: "Card D1"), card("X2"), card("X2"), card("D3", deps: ["D1"], e2e: true), card("D4", deps: ["D3", "D1"], rollout: true)]
        let heading = check(plan).filter { $0.message.contains("title") || $0.message.contains("ref like") || $0.message.contains("More than one card") }
        #expect(heading.count >= 3)
        for p in heading {
            #expect(p.fix?.kind == .askPlanner)
            #expect(p.fix?.how.contains("title or ref") == true, "\(p.fix?.how ?? "")")
            #expect(p.fix?.how.contains("edit it here") == false)
        }
    }

    @Test("F3 two cards sharing a ref and a wrong repo both count in the group")
    func sharedRefCountsTwice() {
        let groups = groupProblems(check([card("D1", repo: "acme/elsewhere"), card("D1", repo: "acme/elsewhere")]).filter { $0.message.contains("elsewhere") })
        #expect(groups.count == 1)
        #expect(groups.first?.cards == ["D1", "D1"])
    }

    @Test("F3 one card reported twice for the same line counts once")
    func sameCardOnce() {
        let p = PlanProblem(card: "D1", message: "m", fix: PlanFix(kind: .editCard, how: "h"), index: 0)
        #expect(groupProblems([p, p]).first?.cards == ["D1"])
    }

    @Test("F6 a repo config.json gives another business names that project, and no register button is offered")
    func configuredForAnother() throws {
        let tasks = [task("1", project: "Shop", repo: "acme/shop-api"), task("2", project: "Billing", repo: nil)]
        let repos = featureProjectRepos(project: "Shop", tasks: tasks, served: ["acme/shop-api", "acme/bills"], added: [:],
                                        businesses: ["acme/bills": "billing"], configBusinesses: ["shop", "billing"])
        #expect(repos.owners["acme/bills"] == "Billing")
        let p = try #require(check([card("D1", repo: "acme/bills")], repos: repos).first { $0.message.contains("acme/bills") })
        #expect(p.fix?.owner == "Billing")
        #expect(p.fix?.how.contains("Billing") == true)
        #expect(p.fix?.how.contains("config.json") == false, "\(p.fix?.how ?? "")")
    }

    @Test("F6 a business with no project the app knows is named as the business")
    func unknownBusiness() {
        let repos = featureProjectRepos(project: "Shop", tasks: [], served: ["acme/ops"], added: [:], businesses: ["acme/ops": "ops"], configBusinesses: ["shop", "ops"])
        #expect(repos.owners["acme/ops"] == "ops")
    }
}

// CF-421 review round 2: shape problems count shared refs, a renamed project keeps its business, and a repo only another
// project's old cards use can still be registered.
@Suite struct PlanProblemFixRound2Tests {
    let round = PlanProblemFixRoundTests()

    @Test("F3 two cards sharing a ref with the same unknown scenario both count")
    func sharedRefScenario() {
        var a = round.card("D1"), b = round.card("D1")
        a.scenarios = ["S9"]; b.scenarios = ["S9"]
        let groups = groupProblems(round.check([a, b]).filter { $0.message.contains("S9") })
        #expect(groups.first?.cards == ["D1", "D1"])
    }

    @Test("F7 a renamed project's config.json repo counts, and its how names the kept business")
    func keptBusiness() throws {
        let tasks = [round.task("1", project: "Shop", repo: "acme/shop-api")]
        let repos = featureProjectRepos(project: "Shop", tasks: tasks, served: ["acme/shop-api", "acme/store-web"], added: [:],
                                        businesses: ["acme/store-web": "store"], configBusinesses: ["store"], kept: ["Shop": "store"])
        #expect(repos.repos.contains("acme/store-web"))
        #expect(repos.business == "store")
        #expect(repos.owners["acme/store-web"] == nil)
        let how = try #require(round.check([round.card("D1", repo: "acme/elsewhere")], repos: repos).first { $0.message.contains("elsewhere") }?.fix?.how)
        #expect(how.contains("\"business\": \"store\""), "\(how)")
    }

    @Test("F10 a repo only another project's cards use keeps the register button, with that project named")
    func oldCardOnly() throws {
        let tasks = [round.task("1", project: "Shop", repo: "acme/shop-api"), round.task("2", project: "Billing", repo: "acme/bills")]
        let repos = featureProjectRepos(project: "Shop", tasks: tasks, served: ["acme/shop-api", "acme/bills"], added: [:])
        #expect(repos.owners["acme/bills"] == "Billing")
        #expect(!repos.registered.contains("acme/bills"))
        let fix = try #require(round.check([round.card("D1", repo: "acme/bills")], repos: repos).first { $0.message.contains("acme/bills") }?.fix)
        #expect(fix.owner == nil)
        #expect(fix.how.contains("Billing") && fix.how.contains("Add project…"))
        // Registered for Shop with Add project…, the repo is Shop's.
        let after = featureProjectRepos(project: "Shop", tasks: tasks, served: ["acme/shop-api", "acme/bills"], added: ["Shop": ["acme/bills"]])
        #expect(after.repos.contains("acme/bills"))
    }

    @Test("F10 a repo another project added with Add project… is registered, so no button")
    func addedElsewhere() throws {
        let repos = featureProjectRepos(project: "Shop", tasks: [], served: ["acme/fleet"], added: ["Fleet": ["acme/fleet"]])
        #expect(repos.registered.contains("acme/fleet"))
        let fix = try #require(round.check([round.card("D1", repo: "acme/fleet")], repos: repos).first { $0.message.contains("acme/fleet") }?.fix)
        #expect(fix.owner == "Fleet")
    }
}
