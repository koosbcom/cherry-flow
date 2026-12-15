import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-287: CherryAgent's side of a send-back. A conditional move never overwrites a column the dispatcher just gave a card.
// Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private let askText = "approve to ship. Verifier PASS on fb83cc2; all checks: pass. Level B."

private func board() throws -> Store {
    let s = try Store(path: ":memory:", now: { noon })
    _ = try s.importBoard(Data("""
    {"id":"b1","lists":[{"id":"l-build","name":"Building","pos":3},{"id":"l-verify","name":"Verifying","pos":4},{"id":"l-need","name":"Needs Sergio","pos":5}],
     "cards":[{"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Garden] Water schedule","desc":"Repo: acme/garden","idList":"l-need","pos":1}]}
    """.utf8), actions: Data("[]".utf8))
    try s.comment("CF-1", "Dispatcher | Sergio ask: \(askText)\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-600))
    return s
}

private func route(_ router: Router, _ request: URLRequest) throws -> HTTPResponse {
    let x = try #require(agentRoute(request))
    let parts = x.target.split(separator: "?", maxSplits: 1)
    let query = parts.count > 1 ? formDecode(String(parts[1])) : [:]
    var headers = Dictionary(uniqueKeysWithValues: x.headers.map { ($0.key.lowercased(), $0.value) })
    headers["x-cherry-author"] = "user"
    return router.handle(HTTPRequest(method: x.method, path: String(parts[0]), query: query, headers: headers, body: x.body))
}

/// The list CF-1 is in, as the board shows it.
private func list(_ s: Store) throws -> String? {
    let all = try JSONSerialization.jsonObject(with: s.lists()) as? [[String: Any]] ?? []
    return all.first { (($0["cards"] as? [[String: Any]]) ?? []).contains { $0["id"] as? String == "CF-1" } }?["id"] as? String
}

@Suite struct SendBackStoreTests {
    @Test("CF-287 a conditional move happens only while the card is where the app expects it") func conditionalMove() throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        // The dispatcher already moved the card on: the app's move from Needs you is refused and changes nothing.
        try s.move("CF-1", toList: "l-verify", by: .dispatcher)
        let late = try route(router, CherryWriter().move(card: "CF-1", toList: "l-build", ifIn: "l-need"))
        let afterLate = try list(s)
        #expect(late.status == 409 && afterLate == "l-verify")
        // Still in Needs you: it moves.
        try s.move("CF-1", toList: "l-need", by: .dispatcher)
        let ok = try route(router, CherryWriter().move(card: "CF-1", toList: "l-build", ifIn: "l-need"))
        let afterOK = try list(s)
        #expect(ok.status == 200 && afterOK == "l-build")
        // A move without the condition still works as before.
        #expect(try route(router, CherryWriter().move(card: "CF-1", toList: "l-need")).status == 200)
    }
}
