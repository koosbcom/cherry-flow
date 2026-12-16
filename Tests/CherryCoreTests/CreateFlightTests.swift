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
