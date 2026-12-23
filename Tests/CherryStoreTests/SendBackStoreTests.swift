import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

// CF-287: CherryAgent's side of a send-back. A conditional move never overwrites a column the dispatcher just gave a card,
// and the iPad drops an approval the Mac sent back, as the Mac does. Every sample is invented.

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

    @Test("CF-287 F12 the iPad hides an approval the Mac sent back, held or followed, and shows a newer ask") func remoteSentBack() throws {
        let s = try board()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-sb-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = CardState(shortLink: "Aaaa1111", repo: "acme/garden", phase: .approval, builder: "thread-build-7", pr: pr, head: head)
        let router = Router(store: s, dispatcher: { DispatcherData(cards: ["CF-1": state]) }, support: dir, now: { noon })
        func decisions() throws -> [[String: Any]] {
            let r = router.handle(HTTPRequest(method: "GET", path: "/remote/snapshot"))
            return (try JSONSerialization.jsonObject(with: r.body) as? [String: Any])?["decisions"] as? [[String: Any]] ?? []
        }
        // CF-494 F8: before conflict verification, the merge approval is withheld on the iPad too: it shows as being checked.
        func checking() throws -> Bool {
            let d = try decisions()
            return d.count == 1 && d[0]["question"] as? String == "Checking for merge conflicts" && d[0]["answerWindow"] is NSNull
        }
        #expect(try checking())
        let ask = try #require(latestAsk(try decodeComments(s.comments("CF-1", limit: 10))))
        // Once verified MERGEABLE for this PR+head+ask at base A, the approval shows.
        let baseA = "aaaa111122223333444455556666777788889999"
        let baseB = "bbbb111122223333444455556666777788889999"
        var ledger = SendBackLedger()
        ledger.recordBaseHead(repo: "acme/garden", branch: "main", sha: baseA, cards: ["CF-1": state])
        ledger.verifiedApprovals["CF-1"] = ApprovalVerification(pr: pr, head: head, ask: ask, baseBranch: "main", baseHead: baseA, verifiedAt: noon)
        try JSONEncoder().encode(ledger).write(to: sendBackLedgerFile(folder: dir))
        #expect(try decisions().count == 1 && !checking())
        // CF-494 F8: when persisted baseHeads advances to base B (even within TTL), the iPad immediately suspends CF-1.
        var baseMovedOnly = ledger
        baseMovedOnly.baseHeads[baseHeadKey(repo: "acme/garden", branch: "main")] = baseB
        try JSONEncoder().encode(baseMovedOnly).write(to: sendBackLedgerFile(folder: dir))
        #expect(try checking())
        // Recording base B via the shared ledger helper also prunes CF-1's stale verification and keeps the approval off /remote/snapshot.
        ledger.recordBaseHead(repo: "acme/garden", branch: "main", sha: baseB, cards: ["CF-1": state])
        #expect(ledger.verifiedApprovals["CF-1"] == nil)
        try JSONEncoder().encode(ledger).write(to: sendBackLedgerFile(folder: dir))
        #expect(try checking())
        // Escalated conflict: replaces the merge approval with the help explanation listing conflicting files and both intents.
        let conflicts = [ConflictSideSummary(file: "Sources/Config.swift", baseIntent: "raise timeout", branchIntent: "add rate limit")]
        let helpText = conflictHelpRequest(pr: pr, baseBranch: "main", reason: "Still conflicting", conflicts: conflicts)
        var escalated = SendBackLedger()
        escalated.conflictHelp["CF-1"] = ConflictHelpState(pr: pr, baseBranch: "main", head: head, ask: ask, reason: "Still conflicting", conflicts: conflicts, helpText: helpText)
        try JSONEncoder().encode(escalated).write(to: sendBackLedgerFile(folder: dir))
        let escalatedDecisions = try decisions()
        #expect(escalatedDecisions.count == 1)
        let q = try #require(escalatedDecisions.first?["question"] as? String)
        #expect(q.contains("Sources/Config.swift") && q.contains("Base (main): raise timeout") && q.contains("PR branch: add rate limit"))
        let opts = try #require(escalatedDecisions.first?["options"] as? [[String: Any]])
        #expect(!opts.contains { ($0["action"] as? String) == "reply" })
        // The head moved before the click on the Mac: the send-back is held and the old approval is dropped on the iPad too.
        ledger = SendBackLedger()
        ledger.held["CF-1"] = HeldSendBack(note: "keep the old API", ask: ask)
        ledger.handled["CF-1"] = ask
        try JSONEncoder().encode(ledger).write(to: sendBackLedgerFile(folder: dir))
        #expect(try decisions().isEmpty)
        // Sent back directly: hidden as well.
        ledger = SendBackLedger()
        ledger.handled["CF-1"] = ask
        try JSONEncoder().encode(ledger).write(to: sendBackLedgerFile(folder: dir))
        #expect(try decisions().isEmpty)
    }

    @Test("CF-287 F4 a send-back's move depends on the clicked approval: a newer dispatcher ask refuses it and stays in Needs you") func moveDependsOnApproval() throws {
        let s = try board()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-sb-move-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = CardState(shortLink: "Aaaa1111", repo: "acme/garden", phase: .approval, builder: "thread-build-7", pr: pr, head: "0a1b2c3d4e5f60718293a4b5c6d7e8f90112233")
        let router = Router(store: s, dispatcher: { DispatcherData(cards: ["CF-1": state]) }, support: dir, now: { noon })
        let clicked = try #require(latestAsk(try decodeComments(s.comments("CF-1"))))
        let clickedID = try #require(clicked.id)
        // The dispatcher asks again (a new head passed review) before the old send-back's move lands.
        let newerText = "approve to ship. Verifier PASS on 0a1b2c3; all checks: pass. Level B."
        try s.comment("CF-1", "Dispatcher | Sergio ask: \(newerText)\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-60))
        let late = try route(router, CherryWriter().move(card: "CF-1", toList: "l-build", ifIn: "l-need", since: clickedID))
        let afterLate = try list(s)
        #expect(late.status == 409 && afterLate == "l-need")
        // The new decision shows once verified for the new head and ask.
        let now = try #require(latestAsk(try decodeComments(s.comments("CF-1"))))
        #expect(now.text.hasPrefix(newerText) && now.id != clickedID)
        var ledger = SendBackLedger()
        ledger.verifiedApprovals["CF-1"] = ApprovalVerification(pr: pr, head: "0a1b2c3d4e5f60718293a4b5c6d7e8f90112233", ask: now, verifiedAt: noon)
        try JSONEncoder().encode(ledger).write(to: sendBackLedgerFile(folder: dir))
        let snap = router.handle(HTTPRequest(method: "GET", path: "/remote/snapshot"))
        let decisions = (try JSONSerialization.jsonObject(with: snap.body) as? [String: Any])?["decisions"] as? [[String: Any]] ?? []
        #expect(decisions.count == 1 && decisions[0]["card"] as? String == "CF-1")
        // A user's comment after the ask (the send-back's own note) does not count; the current ask's id lets it move.
        try s.comment("CF-1", "Sent back to the builder from approval (on 0a1b2c3). This is not a review send-back.", by: .user)
        let ok = try route(router, CherryWriter().move(card: "CF-1", toList: "l-build", ifIn: "l-need", since: now.id))
        let afterOK = try list(s)
        #expect(ok.status == 200 && afterOK == "l-build")
        // A malformed id is refused, never ignored.
        #expect(try route(router, CherryWriter().move(card: "CF-1", toList: "l-need", ifIn: "l-build", since: "x")).status != 200)
    }
}
