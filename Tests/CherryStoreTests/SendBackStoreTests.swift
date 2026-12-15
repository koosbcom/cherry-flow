import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-287: CherryAgent's side of a send-back. A conditional move never overwrites a column the dispatcher just gave a card,
// and the iPad shows an approval only under a check the Mac app made for that ask and head. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private let pr = URL(string: "https://github.com/acme/garden/pull/59")!
private let head = "fb83cc2a1b2c3d4e5f60718293a4b5c6d7e8f901"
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

private func folder() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-sb-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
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

    @Test("CF-287 the iPad shows an approval only under a fresh check for that ask and head") func remoteApprovals() throws {
        let s = try board(), dir = try folder()
        var state = CardState(shortLink: "Aaaa1111", repo: "acme/garden", phase: .approval, builder: "thread-build-7", pr: pr, head: head)
        let router = Router(store: s, dispatcher: { DispatcherData(cards: ["CF-1": state]) }, support: dir, now: { noon })
        func decisions() throws -> [[String: Any]] {
            let r = router.handle(HTTPRequest(method: "GET", path: "/remote/snapshot"))
            return (try JSONSerialization.jsonObject(with: r.body) as? [String: Any])?["decisions"] as? [[String: Any]] ?? []
        }
        func share(_ c: SharedApprovalCheck) throws { try JSONEncoder().encode(["CF-1": c]).write(to: approvalChecksFile(folder: dir)) }
        let ask = TrelloComment(at: noon.addingTimeInterval(-600), text: askText)

        // No check from the Mac: not shown, so the iPad never offers to merge an unchecked PR.
        #expect(try decisions().isEmpty)
        // A check for this ask and head: shown, with the merge choice.
        try share(SharedApprovalCheck(ask: ask, head: head, problem: nil, at: noon.addingTimeInterval(-60)))
        let shown = try decisions()
        #expect(shown.count == 1 && (shown[0]["options"] as? [[String: Any]])?.contains { $0["action"] as? String == "openPR" } == true)
        // A failed check: shown as the problem, never as ready to merge.
        try share(SharedApprovalCheck(ask: ask, head: head, problem: "gh: not logged in", at: noon.addingTimeInterval(-60)))
        let failed = try decisions()
        #expect(failed.count == 1 && failed[0]["question"] as? String == "Cherry Flow could not check this pull request")
        #expect((failed[0]["options"] as? [[String: Any]])?.contains { $0["recommended"] as? Bool == true } == false)
        // Too old, a new head, or another phase: hidden again.
        try share(SharedApprovalCheck(ask: ask, head: head, problem: nil, at: noon.addingTimeInterval(-20 * 60)))
        #expect(try decisions().isEmpty)
        try share(SharedApprovalCheck(ask: ask, head: head, problem: nil, at: noon.addingTimeInterval(-60)))
        state.head = "0a1b2c3d4e5f60718293a4b5c6d7e8f90112233"
        #expect(try decisions().isEmpty)
        state.head = head; state.phase = .ci
        #expect(try decisions().isEmpty)
    }
}
