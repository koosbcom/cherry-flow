import Foundation
import Testing
@testable import CherryCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite struct BoardWireTests {
    @Test("T5 only builds GET requests, for the agent") func onlyGet() {
        let reader = AgentReader(boardID: "board123")
        for r in [reader.board(), reader.comments(card: "id-1"), reader.card("id-1")] {
            #expect(r.httpMethod == "GET" && r.httpBody == nil)
            #expect(r.url?.scheme == "http" && r.url?.host == "cherry-agent")
            #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(agentRoute(r) != nil)
        }
        #expect(reader.board().url?.path == "/1/boards/board123/lists")
        #expect(reader.comments(card: "id-1").url?.path == "/1/cards/id-1/actions")
        #expect(reader.card("id-1").url?.path == "/1/cards/id-1")
    }

    @Test("T6 polls slower when hidden") func hidden() {
        var s = PollSchedule()
        #expect(s.next(visible: true, lastStatus: 200) == 60)
        #expect(s.next(visible: false, lastStatus: 200) == 300)
    }

    @Test("T7 backs off on 429") func backsOff() {
        var s = PollSchedule()
        let waits = (0..<5).map { _ in s.next(visible: true, lastStatus: 429) }
        #expect(waits == [120, 240, 480, 900, 900])
        #expect(s.next(visible: true, lastStatus: 200) == 60)
    }

    @Test("T8 skips comments already read") func comments() {
        let c = card("AAAA1111", active: ago(10))
        #expect(needsComments(card: c, fetched: [:]))
        #expect(needsComments(card: c, fetched: ["id-AAAA1111": ago(20)]))
        #expect(!needsComments(card: c, fetched: ["id-AAAA1111": ago(10)]))
    }
}
