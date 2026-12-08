import Foundation
import Testing
@testable import CherryCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Suite struct TrelloReaderTests {
    @Test("T5 only builds GET requests") func onlyGet() {
        let reader = TrelloReader(boardID: "board123", key: "KEYKEY", token: "TOKTOK")
        for r in [reader.board(), reader.comments(card: "id-1")] {
            #expect(r.httpMethod == "GET" && r.httpBody == nil)
            #expect(r.url?.scheme == "https" && r.url?.host == "api.trello.com")
            let auth = r.value(forHTTPHeaderField: "Authorization") ?? ""
            #expect(auth.contains("KEYKEY") && auth.contains("TOKTOK"))
            let url = r.url?.absoluteString ?? ""
            #expect(!url.contains("KEYKEY") && !url.contains("TOKTOK"))
        }
        #expect(reader.board().url?.path == "/1/boards/board123/lists")
        #expect(reader.comments(card: "id-1").url?.path == "/1/cards/id-1/actions")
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
