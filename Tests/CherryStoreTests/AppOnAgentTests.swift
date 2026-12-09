import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

// Spec: specs/step-3e-app.md. The app's own requests, answered by the real router.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }

@Suite struct AppOnAgentTests {
    @Test("E7 the app's reads and writes work on CherryAgent as they did on Trello") func appRequests() throws {
        let s = try Store(path: ":memory:", now: Clock().tick)
        let a = tid(90, "aaaaaaaaaaaaaaaa")
        _ = try s.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-back","name":"Backlog","pos":0},{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2},{"id":"l-need","name":"Needs Sergio","pos":5},{"id":"l-disc","name":"Discarded","pos":8}],
         "labels":[{"id":"lab1","name":"PI-33","color":"green"}],
         "cards":[{"id":"\(a)","shortLink":"Aaaa1111","name":"[Shop] One","desc":"Repo: acme/shop","idList":"l-need","pos":1,"idLabels":["lab1"]}]}
        """.utf8), actions: Data("[]".utf8))
        for n in 0..<80 { try s.comment("CF-1", "Dispatcher | step \(n)", by: .dispatcher) }
        let router = Router(store: s, dispatcher: { nil })
        func send(_ r: URLRequest) throws -> (Int, Data) {
            let x = try #require(agentRoute(r))
            let parts = x.target.split(separator: "?", maxSplits: 1)
            let res = router.handle(HTTPRequest(method: x.method, path: String(parts[0]), query: parts.count > 1 ? formDecode(String(parts[1])) : [:],
                                                headers: Dictionary(uniqueKeysWithValues: x.headers.map { ($0.key.lowercased(), $0.value) }), body: x.body))
            return (res.status, res.body)
        }
        let reader = TrelloReader(boardID: "b1", key: "k", token: "t"), writer = TrelloWriter(key: "k", token: "t")
        let (status, board) = try send(reader.board())
        #expect(status == 200)
        let lists = try decodeLists(board)
        let card = try #require(lists.first { $0.name == "Needs Sergio" }?.cards.first)
        #expect(card.id == "CF-1" && card.shortLink == "Aaaa1111" && card.labels == ["PI-33"] && card.desc == "Repo: acme/shop")
        #expect(listIDs(board)[.ready] == "l-ready")
        #expect(try decodeComments(send(reader.comments(card: "CF-1")).1).count == 80) // the app asks for up to 200
        #expect(try send(reader.card("CF-1")).0 == 200)
        #expect(try send(writer.comment(card: "CF-1", text: "retry")).0 == 200)
        let last = try s.changes(since: .distantPast).last
        #expect(last?.author == "user" && last?.detail == "retry")
        let w = CherryWriter()
        #expect(try send(w.move(card: "CF-1", toList: "l-ready")).0 == 200)
        #expect(try decodeLists(send(reader.board()).1).first { $0.name == "Ready" }?.cards.first?.id == "CF-1")
        let (made, body) = try send(w.create(list: "l-todo", name: "[Shop] Typed by hand", desc: "Repo: acme/shop"))
        #expect(made == 200 && String(decoding: body, as: UTF8.self).contains("CF-2"))
        #expect(try send(w.comment(card: "CF-2", text: "override: smaller")).0 == 200)
        #expect(try s.changes(since: .distantPast).filter { $0.author == "user" }.map(\.kind) == ["comment", "move", "create", "comment"])
    }

    @Test("E8 the app's files move from Trello ids to CF ids") func rewriteFiles() throws {
        let s = try Store(path: ":memory:", now: Clock().tick)
        let a = tid(90, "aaaaaaaaaaaaaaaa"), b = tid(60, "bbbbbbbbbbbbbbbb")
        _ = try s.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l1","name":"To Do","pos":1}],
         "cards":[{"id":"\(a)","shortLink":"Aaaa1111","name":"one","idList":"l1","pos":1},{"id":"\(b)","shortLink":"Bbbb2222","name":"two","idList":"l1","pos":2}]}
        """.utf8), actions: Data("[]".utf8))
        let file = #"{"features":{"\#(a)":"PI-33"},"deliverables":[{"rollout":"\#(b)","cards":{"\#(a)":{"stage":"done"},"\#(b)":{"stage":"moving"}},"note":"see Aaaa1111","name":"\#(a) in text stays"}],"board":"b1"}"#
        let (out, changed) = try rewriteIDs(Data(file.utf8), store: s)
        let text = String(decoding: out, as: UTF8.self)
        #expect(changed == 4)
        #expect(text.contains(#""CF-1":"PI-33""#) && text.contains(#""rollout":"CF-2""#) && text.contains(#""CF-1":{"stage":"done"}"#))
        #expect(text.contains("see Aaaa1111") && text.contains("\(a) in text stays") && text.contains(#""board":"b1""#)) // only whole ids
        let again = try rewriteIDs(out, store: s)
        #expect(again.changed == 0)
        let back = try rewriteIDs(out, store: s, toTrello: true) // for an undo
        #expect(back.changed == 4 && String(decoding: back.data, as: UTF8.self).contains(#""rollout":"\#(b)""#))
    }
}
