import Foundation
import Testing
@testable import CherryCore

// CF-380: what one tick costs. 200 invented cards spread over every list, with records in every phase the engine moves, on fakes
// that answer at once. The limit is the same on every platform (decided 2026-12-17): 2 s. Fixture setup stays out of the
// timed block.

@Suite struct DispatcherTickCostTests {
    @Test("T46 one tick over 200 cards < 2 s")
    func twoHundredCards() async throws {
        let lists = ListKind.allCases
        var cards: [BoardCard] = []
        for i in 0..<200 {
            let list = lists[i % lists.count], repo = i % 2 == 0 ? "acme/pilot" : "acme/other"
            var desc = "Topic: Invented \(i)\nType: build\nRepo: \(repo) · Path: src\nDepends on: none\n## Goal\nx"
            if list == .toDo && i % 3 == 0 { desc += "\n## Open questions\n- [NEEDS CLARIFICATION: colour of the button — default: blue — owner: Pat]" }
            cards.append(BoardCard(id: "CF-\(1000 + i)", list: list, title: "[Alpha] Invented task \(i)", desc: desc))
        }
        var w = try FlowWorld(cards, config: flowConfig(decider: true))
        let phases: [ListKind: DispatcherPhase] = [.building: .building, .verifying: .ci, .needsYou: .asking]
        for (i, c) in cards.enumerated() {
            guard let phase = phases[c.list] else { continue }
            var s = DispatcherCardRecord(shortLink: c.id, business: "Alpha", repo: i % 2 == 0 ? "acme/pilot" : "acme/other", startedAt: flowStart)
            s.phase = phase; s.phaseAt = flowStart; s.builder = "B\(i)"; s.askAt = flowStart
            if phase != .building { s.pr = "https://github.com/\(s.repo)/pull/\(i)" }
            if i % 4 == 0 { w.t3.fake.statuses["B\(i)"] = .finished(at: flowStart.addingTimeInterval(60)); w.t3.fake.replies["B\(i)"] = "RESULT: PR https://github.com/\(s.repo)/pull/\(i)" }
            w.engine.state.cards[c.id] = s
            if phase == .asking { w.board.notes[c.id] = [CardComment(date: flowStart.addingTimeInterval(120), text: "go on")] }
        }
        w.clock.advance(5)

        let elapsed = await ContinuousClock().measure { await w.tick() }
        print("T46 one tick over 200 cards: \(elapsed)")
        #expect(elapsed < .seconds(2))
        #expect(w.t3.fake.calls.count > 50, "the tick did the work")
    }
}
