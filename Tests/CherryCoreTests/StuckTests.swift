import Foundation
import Testing
@testable import CherryCore

@Suite struct StuckTests {
    func reason(_ phase: Phase, silent: Double?, blocked: Int = 0) -> String? {
        let state = CardState(shortLink: "AAAA1111", phase: phase, phaseAt: ago(200), builder: "b", verifier: "v", decider: "d", blocked: blocked)
        let t3 = silent.map { m in T3Activity(["b", "v", "d"].map { T3Thread(id: $0, updatedAt: ago(m), active: true) }) }
        return stuckReason(card("AAAA1111"), state, list: .building, t3: t3, known: [], now: noon)
    }

    @Test("T16 silence over 30 minutes") func silence() {
        #expect(reason(.building, silent: 31) == "No activity for 31 min")
        #expect(reason(.building, silent: 29) == nil)
    }

    @Test("T17 waiting, unknown and CI are not stuck") func notStuck() {
        #expect(reason(.building, silent: 90) != nil) // control: the same silence does count while building
        #expect(reason(.asking, silent: 90) == nil)
        #expect(reason(.approval, silent: 90) == nil)
        #expect(reason(.ci, silent: 90) == nil)
        #expect(reason(.building, silent: nil) == nil)
    }

    @Test("T18 repeated blocks") func blocks() {
        #expect(reason(.building, silent: 1, blocked: 2) == "Blocked 2 times")
        #expect(reason(.building, silent: 1, blocked: 1) == nil)
    }

    @Test("T19 dependency that does not exist") func dependency() {
        let c = card("AAAA1111", desc: "Type: build\nDepends on: D5 deployed\n")
        #expect(stuckReason(c, nil, list: .toDo, t3: nil, known: ["BBBB2222"], now: noon) == "Depends on a card that was not found")
        let ok = card("AAAA1111", desc: "Depends on: D5 BBBB2222 merged")
        #expect(stuckReason(ok, nil, list: .toDo, t3: nil, known: ["BBBB2222"], now: noon) == nil)
    }
}
