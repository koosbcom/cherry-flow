import Foundation
import Testing
@testable import CherryCore

@Suite struct FeatureEstimateTests {
    let hour: TimeInterval = 3_600

    /// A past card in repo `repo` that took `agents` hours of agent time and `you` hours waiting.
    func past(_ id: String, project: String = "Storefront", repo: String = "acme/shop", type: String = "build", agents: Double, you: Double = 0, done: Bool = true) -> PastCard {
        PastCard(id: id, project: project, repo: repo, type: type, title: "Card \(id)", agents: agents * hour, you: you * hour, done: done)
    }
    /// A planned card. `type` goes into its `Type:` line.
    func planned(_ ref: String, repo: String = "acme/shop", type: String = "build", after: [String] = [], like: [String] = []) -> CardDraft {
        CardDraft(ref: ref, title: "[Storefront] \(ref)", repo: repo, desc: "Topic: Cart\nType: \(type)\nRepo: \(repo)\n", dependsOn: after, lookAlikes: like)
    }
    func estimate(_ cards: [CardDraft], _ history: [PastCard], calibration: Calibration = Calibration(), seed: UInt64 = 7) -> FeatureEstimate? {
        estimateFeature(FeaturePlan(cards: cards), history: history, calibration: calibration, runs: 2_000, seed: seed)
    }
    func hours(_ t: TimeInterval?) -> Double? { t.map { ($0 / hour * 100).rounded() / 100 } }

    // MARK: R70.a

    @Test("R70.a past cards split time like cycleTime and keep running cards by their age") func pastCardsFromEvents() {
        let events = history("A", [(240, .building), (120, .approval), (60, .done)])
            + history("B", [(90, .building), (30, .asking)])
        let cards = [
            card("A", "[Storefront] Keep the cart", desc: "Topic: Cart\nType: fix\nRepo: acme/shop · Path: cart\n"),
            card("B", "[Storefront] Show totals", desc: "Type: build\nRepo: acme/api\n"),
            card("C", "[Storefront] Never started", desc: "Type: build\nRepo: acme/api\n"),
        ]
        let got = pastCards(events: events, cards: cards, now: noon)
        #expect(got.map(\.id) == ["A", "B"])
        let a = got.first { $0.id == "A" }, b = got.first { $0.id == "B" }
        #expect(a == PastCard(id: "A", project: "Storefront", repo: "acme/shop", type: "fix", title: "Keep the cart", agents: 2 * hour, you: 1 * hour, done: true))
        #expect(b == PastCard(id: "B", project: "Storefront", repo: "acme/api", type: "build", title: "Show totals", agents: 1 * hour, you: 0.5 * hour, done: false))
    }

    @Test("R70.a card type comes from the Type line") func typeFromLine() {
        #expect(typeLine("Topic: Cart\nType: infra\nRepo: a/b") == "infra")
        #expect(typeLine("Repo: a/b") == nil)
    }

    // MARK: R70.b

    @Test("R70.b the same seed gives the same estimate") func deterministic() {
        let history = (1...20).map { past("P\($0)", agents: Double($0) + Double($0 * $0) / 97, you: Double($0 % 3) / 7) }
        let cards = [planned("D1"), planned("D2", after: ["D1"]), planned("D3")]
        let one = estimate(cards, history, seed: 42), two = estimate(cards, history, seed: 42)
        #expect(one != nil && one == two)
        let runs = (0..<5).compactMap { estimate(cards, history, seed: UInt64($0)) }
        #expect(Set(runs.map(\.total.p50)).count > 1)
    }

    @Test("R70.b default run count is 10,000") func defaultRuns() {
        let history = [past("P1", agents: 1)]
        let e = estimateFeature(FeaturePlan(cards: [planned("D1")]), history: history, calibration: Calibration(), seed: 1)
        #expect(hours(e?.total.p50) == 1)
    }

    // MARK: R70.c

    @Test("R70.c reference class: look-alikes, then repo and type, then repo, then the project") func fallbackOrder() {
        let history = [
            past("L", repo: "acme/web", type: "audit", agents: 5),
            past("RT", repo: "acme/shop", type: "build", agents: 2),
            past("R", repo: "acme/shop", type: "fix", agents: 3),
            past("O", repo: "acme/web", type: "build", agents: 7),
        ]
        #expect(hours(estimate([planned("D1", like: ["L"])], history)?.total.p50) == 5)
        #expect(hours(estimate([planned("D1", like: ["GONE"])], history)?.total.p50) == 2)
        let repoOnly = estimate([planned("D1", type: "ci")], history)
        #expect(hours(repoOnly?.total.p85) == 3 && (hours(repoOnly?.total.p50) ?? 0) >= 2)
        #expect(repoOnly?.sample == 2)
        let project = estimate([planned("D1", repo: "acme/new", type: "ci")], history)
        #expect(hours(project?.total.p85) == 7 && project?.sample == 4)
    }

    @Test("R70.c running cards alone do not make a repo-and-type class") func repoTypeNeedsDone() {
        let history = [past("RUN", type: "build", agents: 9, done: false), past("R", type: "fix", agents: 3)]
        // Falls back to the repo, where the running card still counts by its age.
        #expect(estimate([planned("D1")], history)?.sample == 2)
    }

    @Test("R70.c agents and you are drawn together from one past card") func drawnTogether() {
        let history = [past("A", agents: 1, you: 0), past("B", agents: 0, you: 1)]
        let e = estimate([planned("D1")], history)
        #expect(hours(e?.total.p50) == 1 && hours(e?.total.p85) == 1)
    }

    // MARK: R70.d

    @Test("R70.d a running card counts as at least its age") func runningAtLeastAge() {
        let alone = estimate([planned("D1")], [past("RUN", agents: 5, done: false)])
        #expect(hours(alone?.total.p50) == 5 && hours(alone?.total.p85) == 5)
        // Done cards took longer than the running card's age so far: it is stretched to match.
        let longer = estimate([planned("D1")], [past("RUN", agents: 5, done: false), past("D", agents: 8)])
        #expect(hours(longer?.total.p50) == 8 && hours(longer?.total.p85) == 8)
        // Done cards were quicker: the running card still counts as its age, never less.
        let quicker = estimate([planned("D1")], [past("RUN", agents: 5, done: false), past("D", agents: 1)])
        #expect(hours(quicker?.total.p85) == 5)
    }

    // MARK: R70.e

    @Test("R70.e parallel cards take the longest, never the sum") func parallelMax() {
        let history = [past("S", repo: "acme/shop", agents: 1), past("W", repo: "acme/web", agents: 2)]
        let parallel = estimate([planned("D1", repo: "acme/shop"), planned("D2", repo: "acme/web")], history)
        #expect(hours(parallel?.total.p50) == 2)
        let chain = estimate([planned("D1", repo: "acme/shop"), planned("D2", repo: "acme/web", after: ["D1"])], history)
        #expect(hours(chain?.total.p50) == 3)
    }

    @Test("R70.e percentiles come from whole runs, not summed per card") func noAddedPercentiles() {
        // Each card is 1 h or 9 h, half the time. Two in parallel: the slower is 9 h three runs in four.
        let history = [past("A", agents: 1), past("B", agents: 9)]
        let e = estimate([planned("D1"), planned("D2")], history)
        #expect(hours(e?.perCard["D1"]?.p85) == 9 && hours(e?.perCard["D2"]?.p85) == 9)
        #expect(hours(e?.total.p50) == 9 && hours(e?.total.p85) == 9)
        let p85Sum = (e?.perCard["D1"]?.p85 ?? 0) + (e?.perCard["D2"]?.p85 ?? 0)
        #expect(e?.total.p85 != p85Sum)
    }

    @Test("R70.e dependencies on existing cards are ignored") func existingDependency() {
        let e = estimate([planned("D1", after: ["CF-12"]), planned("D2", after: ["D1"])], [past("A", agents: 2)])
        #expect(hours(e?.total.p50) == 4)
    }

    // MARK: R70.f

    @Test("R70.f per-card ranges, split and critical path") func shape() {
        let history = [past("S", repo: "acme/shop", agents: 3, you: 1), past("W", repo: "acme/web", agents: 1)]
        let e = estimate([planned("D1", repo: "acme/web"), planned("D2", repo: "acme/shop"), planned("D3", repo: "acme/web", after: ["D1", "D2"])], history)
        #expect(hours(e?.total.p50) == 5)
        #expect(e?.criticalPath == ["D2", "D3"])
        #expect(hours(e?.perCard["D2"]?.p50) == 4 && hours(e?.perCard["D1"]?.p85) == 1)
        // Shares on the path: D2 is 3/4 agents, D3 is all agents; mean 7/8 of 5 h.
        #expect(hours(e?.agents) == 4.38 && hours(e?.you) == 0.63)
    }

    // MARK: R70.g

    @Test("R70.g sample counts distinct past cards, low confidence under 11") func sampleSize() {
        let ten = (1...10).map { past("P\($0)", agents: Double($0)) }
        let few = estimate([planned("D1")], ten)
        #expect(few?.sample == 10 && few?.lowConfidence == true)
        let eleven = estimate([planned("D1")], ten + [past("P11", agents: 11)])
        #expect(eleven?.sample == 11 && eleven?.lowConfidence == false)
    }

    @Test("R70.g empty history gives no estimate") func emptyHistory() {
        #expect(estimate([planned("D1")], []) == nil)
    }

    // MARK: R70.h

    @Test("R70.h calibration needs three samples and is clamped") func calibration() {
        var c = Calibration()
        c.record(repo: "acme/shop", estimated: hour, actual: 2 * hour)
        c.record(repo: "acme/shop", estimated: hour, actual: 2 * hour)
        #expect(c.factor(repo: "acme/shop") == 1)
        c.record(repo: "acme/shop", estimated: hour, actual: 1.5 * hour)
        #expect(c.factor(repo: "acme/shop") == 2)
        #expect(c.factor(repo: "acme/web") == 1)

        var high = Calibration(), low = Calibration()
        for _ in 0..<3 { high.record(repo: "r/x", estimated: hour, actual: 10 * hour); low.record(repo: "r/x", estimated: hour, actual: 0.1 * hour) }
        #expect(high.factor(repo: "r/x") == 3 && low.factor(repo: "r/x") == 0.5)
    }

    @Test("R70.h calibration scales draws for its repo only, and round-trips") func calibrationApplied() throws {
        var c = Calibration()
        for _ in 0..<3 { c.record(repo: "acme/shop", estimated: hour, actual: 2 * hour) }
        let history = [past("S", repo: "acme/shop", agents: 1), past("W", repo: "acme/web", agents: 1)]
        #expect(hours(estimate([planned("D1", repo: "acme/shop")], history, calibration: c)?.total.p50) == 2)
        #expect(hours(estimate([planned("D1", repo: "acme/web")], history, calibration: c)?.total.p50) == 1)
        let back = try JSONDecoder().decode(Calibration.self, from: JSONEncoder().encode(c))
        #expect(back == c && back.factor(repo: "acme/shop") == 2)
    }

    // MARK: R70.i

    @Test("R70.i says where the actual landed, with hours") func landedStrings() {
        let e = FeatureEstimate(total: Range85(p50: 6 * hour, p85: 9 * hour), agents: 4 * hour, you: 2 * hour, perCard: [:], criticalPath: [], sample: 12, lowConfidence: false)
        #expect(landed(actual: 7 * hour, estimate: e) == "estimated 6–9 h, now 7 h, between p50 and p85")
        #expect(landed(actual: 4 * hour, estimate: e) == "estimated 6–9 h, now 4 h, below p50")
        #expect(landed(actual: 12 * hour, estimate: e) == "estimated 6–9 h, now 12 h, above p85")
        #expect(landed(actual: 1.5 * hour, estimate: e) == "estimated 6–9 h, now 1.5 h, below p50")
    }
    // MARK: Checker follow-ups

    @Test("R70.a stopped time counts for nobody, ci and waiting count as agents") func pastCardsPhases() {
        let events = history("A", [(300, .building), (240, .ci), (200, .waiting), (180, .stopped), (120, .building), (90, .asking), (60, .done)])
        let got = pastCards(events: events, cards: [card("A", desc: "Type: build\nRepo: acme/shop\n")], now: noon)
        #expect(hours(got.first?.agents) == 2.5 && hours(got.first?.you) == 0.5 && got.first?.done == true)
    }

    @Test("R70.c the last fallback level is the project, never another project's cards") func projectLevel() {
        let history = [past("OTHER", project: "Backoffice", repo: "acme/web", agents: 9), past("MINE", repo: "acme/web", agents: 1)]
        let e = estimate([planned("D1", repo: "acme/new", type: "ci")], history)
        #expect(hours(e?.total.p85) == 1 && e?.sample == 1)
        #expect(estimate([planned("D1", repo: "acme/new")], [past("OTHER", project: "Backoffice", repo: "acme/web", agents: 9)]) == nil)
    }

    @Test("R70.e a chain's p85 is not the sum of its cards' p85") func chainNotSummed() {
        // Each card is 1, 2 or 9 h. Chained, 18 h happens one run in nine, so p85 is 11 h, not 9 + 9.
        let history = [past("A", agents: 1), past("B", agents: 2), past("C", agents: 9)]
        let e = estimate([planned("D1"), planned("D2", after: ["D1"])], history)
        let p85Sum = (e?.perCard["D1"]?.p85 ?? 0) + (e?.perCard["D2"]?.p85 ?? 0)
        #expect(hours(p85Sum) == 18 && hours(e?.total.p85) == 11)
    }

    @Test("R70.b a fixed seed and history give pinned numbers") func pinned() {
        let history = (1...12).map { past("P\($0)", repo: $0 % 2 == 0 ? "acme/shop" : "acme/web", agents: Double($0) / 3, you: Double($0 % 4) / 5) }
        let cards = [planned("D1", repo: "acme/web"), planned("D2", repo: "acme/shop"), planned("D3", repo: "acme/web", after: ["D1", "D2"])]
        let e = estimateFeature(FeaturePlan(cards: cards), history: history, calibration: Calibration(), runs: 10_000, seed: 2026)
        #expect(hours(e?.total.p50) == 5.6)
        #expect(hours(e?.total.p85) == 7.2)
        #expect(e?.criticalPath == ["D2", "D3"])
    }

    @Test("R70.e a dependency cycle still gives an estimate") func cycle() {
        let e = estimate([planned("D1", after: ["D2"]), planned("D2", after: ["D1"])], [past("A", agents: 2)])
        #expect(e != nil && hours(e?.total.p50) == 4)
    }
}
