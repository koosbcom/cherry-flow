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
