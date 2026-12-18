import Foundation
import Testing
@testable import CherryCore

// CF-421: every blocking plan problem says how to fix it, repeats group into one line, and the plan's repo rule is the chat's.
// Invented data only. A hook that prefixes "PT:" stands in for pt-BR, so the planner requests can be shown to stay English.

@Suite struct PlanProblemFixTests {
    static let pt: CoreTextHook = { key, table in table == "Feature" ? "PT:" + key : key }

    let deliverable = DeliverableDraft(feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart",
                                       scenarios: [AcceptanceScenario(id: "S1", text: "I add a book, restart, I see it"),
                                                   AcceptanceScenario(id: "S2", text: "I empty the cart, restart, it is empty")])

    func card(_ ref: String, repo: String = "acme/shop-api", deps: [String] = [], depsLine: String? = nil, scenarios: [String] = ["S1"],
              e2e: Bool = false, rollout: Bool = false, title: String? = nil, topic: String? = "Saved carts", repoLine: String? = nil,
              acs: [String]? = ["`swift test` passes"], extra: String = "", stage: StageKind? = nil) -> CardDraft {
        let line = depsLine ?? (deps.isEmpty ? "none" : deps.map { "\($0) {{\($0)}}" }.joined(separator: ", "))
        var lines: [String] = []
        if let topic { lines.append("Topic: \(topic)") }
        lines.append(repoLine ?? "Repo: \(repo)")
        if depsLine != "" { lines.append("Depends on: \(line)") }
        lines.append(extra)
        if let acs { lines.append("## Acceptance criteria\n" + acs.map { "- " + $0 }.joined(separator: "\n")) }
        return CardDraft(ref: ref, title: title ?? "[Shop] Card \(ref)", repo: repo, desc: lines.joined(separator: "\n"), dependsOn: deps,
                         scenarios: scenarios, isEndToEnd: e2e, isRollout: rollout, stage: stage)
    }

    /// A plan that passes every check: D1 builds both scenarios, D2 tests them end to end, D3 rolls out.
    func good(repo: String = "acme/shop-api") -> [CardDraft] {
        [card("D1", repo: repo, scenarios: ["S1", "S2"]), card("D2", repo: repo, deps: ["D1"], scenarios: ["S1", "S2"], e2e: true),
         card("D3", repo: repo, deps: ["D2", "D1"], scenarios: [], rollout: true)]
    }

    func check(_ cards: [CardDraft], stages: [StageChoice]? = nil, repos: ProjectRepos? = nil, hook: CoreTextHook? = nil) -> [PlanProblem] {
        var d = deliverable
        d.stages = stages
        let r = repos ?? ProjectRepos(repos: ["acme/shop-api"], business: "shop")
        let run = { checkPlan(FeaturePlan(cards: cards), deliverable: d, project: "Shop", repos: r, existing: ["CF-12"]) }
        return hook.map { withCoreText($0, run) } ?? run()
    }

    /// Each blocking rule, one fixture each, with the kind its fix must have (the card's table).
    var fixtures: [(rule: String, cards: [CardDraft], stages: [StageChoice]?, kind: PlanFixKind)] {
        let g = good()
        func swap(_ i: Int, _ c: CardDraft) -> [CardDraft] { var x = g; x[i] = c; return x }
        return [
            ("ref", swap(0, card("X1", scenarios: ["S1", "S2"])), nil, .askPlanner),
            ("duplicate ref", g + [card("D1", scenarios: [])], nil, .askPlanner),
            ("title", swap(0, card("D1", scenarios: ["S1", "S2"], title: "Card D1")), nil, .askPlanner),
            ("Repo: line names another", swap(0, card("D1", scenarios: ["S1", "S2"], repoLine: "Repo: acme/shop-app")), nil, .askPlanner),
            ("no Repo: line", swap(0, card("D1", scenarios: ["S1", "S2"], repoLine: "Repository: acme/shop-api")), nil, .askPlanner),
            ("repo not the project's", good(repo: "acme/elsewhere"), nil, .registerRepo(repo: "acme/elsewhere", project: "Shop")),
            ("acceptance criteria", swap(0, card("D1", scenarios: ["S1", "S2"], acs: nil)), nil, .askPlanner),
            ("Depends on: line", swap(0, card("D1", depsLine: "", scenarios: ["S1", "S2"])), nil, .askPlanner),
            ("Topic: says another", swap(0, card("D1", scenarios: ["S1", "S2"], topic: "Other")), nil, .askPlanner),
            ("no Topic:", swap(0, card("D1", scenarios: ["S1", "S2"], topic: nil)), nil, .askPlanner),
            ("8,000 characters", swap(0, card("D1", scenarios: ["S1", "S2"], extra: String(repeating: "x", count: 8_100))), nil, .askPlanner),
            ("unknown dependency", swap(0, card("D1", deps: ["D9"], scenarios: ["S1", "S2"])), nil, .askPlanner),
            ("placeholder to no card", swap(0, card("D1", scenarios: ["S1", "S2"], extra: "Uses {{D7}}")), nil, .askPlanner),
            ("placeholder not waited for", swap(0, card("D1", scenarios: ["S1", "S2"], extra: "Uses {{D2}}")), nil, .askPlanner),
            ("Depends on: line misses one", swap(1, card("D2", deps: ["D1"], depsLine: "none", scenarios: ["S1", "S2"], e2e: true)), nil, .askPlanner),
            ("Sergio in a criterion", swap(0, card("D1", scenarios: ["S1", "S2"], acs: ["Sergio signs off the copy"])), nil, .editCard),
            ("named approver", swap(0, card("D1", scenarios: ["S1", "S2"], acs: ["Aprovado por Ana antes do merge"])), nil, .editCard),
            ("cycle", [card("D1", deps: ["D2"], scenarios: ["S1", "S2"]), card("D2", deps: ["D1"], scenarios: ["S1", "S2"], e2e: true),
                       card("D3", deps: ["D1", "D2"], scenarios: [], rollout: true)], nil, .askPlanner),
            ("unknown scenario", swap(0, card("D1", scenarios: ["S1", "S2", "S9"])), nil, .askPlanner),
            ("scenario served by none", swap(0, card("D1", scenarios: ["S1"])), nil, .askPlanner),
            ("no end-to-end card", [card("D1", scenarios: ["S1", "S2"]), card("D2", deps: ["D1"], scenarios: [], rollout: true)], nil, .askPlanner),
            ("no rollout card", Array(g.prefix(2)), nil, .askPlanner),
            ("rollout not last", swap(2, card("D3", scenarios: [], rollout: true)), nil, .askPlanner),
            ("end-to-end misses a scenario", swap(1, card("D2", deps: ["D1"], scenarios: ["S1"], e2e: true)), nil, .askPlanner),
            ("stage card by the planner", g, [StageChoice(kind: .prod, on: true)], .askPlanner),
        ]
    }

    // MARK: T1

    @Test("T1 every blocking problem has a fix of the table's kind and a how that is not its message")
    func everyBlockingProblemHasAFix() {
        for f in fixtures {
            let blocking = blockingProblems(check(f.cards, stages: f.stages))
            #expect(!blocking.isEmpty, "\(f.rule): no blocking problem")
            #expect(blocking.contains { $0.fix?.kind == f.kind }, "\(f.rule): no fix of kind \(f.kind)")
            for p in blocking {
                let fix = try? #require(p.fix, "\(f.rule): \(p.message) has no fix")
                #expect(fix?.how.isEmpty == false, "\(f.rule): empty how")
                #expect(fix?.how != p.message, "\(f.rule): how repeats the message")
            }
        }
    }

    @Test("T1 the how is translated like the message")
    func howIsTranslated() {
        for f in fixtures {
            for p in blockingProblems(check(f.cards, stages: f.stages, hook: Self.pt)) {
                #expect(p.fix?.how.hasPrefix("PT:") == true, "\(f.rule): \(p.fix?.how ?? "nil")")
            }
        }
    }

    @Test("T1 warnings keep their message and stay warnings")
    func warningsUnchanged() {
        let warned = check([card("D1", scenarios: ["S1", "S2"], acs: ["QA checks the colours"])] + good().dropFirst())
        #expect(warned.filter { !$0.blocking }.map(\.message) == ["May need a person: QA checks the colours"])
        #expect(blockingProblems(warned).isEmpty)
    }

    // MARK: T3

    @Test("T3 every planner request is English, names the card and its sentence is machine-read")
    func plannerRequestsAreEnglish() throws {
        let allowed = machineReadStrings("Feature")
        for f in fixtures {
            for p in blockingProblems(check(f.cards, stages: f.stages, hook: Self.pt)) where p.fix?.kind == .askPlanner {
                let request = try #require(p.fix?.request, "\(f.rule): no request")
                #expect(!request.contains("PT:"), "\(f.rule): \(request)")
                if let ref = p.card { #expect(request.contains(ref), "\(f.rule): \(request) does not name \(ref)") }
                let sentence = request.components(separatedBy: ": ").first.map { $0.replacingOccurrences(of: p.card ?? "\u{0}", with: "%@") } ?? ""
                #expect(allowed.contains(sentence + ": %@"), "\(f.rule): \(sentence) is not in Fixtures/machine-read/Feature.txt")
            }
        }
    }

    @Test("T3 a repo or a criterion fix sends nothing to the planner")
    func otherKindsHaveNoRequest() {
        for f in fixtures where f.kind != .askPlanner {
            for p in blockingProblems(check(f.cards, stages: f.stages)) where p.fix?.kind == f.kind { #expect(p.fix?.request == nil, "\(f.rule)") }
        }
    }

    // MARK: T4

    @Test("T4 an unregistered repo's how names Add project…, the project and config.json with its business")
    func unregisteredRepoHow() throws {
        let repos = ProjectRepos(repos: ["acme/shop-api", "acme/shop-app"], business: "shop")
        let p = try #require(check(good(repo: "acme/elsewhere"), repos: repos).first { $0.fix?.kind == .registerRepo(repo: "acme/elsewhere", project: "Shop") })
        let how = try #require(p.fix?.how)
        #expect(p.message == "acme/elsewhere is not one of Shop's repos.")
        for part in ["Add project…", "Shop", "config.json", "\"business\": \"shop\"", "acme/shop-api, acme/shop-app"] {
            #expect(how.contains(part), "\(how) lacks \(part)")
        }
    }

    @Test("T4 the project's repos are listed up to five, then and N more")
    func repoListCapped() throws {
        let many = ProjectRepos(repos: Set((1...8).map { "acme/r\($0)" }), business: "shop")
        let how = try #require(check(good(repo: "acme/elsewhere"), repos: many).first { $0.fix?.kind == .registerRepo(repo: "acme/elsewhere", project: "Shop") }?.fix?.how)
        #expect(how.contains("acme/r1, acme/r2, acme/r3, acme/r4, acme/r5 and 3 more"), "\(how)")
        #expect(!how.contains("acme/r6"))
        let five = ProjectRepos(repos: Set((1...5).map { "acme/r\($0)" }), business: "shop")
        let all = try #require(check(good(repo: "acme/elsewhere"), repos: five).first { $0.fix != nil && $0.message.contains("elsewhere") }?.fix?.how)
        #expect(all.contains("acme/r1, acme/r2, acme/r3, acme/r4, acme/r5") && !all.contains("more"), "\(all)")
    }

    // MARK: T5

    @Test("T5 21 cards on one repo make one group with 21 refs in plan order")
    func oneGroupPerRepo() {
        let refs = (1...21).map { "D\($0)" }
        let cards = refs.map { card($0, repo: "acme/elsewhere", scenarios: ["S1", "S2"]) }
        let groups = groupProblems(check(cards).filter { $0.message.contains("acme/elsewhere") })
        #expect(groups.count == 1)
        #expect(groups.first?.cards == refs)
        #expect(groups.first?.fix?.kind == .registerRepo(repo: "acme/elsewhere", project: "Shop"))
    }

    @Test("T5 two repos make two groups, and a plan problem is a group of its own")
    func groupsSplit() {
        let cards = [card("D1", repo: "acme/one", scenarios: ["S1", "S2"]), card("D2", repo: "acme/two", scenarios: ["S1", "S2"]),
                     card("D3", repo: "acme/one", scenarios: ["S1", "S2"])]
        let problems = check(cards)
        let groups = groupProblems(blockingProblems(problems))
        let repoGroups = groups.filter { $0.message.contains("is not one of") }
        #expect(repoGroups.map(\.cards) == [["D1", "D3"], ["D2"]])
        let plan = groups.filter { $0.cards.isEmpty }
        #expect(!plan.isEmpty)
        #expect(plan.allSatisfy { g in problems.contains { $0.card == nil && $0.message == g.message } })
        // Every blocking problem lands in exactly one group.
        #expect(groups.map { max(1, $0.cards.count) }.reduce(0, +) == blockingProblems(problems).count)
    }

    @Test("T5 the same text rule on many cards is one group whose request names every card")
    func textRuleGroups() throws {
        let cards = [card("D1", scenarios: ["S1", "S2"], acs: nil), card("D2", deps: ["D1"], scenarios: ["S1", "S2"], e2e: true, acs: nil),
                     card("D3", deps: ["D2", "D1"], scenarios: [], rollout: true)]
        let groups = groupProblems(blockingProblems(check(cards)))
        let g = try #require(groups.first { $0.message.contains("Acceptance criteria") })
        #expect(g.cards == ["D1", "D2"])
        let request = try #require(g.request)
        #expect(request.contains("D1") && request.contains("D2"))
    }

    // MARK: T6, T7

    func task(_ id: String, project: String, repo: String?) -> TaskItem {
        TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "https://example.com/\(id)")!, project: project, title: "A card",
                 topic: nil, list: .backlog, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: repo, pr: nil)
    }

    @Test("T6 a config.json repo with the project's business makes no repo problem")
    func configRepoCounts() {
        let tasks = [task("1", project: "Garage", repo: "acme/garage-app"), task("2", project: "Billing", repo: "acme/bills")]
        let repos = featureProjectRepos(project: "Garage", tasks: tasks, served: ["acme/garage-app", "acme/garage-api", "acme/bills"],
                                        added: [:], businesses: ["acme/garage-api": "garage", "acme/bills": "billing"],
                                        configBusinesses: ["garage", "billing"])
        #expect(repos.repos.contains("acme/garage-api"))
        #expect(!repos.repos.contains("acme/bills"))
        #expect(repos.business == "garage")
        let plan = good(repo: "acme/garage-api").map { c -> CardDraft in var c = c; c.title = c.title.replacingOccurrences(of: "[Shop]", with: "[Garage]"); return c }
        let problems = checkPlan(FeaturePlan(cards: plan), deliverable: deliverable, project: "Garage", repos: repos, existing: [])
        #expect(problems.filter { $0.message.contains("repos") }.isEmpty, "\(problems.map(\.message))")
        #expect(blockingProblems(problems).isEmpty, "\(problems.map(\.message))")
    }

    @Test("T6 featureProjectRepos is the chat's rule")
    func sameAsChat() {
        let tasks = [task("1", project: "Storefront", repo: "acme/shop"), task("2", project: "Billing", repo: "acme/bills")]
        let served: Set<String> = ["acme/shop", "acme/bills", "acme/new", "acme/theirs", "acme/shop-api"]
        let businesses = ["acme/bills": "billing", "acme/shop-api": "storefront"]
        let feature = featureProjectRepos(project: "Storefront", tasks: tasks, served: served,
                                          added: ["Storefront": ["acme/added"], "Billing": ["acme/theirs"]], businesses: businesses,
                                          configBusinesses: ["storefront", "billing"])
        let chat = chatProjectRepos(project: "Storefront", tasks: tasks, served: served, added: ["acme/added"], addedByOthers: ["acme/theirs"],
                                    businesses: businesses, configBusinesses: ["storefront", "billing"])
        #expect(feature.repos == chat)
    }

    @Test("T7 a repo another project uses gives a how that names that project")
    func otherProjectsRepo() throws {
        let tasks = [task("1", project: "Shop", repo: "acme/shop-api"), task("2", project: "Billing", repo: "acme/bills")]
        let repos = featureProjectRepos(project: "Shop", tasks: tasks, served: ["acme/shop-api", "acme/bills"], added: [:],
                                        businesses: [:], configBusinesses: [])
        #expect(repos.owners["acme/bills"] == "Billing")
        let p = try #require(check(good(repo: "acme/bills"), repos: repos).first { $0.fix?.kind == .registerRepo(repo: "acme/bills", project: "Shop") })
        let how = try #require(p.fix?.how)
        #expect(how.contains("Billing"), "\(how)")
        #expect(how.contains("acme/shop-api"), "\(how)")
        // A repo another project added with Add project… counts as that project's too.
        let added = featureProjectRepos(project: "Shop", tasks: tasks, served: ["acme/shop-api", "acme/fleet"], added: ["Fleet": ["acme/fleet"]],
                                        businesses: [:], configBusinesses: [])
        #expect(added.owners["acme/fleet"] == "Fleet")
        #expect(!added.repos.contains("acme/fleet"))
    }
}
