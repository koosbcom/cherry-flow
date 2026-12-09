import Foundation
import Testing
@testable import CherryCore

// Gaps found by the independent review of 2026-12-09. See specs/step-1d-review-fixes.md.

private struct Shelf {
    var book = DeliverableBook()
    var lists: [String: [TrelloCard]] = [:]
    var states: [String: CardState] = [:]

    mutating func put(_ link: String, _ list: String, phase: Phase? = nil) {
        for k in lists.keys { lists[k]?.removeAll { $0.shortLink == link } }
        lists[list, default: []].append(card(link, "[Storefront] Task \(link)", desc: "Repo: acme/storefront\n", labels: ["PI-33"], active: noon))
        states["id-\(link)"] = phase.map { CardState(shortLink: link, repo: "acme/storefront", phase: $0, phaseAt: ago(5)) }
    }
    var data: DispatcherData { DispatcherData(cards: states) }
    var board: [FeatureCard] { featureCards(lists.map { TrelloList(name: $0.key, cards: $0.value) }, dispatcher: data, repos: ["acme/storefront"], features: book.features) }
    mutating func make() -> Bool { book.save(Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "Upload", rollout: "id-ROLL0001"), board: board, dispatcher: data) }
    mutating func look() -> [String] { book.look(board, dispatcher: data).map(\.id) }
    var d: Deliverable { book.deliverables.first ?? Deliverable(project: "", feature: "", name: "missing") }
}

@Suite struct ReviewFixesTests {
    @Test("G1 a pause asked for while checking an unclear post stops the group") func busyAfterPost() async {
        let reader = TrelloReader(boardID: "b", key: "K", token: "T"), writer = TrelloWriter(key: "K", token: "T")
        let state = DispatcherData(cards: ["id-1": CardState(shortLink: "A", phase: .asking, phaseAt: ago(30), askAt: ago(30))])
        let answer = PendingAnswer(id: "id-1", title: "T", text: "go on", typed: false, ask: TrelloComment(at: ago(30), text: "Q"), sendAt: noon)
        let comments = json(#"[{"date":"2026-12-08T11:30:00.000Z","data":{"text":"Dispatcher | Sergio ask: Q"}}]"#)
        let calls = Counter()
        let r = await AnswerSender(reader: reader, writer: writer, dispatcher: { state }, web: { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST" { return (nil, Data()) }
            if path.hasSuffix("/actions") { return await calls.next() == 0 ? (200, comments) : (429, Data()) }
            return (200, json(#"{"closed":false,"list":{"name":"Needs Sergio"}}"#))
        }, pause: { _ in }).send(answer)
        guard case .unsure(let why) = r else { Issue.record("expected unsure, got \(r)"); return }
        #expect(why.contains(trelloBusy))

        let group = await sendTogether(["a", "b", "c"], pause: {}) { $0 == "a" ? .unsure("not sure") : .sent(AnswerWindow(askAt: noon)) }
        #expect(group == GroupResult(sent: [], held: ["b", "c"]))
    }

    @Test("G2 an answer is followed until it is picked up, lost or stopped, also after a warning and a restart") func following() throws {
        let window = AnswerWindow(askAt: ago(10), phaseAt: ago(10))
        var f = FollowedAnswer(card: "id-1", window: window, title: "T", at: ago(4))
        #expect(f.update(.waiting, now: ago(3.5)) == nil) // 30 s
        let warning = f.update(.waiting, now: noon)
        #expect(warning?.contains("3 minutes") == true && !f.finished)
        #expect(f.update(.waiting, now: noon) == nil) // once
        let back = try JSONDecoder().decode(FollowedAnswer.self, from: JSONEncoder().encode(f))
        #expect(back == f)
        var lost = back
        #expect(lost.update(.lost, now: noon)?.contains("T3") == true && lost.finished)
        var stopped = back
        #expect(stopped.update(.stopped, now: noon) != nil && stopped.finished)
        var picked = back
        #expect(picked.update(.pickedUp, now: noon) == nil && picked.finished && picked.pickedAt == noon)
    }

    @Test("G3 a failed-review reply too long for Trello says so instead of offering to send") func tooLong() throws {
        let long = String(repeating: "x", count: 9000)
        let ask = TrelloComment(at: noon, text: "Verifier failed it 3 times, after a decider round.\nLatest findings:\n1. **AC1.** a")
        let r = try #require(failedReview(ask: ask, comments: [], full: "1. **AC1.** a \(long)\n2. **AC2.** b \(long)"))
        let text = try #require(r.reply(fixing: [1, 2], rest: .leaveOut))
        #expect(answerProblem(text, AnswerWindow(askAt: noon, resumeTo: "building")) != nil)
        #expect(r.replyProblem(fixing: [1, 2], rest: .leaveOut)?.contains("16,384") == true)
        #expect(r.replyProblem(fixing: [1], rest: .leaveOut) == nil)
    }

    @Test("G4 a card in a list Cherry Flow does not know counts as unfinished") func unknownList() {
        var s = Shelf()
        s.put("ROLL0001", "Done", phase: .done); s.put("AAAA1111", "Building", phase: .building)
        _ = s.make(); _ = s.look()
        #expect(s.d.status != .ready)
        s.put("AAAA1111", "QA")
        #expect(s.look().isEmpty && s.d.status != .ready)
        s.put("AAAA1111", "Done", phase: .done)
        #expect(s.look() == ["d"] && s.d.status == .ready)
    }

    @Test("G5 a problem text that can no longer be saved is reported, not dropped") func complaintRefused() {
        var s = Shelf()
        s.put("ROLL0001", "Done"); _ = s.make(); _ = s.look()
        s.put("NEWW0001", "Ready"); _ = s.look()
        #expect(s.book.complain("d", "The bar stops at 90%") == false)
        s.put("NEWW0001", "Done"); _ = s.look()
        #expect(s.book.complain("d", "The bar stops at 90%") == true)
    }
}

private actor Counter {
    var n = 0
    func next() -> Int { defer { n += 1 }; return n }
}
