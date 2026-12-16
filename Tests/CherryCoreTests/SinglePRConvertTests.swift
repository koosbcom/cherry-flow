import Foundation
import Testing
@testable import CherryCore

// Converting a running deliverable, locked with one PR per task, to the single PR mode.

private func task(_ repo: String, base: String? = nil) -> String {
    "Topic: Saved cart\nType: build\nRepo: \(repo)\n" + (base.map { "Base: \($0)\n" } ?? "") + "Depends on: none\n\n## Acceptance criteria\n- [ ] AC1 tests pass\n"
}

/// Tasks CF-1 (done), CF-2 (started), CF-3 and CF-4 (not started), CF-5 (dropped); dev stage CF-8, prod stage CF-9.
private func deliverable() -> Deliverable {
    var d = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart")
    d.scenarios = [AcceptanceScenario(id: "S1", text: "I log in on my phone, I see my cart")]
    d.stages = [Stage(kind: .local, decided: .skipped, reason: "not needed"),
                Stage(kind: .dev, environment: "dev", card: "CF-8"),
                Stage(kind: .prod, environment: "production", card: "CF-9")]
    d.rollout = "CF-9"
    d.cards = ["CF-1": SeenCard(title: "One", shortLink: "CF-1", stage: .done, started: true),
               "CF-2": SeenCard(title: "Two", shortLink: "CF-2", stage: .needsYou, started: true),
               "CF-3": SeenCard(title: "Three", shortLink: "CF-3", stage: .resting, started: false),
               "CF-4": SeenCard(title: "Four", shortLink: "CF-4", stage: .resting, started: false),
               "CF-5": SeenCard(title: "Five", shortLink: "CF-5", stage: .dropped, started: false),
               "CF-8": SeenCard(title: "Dev", shortLink: "CF-8", stage: .resting, started: false),
               "CF-9": SeenCard(title: "Prod", shortLink: "CF-9", stage: .resting, started: false)]
    return d
}

private let descs = ["CF-1": task("acme/web"), "CF-2": task("acme/web"), "CF-3": task("acme/api"), "CF-4": task("acme/web"),
                     "CF-5": task("acme/web"), "CF-8": "Topic: Saved cart\nStage: dev\nRepo: acme/web\n", "CF-9": "Topic: Saved cart\nStage: prod\nRepo: acme/web\n"]

@Suite struct SinglePRConvertTests {
    @Test("SC1 unfinished tasks go to the feature branch, prod is replaced by the single PR stage") func converts() throws {
        let c = try singlePRConversion(deliverable(), descs: descs, settings: nil).get()
        #expect(c.branch == "feature/saved-cart")
        #expect(Set(c.descs.keys) == ["CF-2", "CF-3", "CF-4"])
        #expect(c.descs["CF-3"] == "Topic: Saved cart\nType: build\nRepo: acme/api\nBase: feature/saved-cart\nDepends on: none\n\n## Acceptance criteria\n- [ ] AC1 tests pass\n")
        #expect(c.started == ["CF-2"] && c.discard == "CF-9")
        #expect(c.prod.stage == .prod && c.prod.repo == "acme/web" && c.prod.title == "[Storefront] Saved cart: prod stage")
        #expect(c.prod.desc.contains("\nSingle PR: on\n") && c.prod.desc.contains("--head feature/saved-cart"))
        #expect(c.prod.desc.contains("\nRepos: acme/api, acme/web\n"))
        // Production waits for every task, never for the dev stage.
        #expect(c.prod.dependsOn == ["CF-1", "CF-2", "CF-3", "CF-4"])
        #expect(c.prod.desc.contains("Depends on: X1 CF-1, X2 CF-2, X3 CF-3, X4 CF-4\n"))
        #expect(c.prod.desc.contains("in production"))
    }

    @Test("SC2 a branch already named on a card is kept, and cards on it are left alone") func keepsBranch() throws {
        var mine = descs
        mine["CF-4"] = task("acme/web", base: "feature/pi-x")
        let c = try singlePRConversion(deliverable(), descs: mine, settings: nil).get()
        #expect(c.branch == "feature/pi-x")
        #expect(Set(c.descs.keys) == ["CF-2", "CF-3"] && c.descs["CF-2"]?.contains("\nBase: feature/pi-x\n") == true)
        #expect(c.prod.desc.contains("--head feature/pi-x"))
    }

    @Test("SC3 refused when it can't be converted safely") func refusals() {
        func problem(_ change: (inout Deliverable) -> Void, descs given: [String: String] = descs) -> SinglePRConversionProblem? {
            var d = deliverable()
            change(&d)
            if case .failure(let p) = singlePRConversion(d, descs: given, settings: nil) { return p }
            return nil
        }
        #expect(problem { $0.singlePR = true } == .alreadySinglePR)
        #expect(problem { $0.acceptedAt = noon } == .accepted)
        #expect(problem { $0.stages = [] } == .noStages)
        #expect(problem { $0.stages[0] = Stage(kind: .local, card: "CF-7") } == .localStage)
        #expect(problem { $0.stages.removeLast() } == .noProdStage)
        #expect(problem { $0.cards["CF-9"]?.started = true } == .prodStarted)
        #expect(problem { $0.stages[2].decided = .approved } == .prodStarted)
        var missing = descs
        missing["CF-3"] = nil
        #expect(problem({ _ in }, descs: missing) == .unreadable(card: "CF-3"))
        // A done task's description is not needed.
        missing = descs
        missing["CF-1"] = nil
        #expect(problem({ _ in }, descs: missing) == nil)
    }

    @Test("SC4 after writing the cards the deliverable is single PR with the new prod card as rollout") func mutation() {
        var d = deliverable()
        d.convertToSinglePR(prodCard: "CF-20")
        #expect(d.isSinglePR && d.rollout == "CF-20")
        #expect(d.stages.map(\.card) == [nil, "CF-8", "CF-20"])
        #expect(stageFixBranch(d) == "feature/saved-cart")
    }

    @Test("SC5 every word is in SinglePRConvert.xcstrings and shows in pt-BR") func words() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/SinglePRConvert.xcstrings"))
        #expect(catalogProblems(data).isEmpty)
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        let keys = sourceLiterals(try sourceLines("Sources/CherryCore/SinglePRConvert.swift"))
            .filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        #expect(keys.count == 16)
        for key in keys { #expect(strings[key] != nil, "\(key) is not in SinglePRConvert.xcstrings") }
        let pt = try catalogHook("pt-BR")
        #expect(withCoreText(pt) { singlePRConvertButton() } == "Converter para PR único…")
        #expect(withCoreText(pt) { singlePRConvertProblemText(.unreadable(card: "CF-3")) }.contains("CF-3"))
        let c = try singlePRConversion(deliverable(), descs: descs, settings: nil).get()
        let summary = withCoreText(pt) { singlePRConvertSummary(c, titles: ["CF-2": "Two"]) }
        #expect(summary.contains("feature/saved-cart") && summary.contains("Two (CF-2)") && summary.split(separator: "\n").count == 3)
    }

    @Test("SC5 the app code and the panel have no bare text") func noBareText() throws {
        for file in ["Sources/CherryFlow/AppModel+SinglePRConvert15.swift", "Sources/CherryFlow/DeliverablesView.swift"] {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: "SinglePRConvert") == [], "\(file)")
        }
    }
}
