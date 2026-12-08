import Foundation
import Testing
@testable import CherryCore

@Suite struct CycleTimeTests {
    /// A card that finished an hour ago after `agent` minutes of building, then `you` minutes of approval.
    func finished(_ id: String, agent: Double, you: Double = 0) -> [PhaseEvent] {
        history(id, [(60 + agent + you, .building), (60 + you, .approval), (60, .done)])
    }
    func minutes(_ t: TimeInterval?) -> Double? { t.map { ($0 / 60 * 10).rounded() / 10 } }

    @Test("T20 median of odd and even counts") func median() {
        let odd = finished("A", agent: 60) + finished("B", agent: 120) + finished("C", agent: 600)
        #expect(minutes(cycleTime(odd, only: nil, now: noon)?.median) == 120)
        #expect(minutes(cycleTime(finished("A", agent: 60) + finished("B", agent: 120), only: nil, now: noon)?.median) == 90)
    }

    @Test("T21 splits by each card's share") func split() {
        let r = cycleTime(finished("A", agent: 30, you: 30) + finished("B", agent: 30, you: 90) + finished("C", agent: 150, you: 450), only: nil, now: noon)
        #expect(minutes(r?.agents) == 40 && minutes(r?.you) == 80 && r?.tasks == 3)
        let parked = cycleTime(history("D", [(160, .building), (140, .waiting), (110, .asking), (60, .done)]), only: nil, now: noon)
        #expect(minutes(parked?.agents) == 50 && minutes(parked?.you) == 50)
    }

    @Test("T22 restarted card") func restarted() {
        let r = cycleTime(history("A", [(300, .starting), (300, .building), (240, .stopped), (120, .starting), (120, .asking), (60, .done)]), only: nil, now: noon)
        #expect(minutes(r?.median) == 240)
        #expect(minutes(r?.agents) == 120 && minutes(r?.you) == 120)
    }

    @Test("T23 empty window and project filter") func filters() {
        let old = history("OLD", [(32 * 1440, .building), (31 * 1440, .done)])
        #expect(cycleTime(old, only: nil, now: noon) == nil)
        let both = old + finished("A", agent: 60) + finished("B", agent: 120)
        #expect(minutes(cycleTime(both, only: ["A"], now: noon)?.median) == 60)
    }
}
