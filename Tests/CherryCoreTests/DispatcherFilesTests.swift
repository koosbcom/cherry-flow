import Foundation
import Testing
@testable import CherryCore

@Suite struct DispatcherFilesTests {
    @Test("T1 loads cards from state") func loadsCards() throws {
        let cards = try loadState(json(#"{"cards":{"c1":{"shortLink":"AAAA1111","business":"storefront","repo":"acme/storefront","phase":"verifying","phaseAt":1796731200000,"startedAt":1796727600000,"blocked":1,"builder":"thread:b","verifier":"thread:v","decision":{"thread":"thread:d","ask":"x"},"pr":"https://github.com/acme/storefront/pull/7","newField":{"a":1}}},"groom":{}}"#))
        let c = try #require(cards["c1"])
        #expect(c.shortLink == "AAAA1111" && c.repo == "acme/storefront" && c.phase == .verifying)
        #expect(c.phaseAt == noon && c.startedAt == ago(60) && c.blocked == 1)
        #expect(c.builder == "thread:b" && c.verifier == "thread:v" && c.decider == "thread:d")
        #expect(c.pr?.absoluteString == "https://github.com/acme/storefront/pull/7")
    }

    @Test("T2 ignores a cut-off last event") func cutOffLine() {
        let events = loadEvents(json(#"""
        {"t":"2026-12-08T11:00:00.000Z","card":"AAAA1111","to":"starting"}
        {"t":"2026-12-08T11:00:01.000Z","act":"comment AAAA1111: moved to: building","dry":false}
        {"t":"2026-12-08T11:30:00.000Z","card":"AAAA1111","from":"starting","to":"building"}
        {"t":"2026-12-08T11:45:00.000Z","card":"AAAA1111","from":"buil
        """#))
        #expect(events == [PhaseEvent(at: ago(60), card: "AAAA1111", to: .starting), PhaseEvent(at: ago(30), card: "AAAA1111", to: .building)])
    }

    @Test("T3 keeps unknown phases") func unknownPhase() throws {
        let cards = try loadState(json(#"{"cards":{"c1":{"shortLink":"AAAA1111","phase":"dancing"}}}"#))
        #expect(cards["c1"]?.phase == .unknown("dancing"))
    }

    @Test("T4 keeps last good data") func keepsLastGood() {
        struct Broken: Error {}
        let good = refreshed(Source<Int>(), at: ago(5)) { 42 }
        let stale = refreshed(good, at: noon) { throw Broken() }
        #expect(good.value == 42 && good.lastGood == ago(5) && good.problem == nil)
        #expect(stale.value == 42 && stale.lastGood == ago(5) && stale.problem != nil)
    }
}
