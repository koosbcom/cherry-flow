import Foundation
import Testing
@testable import CherryCore

// Step 8, Part E (R175–R177): stage and promote cards, added by Cherry Flow to the planner's cards from fixed templates.

private let settings = ProjectSettings(stages: [.local, .dev, .prod], devName: "staging", devURL: "https://staging.example.com", prodName: "production", prodURL: nil)

private func draft(_ on: Set<StageKind>) -> DeliverableDraft {
    DeliverableDraft(feature: "Saved cart", name: "Saved cart", promise: "People find their cart again.",
                     scenarios: [AcceptanceScenario(id: "S1", text: "I log in on my phone, I see my cart")],
                     stages: StageKind.allCases.map { StageChoice(kind: $0, on: on.contains($0), reason: on.contains($0) ? nil : "not needed") })
}

private func card(_ ref: String, repo: String, deps: [String] = [], e2e: Bool = false) -> CardDraft {
    let line = deps.isEmpty ? "none" : deps.map { "\($0) {{\($0)}}" }.joined(separator: ", ")
    return CardDraft(ref: ref, title: "[Storefront] Card \(ref)", repo: repo,
                     desc: "Topic: Saved cart\nType: build\nRepo: \(repo)\nDepends on: \(line)\n\n## Acceptance criteria\n- [ ] AC1 tests pass\n",
                     dependsOn: deps, scenarios: ["S1"], isEndToEnd: e2e)
}

private let planner = FeaturePlan(cards: [card("D1", repo: "acme/api"), card("D2", repo: "acme/web", deps: ["D1"]), card("D3", repo: "acme/web", deps: ["D1", "D2"], e2e: true)])
private let repos: Set<String> = ["acme/api", "acme/web"]

@Suite struct StagedPlanTests {
    @Test("R176 with a local stage: feature branches, local after e2e, a promote card per repo, then dev and prod") func withLocal() throws {
        let p = withStages(planner, deliverable: draft([.local, .dev, .prod]), project: "Storefront", settings: settings)
        let byRef = Dictionary(uniqueKeysWithValues: p.cards.map { ($0.ref, $0) })
        for r in ["D1", "D2", "D3"] { #expect(byRef[r]!.desc.contains("\nBase: feature/saved-cart\n")) }
        let local = try #require(p.cards.first { $0.stage == .local })
        #expect(local.ref == "D4" && local.dependsOn == ["D3"])
        let promotes = p.cards.filter { $0.promotes != nil }
        #expect(promotes.map(\.repo) == ["acme/api", "acme/web"] && promotes.allSatisfy { $0.dependsOn == [local.ref] })
        #expect(promotes.allSatisfy { $0.desc.contains("\nPromote: feature/saved-cart\n") && !$0.desc.contains("Base:") && $0.promotes == "feature/saved-cart" })
        let dev = try #require(p.cards.first { $0.stage == .dev }), prod = try #require(p.cards.first { $0.stage == .prod })
        #expect(Set(dev.dependsOn) == Set(promotes.map(\.ref)) && prod.dependsOn == [dev.ref])
        #expect(local.title == "[Storefront] Saved cart: local stage")
        #expect(local.desc.hasPrefix("Topic: Saved cart\nStage: local\nRepo: acme/web\nRepos: acme/api, acme/web\nBranch: feature/saved-cart\nDepends on: D3 {{D3}}\n"))
        #expect(prod.desc.contains("Approved pins") && dev.desc.contains("https://staging.example.com"))
        #expect(blockingProblems(checkPlan(p, deliverable: draft([.local, .dev, .prod]), project: "Storefront", repos: repos, existing: [])).isEmpty)
        #expect(withStages(p, deliverable: draft([.local, .dev, .prod]), project: "Storefront", settings: settings) == p)
    }

    @Test("R176 without a local stage: no feature branch, no promote card; dev waits for the e2e card") func withoutLocal() throws {
        let p = withStages(planner, deliverable: draft([.dev, .prod]), project: "Storefront", settings: settings)
        #expect(!p.cards.contains { $0.desc.contains("Base: feature/") || $0.promotes != nil })
        let dev = try #require(p.cards.first { $0.stage == .dev })
        #expect(dev.dependsOn == ["D3"] && p.cards.filter { $0.stage != nil }.map(\.stage) == [.dev, .prod])
        #expect(blockingProblems(checkPlan(p, deliverable: draft([.dev, .prod]), project: "Storefront", repos: repos, existing: [])).isEmpty)
    }

    @Test("R176 a staged plan has no rollout card of the planner's, and one stage card per chosen stage") func shapeChecks() {
        var p = planner
        p.cards.append(CardDraft(ref: "D4", title: "[Storefront] Ship it", repo: "acme/web", desc: "Topic: Saved cart\nRepo: acme/web\nDepends on: D3 {{D3}}\n\n## Acceptance criteria\n- [ ] deployed\n", dependsOn: ["D3"], isRollout: true))
        let messages = checkPlan(p, deliverable: draft([.prod]), project: "Storefront", repos: repos, existing: []).map(\.message)
        #expect(messages.contains("Cherry Flow adds the stage cards for this feature; D4 should not be a rollout card."))
        #expect(messages.contains("The plan needs one stage card for prod; it has 0."))
        #expect(!messages.contains { $0.hasPrefix("The plan needs exactly one rollout card") })
    }

    @Test("Step 12 decision 3: stage cards ask for Needs, and per scenario Try, Expect, Proof and Evidence") func stageNoteCriteria() throws {
        let p = withStages(planner, deliverable: draft([.local, .dev, .prod]), project: "Storefront", settings: settings)
        let stages = p.cards.filter { $0.stage != nil }
        #expect(stages.count == 3)
        for c in stages {
            #expect(c.desc.contains("- [ ] AC1 The note has a `Link:` line, then one `Needs:` line for each thing to have or do before trying (the line left out when nothing is needed), then numbered `Steps:` to try the feature "))
            #expect(!c.desc.contains("none when nothing is needed"))
            #expect(c.desc.contains("- [ ] AC2 The note has one `Pinned: <owner/repo>@<sha>` line for each repo in `Repos:`, the commits that ran."))
            #expect(c.desc.contains("- [ ] AC3 For each scenario, in order, the note has `Try: S1:`, `Expect: S1:` and `Proof: S1:` lines, then `Evidence: S1:` (what was done and what was seen)."))
            #expect(c.desc.contains("Proof is the command run with the first lines of its real output in a fenced block of at most 15 lines, screenshot followed by the expanded absolute path (starting with /Users/, no backticks or quotes, nothing after it) of a PNG under $HOME/Library/Application Support/Cherry Flow/proof/<card id>/, or none (<why>)."))
            #expect(!c.desc.contains("~/Library"))
            #expect(c.desc.contains("- Write each `Expect:` line before running anything. Proof is what you captured, never a paraphrase."))
            #expect(c.desc.contains("then end with `RESULT: STAGE READY`. The dispatcher asks for approval from that note."))
            #expect(!c.desc.contains("one `Evidence:` line per scenario"))
            // The criteria still describe checks, never people.
            #expect(needsSergio(c.desc).isEmpty)
            #expect(c.desc.contains("\nDepends on: ") && c.desc.contains("\nRepos: acme/api, acme/web\n"))
        }
        let prod = try #require(stages.first { $0.stage == .prod })
        #expect(prod.desc.contains("- [ ] AC4 The note has the `Rollback:` line written before the deploy."))
        #expect(!stages.filter { $0.stage != .prod }.contains { $0.desc.contains("AC4") })
        let local = try #require(stages.first { $0.stage == .local })
        #expect(local.desc.contains("then numbered `Steps:` to try the feature on the Mac.\n"))
    }

    @Test("R175 the stages line: an answer names stages; dropping a default needs a reason") func interview() throws {
        var f = FeatureDraft(id: "f1", project: "Storefront", description: "Keep the cart", attachments: [], at: noon)
        f.deliverable.stages = defaultStageChoices(settings)
        let blank = f.setStage(.dev, on: false, reason: "  ", now: noon), why = f.setStage(.dev, on: false, reason: "No staging data for carts", now: noon)
        #expect(!blank && why)
        let dev = try #require(f.deliverable.stages?.first { $0.kind == .dev })
        #expect(!dev.on && dev.reason == "No staging data for carts" && dev.environment == "staging")
        let back = f.setStage(.dev, on: true, reason: nil, now: noon)
        #expect(back)
        #expect(stageChoices(from: "local and production", current: defaultStageChoices(settings), typedReason: "Staging is down this week").map(\.on) == [true, false, true])
        #expect(stageChoices(from: "staging, prod", current: defaultStageChoices(settings), typedReason: nil)[0].reason == "Dropped in the interview: staging, prod")
        #expect(deliverableText(f.deliverable).contains("Stages: local, dev (staging), prod (production)"))
    }

    @Test("R175 drafts saved before step 8 load with no stages, and keep where they run") func oldDrafts() throws {
        let old = DeliverableDraft(feature: "Saved cart", runsIn: .production)
        var raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        raw["stages"] = nil
        let back = try JSONDecoder().decode(DeliverableDraft.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(back.stages == nil && back.runsIn == .production)
        #expect(featureBranch("Saved cart / EU") == "feature/saved-cart-eu")
    }
}

// CF-275: single PR mode. Every task goes on the feature branch, no promote card, and the prod stage reviews, merges and deploys the PR.
private func single(_ on: Set<StageKind>, _ flag: Bool? = true) -> DeliverableDraft {
    var d = draft(on)
    d.singlePR = flag
    return d
}

@Suite struct SinglePRPlanTests {
    @Test("S3 PR único: tarefas na branch da feature e sem promote") func localAndProd() throws {
        let d = single([.local, .prod])
        let p = withStages(planner, deliverable: d, project: "Storefront", settings: settings)
        for r in ["D1", "D2", "D3"] { #expect(p.cards.first { $0.ref == r }!.desc.contains("\nBase: feature/saved-cart\n")) }
        #expect(!p.cards.contains { $0.promotes != nil })
        let local = try #require(p.cards.first { $0.stage == .local }), prod = try #require(p.cards.first { $0.stage == .prod })
        #expect(local.dependsOn == ["D3"] && prod.dependsOn == [local.ref])
        #expect(prod.desc.contains("\nDepends on: \(local.ref) {{\(local.ref)}}\n"))
        #expect(shapeProblems(p, scenarios: ["S1"], stages: d.stages).isEmpty)
        #expect(blockingProblems(checkPlan(p, deliverable: d, project: "Storefront", repos: repos, existing: [])).isEmpty)
        #expect(withStages(p, deliverable: d, project: "Storefront", settings: settings) == p)
    }

    @Test("S3 PR único sem stage local") func prodOnly() throws {
        let p = withStages(planner, deliverable: single([.prod]), project: "Storefront", settings: settings)
        for r in ["D1", "D2", "D3"] { #expect(p.cards.first { $0.ref == r }!.desc.contains("\nBase: feature/saved-cart\n")) }
        #expect(!p.cards.contains { $0.promotes != nil })
        let prod = try #require(p.cards.first { $0.stage == .prod })
        #expect(prod.dependsOn == ["D3"] && p.cards.filter { $0.stage != nil }.count == 1)
    }

    @Test("S3 stage de prod pede aprovação, tira o draft e mergeia o head aprovado") func prodText() throws {
        let p = withStages(planner, deliverable: single([.local, .prod]), project: "Storefront", settings: settings)
        let prod = try #require(p.cards.first { $0.stage == .prod })
        for s in ["\nSingle PR: on\n", "gh pr ready", "--match-head-commit", "reviewDecision", "statusCheckRollup", "mergedAt", "mergeCommit",
                  "RESULT: BLOCKED decision: approve single PR", "RESULT: BLOCKED decision: single PR changed", "RESULT: BLOCKED decision: single PR conflict",
                  "RESULT: BLOCKED decision: changes requested", "`changes:`", "Merged:", "Rollback:", "Pinned:", "Conflict:", "Rules:", "Task:", "Checks:",
                  "gh pr merge <n> --merge --match-head-commit <sha>", "feature/saved-cart",
                  "gh pr list --head feature/saved-cart --base <base> --state open", "--base", "baseRefName", "defaultBranchRef"] {
            #expect(prod.desc.contains(s), "missing \(s)")
        }
        let admin = prod.desc.components(separatedBy: "\n").filter { $0.contains("--admin") }
        #expect(admin.count == 1 && prod.desc.components(separatedBy: "--admin").count == 2)
        #expect(admin.first?.contains("never `--admin`, `--squash` or `--rebase`") == true)
        // The promote-pins rule belongs to the old flow only.
        #expect(!prod.desc.contains("Approved pins") && !prod.desc.contains("Would ship:") && !prod.desc.contains("pins differ"))
        // Rollback comes before the deploy, and the deploy is the merge commit, not the head.
        let rollback = try #require(prod.desc.range(of: "`Rollback:`")), pinned = try #require(prod.desc.range(of: "`Pinned: <owner/repo>@<merge sha>`"))
        #expect(rollback.lowerBound < pinned.lowerBound)
        #expect(prod.desc.contains("- [ ] AC4 The note has the `Rollback:` line written before the deploy."))
        let local = try #require(p.cards.first { $0.stage == .local })
        #expect(!local.desc.contains("Single PR"))
    }

    @Test("S4 restart mantém o modo PR único") func restart() throws {
        let draft = single([.local, .prod])
        let d = Deliverable(draft: draft, project: "Storefront", rollout: nil, estimate: nil, at: noon, stageCards: [.local: "CF-10", .prod: "CF-13"], settings: nil)
        #expect(d.isSinglePR)
        let cards = restartCards(d, fix: "CF-20", project: "Storefront", settings: nil, repos: ["acme/web", "acme/api"], main: "acme/web")
        #expect(cards.map(\.stage) == [.local, .prod] && !cards.contains { $0.promotes != nil })
        #expect(cards[0].dependsOn == ["CF-20"] && cards[1].dependsOn == [cards[0].ref])
        #expect(cards[1].desc.contains("\nSingle PR: on\n") && cards[1].desc.contains("--match-head-commit"))
    }

    @Test("S3 PR único com dev: prod espera local ou o card ponta a ponta, nunca dev") func withDev() throws {
        for (on, wait) in [(Set<StageKind>([.local, .dev, .prod]), "local"), ([.dev, .prod], "e2e")] {
            let p = withStages(planner, deliverable: single(on), project: "Storefront", settings: settings)
            let prod = try #require(p.cards.first { $0.stage == .prod })
            let want = wait == "local" ? [try #require(p.cards.first { $0.stage == .local }).ref] : ["D3"]
            #expect(prod.dependsOn == want)
            #expect(blockingProblems(checkPlan(p, deliverable: single(on), project: "Storefront", repos: repos, existing: [])).isEmpty)
        }
    }

    @Test("S3 PR único: valida todos os PRs antes do primeiro merge, confere o merge e só termina STAGE READY depois do deploy") func prodOrder() throws {
        let p = withStages(planner, deliverable: single([.local, .prod]), project: "Storefront", settings: settings)
        let prod = try #require(p.cards.first { $0.stage == .prod }).desc
        let check = try #require(prod.range(of: "--json headRefOid")), ready = try #require(prod.range(of: "`gh pr ready <n>`"))
        #expect(check.lowerBound < ready.lowerBound && prod.contains("check every PR before merging any"))
        #expect(prod.contains("second parent must be the approved SHA") && prod.contains("isInMergeQueue") && prod.contains("`mergeQueue.configuration.mergeMethod`") && prod.contains("a queue method not `MERGE`"))
        // Auto-merge or a queued PR is caught before the first push, so nothing merges before the approval.
        let guardCheck = try #require(prod.range(of: "--json autoMergeRequest,isInMergeQueue")), push = try #require(prod.range(of: "push, wait for checks"))
        #expect(guardCheck.lowerBound < push.lowerBound && prod.contains("First, before any push"))
        #expect(prod.contains("`PR link: <url>`"))
        #expect(prod.contains("- Only after the deploy, write a `CARD NOTE:` block") && !prod.contains("The dispatcher asks for approval from that note."))
    }

    @Test("S3 PR único: o card de prod cabe no limite com cenários longos") func prodSize() throws {
        // The planner's limits: 5 scenarios of 400 characters, a 60-character feature, repos of 200.
        let long = ["acme/" + String(repeating: "a", count: 195), "acme/" + String(repeating: "b", count: 195)]
        var d = single([.local, .prod])
        d.feature = String(repeating: "F", count: 60)
        d.scenarios = (1...5).map { AcceptanceScenario(id: "S\($0)", text: String(repeating: "s", count: 400)) }
        var off = d
        off.singlePR = nil
        let cards = [CardDraft(ref: "D1", title: "[Storefront] D1", repo: long[0], desc: "Topic: \(d.feature)\nRepo: \(long[0])\nDepends on: none\n", scenarios: d.scenarios.map(\.id)),
                     CardDraft(ref: "D2", title: "[Storefront] D2", repo: long[1], desc: "Topic: \(d.feature)\nRepo: \(long[1])\nDepends on: D1 {{D1}}\n", dependsOn: ["D1"], scenarios: d.scenarios.map(\.id), isEndToEnd: true)]
        let url = ProjectSettings(stages: [.local, .prod], prodName: String(repeating: "p", count: 60), prodURL: "https://" + String(repeating: "u", count: 200))
        let prod = try #require(withStages(FeaturePlan(cards: cards), deliverable: d, project: "Storefront", settings: url).cards.first { $0.stage == .prod })
        let today = try #require(withStages(FeaturePlan(cards: cards), deliverable: off, project: "Storefront", settings: url).cards.first { $0.stage == .prod })
        #expect(prod.desc.utf16.count <= 6_500, "prod card is \(prod.desc.utf16.count)")
        // The single PR text adds at most 1,200 characters to today's prod card, so a plan that fits today keeps room.
        #expect(prod.desc.utf16.count - today.desc.utf16.count <= 1_200, "adds \(prod.desc.utf16.count - today.desc.utf16.count)")
    }

    @Test("S3 PR único: com 29 repos e cenários de 400, o plano que passa hoje passa no modo PR único") func prodBudget() throws {
        let names = (1...29).map { String(format: "acme/service-%02d-", $0) + String(repeating: "r", count: 82) }
        var d = single([.local, .prod])
        d.scenarios = (1...5).map { AcceptanceScenario(id: "S\($0)", text: String(repeating: "s", count: 400)) }
        var off = d
        off.singlePR = nil
        let ids = d.scenarios.map(\.id)
        var cards = names.enumerated().map { i, r in
            CardDraft(ref: "D\(i + 1)", title: "[Storefront] Card D\(i + 1)", repo: r, desc: "Topic: Saved cart\nRepo: \(r)\nDepends on: none\n\n## Acceptance criteria\n- [ ] AC1 tests pass\n", scenarios: ids)
        }
        let deps = cards.map(\.ref)
        cards.append(CardDraft(ref: "D30", title: "[Storefront] End to end", repo: names[0],
                               desc: "Topic: Saved cart\nRepo: \(names[0])\nDepends on: \(deps.map { "\($0) {{\($0)}}" }.joined(separator: ", "))\n\n## Acceptance criteria\n- [ ] AC1 tests pass\n",
                               dependsOn: deps, scenarios: ids, isEndToEnd: true))
        let all = Set(names)
        let today = withStages(FeaturePlan(cards: cards), deliverable: off, project: "Storefront", settings: settings)
        let todayProd = try #require(today.cards.first { $0.stage == .prod })
        #expect(todayProd.desc.utf16.count > 7_300, "today's prod card is \(todayProd.desc.utf16.count)")
        #expect(blockingProblems(checkPlan(today, deliverable: off, project: "Storefront", repos: all, existing: [])).isEmpty)
        let p = withStages(FeaturePlan(cards: cards), deliverable: d, project: "Storefront", settings: settings)
        #expect(blockingProblems(checkPlan(p, deliverable: d, project: "Storefront", repos: all, existing: [])).isEmpty,
                "single PR prod card is \(p.cards.first { $0.stage == .prod }!.desc.utf16.count)")
        // Only the scenario texts are cut, and each id is still there.
        let prod = try #require(p.cards.first { $0.stage == .prod }).desc
        #expect(prod.contains("Cut to fit the card") && ids.allSatisfy { prod.contains("\n- \($0): sss") } && prod.contains("--match-head-commit"))
        #expect(!todayProd.desc.contains("Cut to fit"))
        // A card that fits is never cut.
        let small = withStages(planner, deliverable: single([.local, .prod]), project: "Storefront", settings: settings)
        #expect(!small.cards.contains { $0.desc.contains("Cut to fit") })
    }

    @Test("S5 modo desligado gera o plano de hoje") func off() throws {
        for on in [Set<StageKind>([.local, .dev, .prod]), [.local, .prod], [.dev, .prod], [.prod]] {
            let today = withStages(planner, deliverable: single(on, nil), project: "Storefront", settings: settings)
            #expect(withStages(planner, deliverable: single(on, false), project: "Storefront", settings: settings) == today)
            #expect(!today.cards.contains { $0.desc.contains("Single PR") })
            #expect(today.cards.contains { $0.promotes != nil } == on.contains(.local))
            let a = Deliverable(draft: single(on, nil), project: "Storefront", rollout: nil, estimate: nil, at: noon, stageCards: [:], settings: nil)
            let b = Deliverable(draft: single(on, false), project: "Storefront", rollout: nil, estimate: nil, at: noon, stageCards: [:], settings: nil)
            #expect(restartCards(a, fix: "CF-20", project: "Storefront", settings: nil, repos: ["acme/web", "acme/api"], main: "acme/web")
                    == restartCards(b, fix: "CF-20", project: "Storefront", settings: nil, repos: ["acme/web", "acme/api"], main: "acme/web"))
        }
    }
}

@Suite struct RestartCardsTests {
    @Test("R173 after a fix: fresh local, promote, dev and prod cards, the first waiting for the fix card") func restart() throws {
        let draft = DeliverableDraft(feature: "Saved cart", name: "Saved cart", scenarios: [AcceptanceScenario(id: "S1", text: "I see my cart")],
                                     stages: defaultStageChoices(ProjectSettings(stages: [.local, .dev, .prod], devName: "staging")))
        let d = Deliverable(draft: draft, project: "Storefront", rollout: nil, estimate: nil, at: noon, stageCards: [.local: "CF-10", .dev: "CF-12", .prod: "CF-13"], settings: nil)
        let cards = restartCards(d, fix: "CF-20", project: "Storefront", settings: nil, repos: ["acme/web", "acme/api"], main: "acme/web")
        #expect(cards.map(\.ref) == ["D1", "D2", "D3", "D4", "D5"])
        #expect(cards.map(\.stage) == [.local, nil, nil, .dev, .prod] && cards.filter { $0.promotes != nil }.map(\.repo) == ["acme/api", "acme/web"])
        #expect(cards[0].dependsOn == ["CF-20"] && cards[0].desc.contains("\nDepends on: X1 CF-20\n"))
        #expect(cards[3].dependsOn == ["D2", "D3"] && cards[3].desc.contains("staging"))
    }
}
