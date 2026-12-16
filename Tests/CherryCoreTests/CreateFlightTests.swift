import Foundation
import Testing
@testable import CherryCore

// CF-335: the cards flying into To Do after Create.
@Suite struct CreateFlightTests {
    @Test("the probe's big feature passes the plan check, in creation order", arguments: [5, 24, 40])
    func manyCardsIsAValidPlan(_ n: Int) throws {
        let d = SampleFeature.manyCards(n, project: "Storefront", repo: "acme/storefront", at: noon)
        let plan = try #require(d.plan)
        #expect(plan.cards.count == n)
        #expect(d.phase == .review)
        #expect(checkPlan(plan, deliverable: d.deliverable, project: d.project, repos: ["acme/storefront"], existing: []).isEmpty)
    }
}

@Suite struct CreateFlightScheduleTests {
    private func refs(_ n: Int) -> [String] { (1...n).map { "D\($0)" } }

    @Test("S1 many cards: every card leaves within the spread and the count steps a few times, not once per card", arguments: [20, 24, 40, 80])
    func manyCards(_ n: Int) {
        let f = CreateFlight(refs: refs(n), reduceMotion: false)
        #expect(f.animated)
        #expect(f.legs.count == n)
        #expect((f.legs.last?.delay ?? 0) <= CreateFlight.spread + 1e-9)
        #expect(f.ticks.count <= Int(((CreateFlight.spread + CreateFlight.tickGap) / CreateFlight.tickGap).rounded(.up)) + 1)
        #expect(f.ticks.count < n)
        #expect(f.closeAfter < 1.5)
    }

    @Test("S2 few cards: they leave a twentieth of a second apart and each one is counted")
    func fewCards() {
        let f = CreateFlight(refs: refs(3), reduceMotion: false)
        #expect(f.legs.map(\.delay) == [0, 0.05, 0.1])
        #expect(f.ticks.map(\.count) == [1, 2, 3])
        #expect(f.ticks.map(\.at).allSatisfy { $0 >= CreateFlight.flight })
    }

    @Test("S3 the cards leave in creation order and the count ends at every card", arguments: [1, 2, 5, 24])
    func orderAndTotal(_ n: Int) {
        let plan = SampleFeature.manyCards(max(n, 3), project: "Storefront", repo: "acme/storefront", at: noon).plan!
        let order = orderForCreation(plan)
        let f = CreateFlight(refs: order, reduceMotion: false)
        #expect(f.legs.map(\.ref) == order)
        #expect(f.legs.map(\.delay) == f.legs.map(\.delay).sorted())
        #expect(f.ticks.last?.count == order.count)
        #expect(f.ticks.map(\.count) == f.ticks.map(\.count).sorted())
        #expect(f.ticks.map(\.at) == f.ticks.map(\.at).sorted())
        #expect(f.closeAfter > (f.ticks.last?.at ?? 0))
    }

    @Test("S4 with Reduce Motion every card is in To Do at once, with no stagger")
    func reduceMotion() {
        let f = CreateFlight(refs: refs(24), reduceMotion: true)
        #expect(!f.animated)
        #expect(f.legs.allSatisfy { $0.delay == 0 })
        #expect(f.ticks == [CreateFlight.Tick(at: 0, count: 24)])
        #expect(f.closeAfter <= 0.4)
    }

    @Test("no cards: nothing to count")
    func noCards() {
        #expect(CreateFlight(refs: [], reduceMotion: false).ticks.isEmpty)
        #expect(CreateFlight(refs: [], reduceMotion: true).ticks.isEmpty)
        #expect(CreateFlight(refs: ["D1"], reduceMotion: false).delay("D9") == nil)
    }
}
