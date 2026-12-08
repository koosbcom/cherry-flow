import Foundation
import Testing
@testable import CherryCore

private let pr = URL(string: "https://github.com/acme/storefront/pull/7")!
private func decisions(_ asks: [(String, String)], change: (inout CardState) -> Void = { _ in }) -> [Decision] {
    var states: [String: CardState] = [:], comments: [String: [TrelloComment]] = [:]
    for (link, ask) in asks {
        var s = CardState(shortLink: link, repo: "acme/\(link.lowercased())", phase: .asking, phaseAt: ago(30), askAt: ago(30), pr: pr, resumeTo: "ci")
        change(&s)
        states["id-\(link)"] = s
        comments["id-\(link)"] = [TrelloComment(at: ago(30), text: "Dispatcher | Sergio ask: \(ask)")]
    }
    return buildSnapshot(trello: [TrelloList(name: "Needs Sergio", cards: asks.map { card($0.0) })], dispatcher: DispatcherData(cards: states), t3: nil, comments: comments, now: noon).decisions
}
private func links(_ d: [Decision]) -> Set<String> { Set(d.compactMap { $0.card?.shortLink }) }
private let verifier = "Verifier run failed: error. Reply anything to re-run verification."
private let none = "No green required CI on https://github.com/acme/storefront/pull/7 after 60 min (state: none)."
private let pending = "No green required CI on https://github.com/acme/storefront/pull/7 after 60 min (state: pending)."
private let waiting = "Still waiting after 3 business days: https://github.com/acme/storefront/pull/7 is not merged. Nudge them? Reply anything and I keep waiting."

@Suite struct TogetherTests {
    @Test("D1 groups what needs the same harmless reply") func same() {
        let g = groups(decisions([("A", verifier), ("B", "Stopped after 3 blocks. Builder is blocked (agent-error): error"), ("C", "Builder is blocked (no-result): ended twice"), ("D", "Dispatcher error 3x in ci: HTTP 502. Reply anything to retry."),
                                  ("E", pending), ("F", pending), ("G", waiting), ("H", waiting), ("I", "Verifier gave no VERDICT line (thread t). Reply anything to re-run verification.")]))
        #expect(Set(g.map(\.label)) == ["Try again", "Check again", "Keep waiting"])
        #expect(links(g.first { $0.label == "Try again" }?.decisions ?? []) == ["A", "B", "C", "D", "I"])
        #expect(links(g.first { $0.label == "Check again" }?.decisions ?? []) == ["E", "F"])
        #expect(links(g.first { $0.label == "Keep waiting" }?.decisions ?? []) == ["G", "H"])
        for group in g { for d in group.decisions { #expect(d.recommended?.action == .copyAndOpen(group.reply)) } }
        #expect(groups(decisions([("A", verifier), ("B", pending)])).isEmpty) // one of each is no group
    }

    @Test("D2 keeps everything else single") func never() {
        let asks = ["approve to ship. Verifier PASS on 1a2b3c4.", "Could not start the builder: t3 failed. Check T3, then reply \"retry\".", "Builder is blocked (env): please confirm the deletion", "Builder is blocked (ci-flaky): still queued",
                    "Builder is blocked (access): needs a key", "Verifier failed it 3 times, after a decider round. Latest findings:\n1. x", "Builder asks: \(verifier)", "Builder is blocked (decision): \(verifier)", none, "Something new"]
        for ask in asks { #expect(groups(decisions([("A", ask), ("B", ask), ("C", ask)])).isEmpty, "\(ask.prefix(40))") }
        #expect(groups(decisions([("A", verifier), ("B", verifier)]) { $0.phase = .stopped }).isEmpty)
        #expect(groups(decisions([("A", verifier), ("B", verifier)]) { $0.scopedReview = true }).isEmpty)
        #expect(groups(decisions([("A", verifier), ("B", verifier)]) { $0.resumeTo = "starting" }).isEmpty)
        #expect(groups(decisions([("A", verifier), ("B", verifier)])).count == 1)
    }

    @Test("D3 lists checks that do not exist apart") func noChecks() {
        let d = decisions([("A", none), ("B", pending), ("C", "Builder asks: why \(none)"), ("D", verifier)])
        #expect(links(withoutChecks(d)) == ["A"])
        #expect(withoutChecks(d).first?.card?.repo == "acme/a")
        #expect(withoutChecks(decisions([("A", none)]) { $0.phase = .stopped }).isEmpty)
    }

    @Test("D4 one undo takes back all of them") func undo() {
        let ask = TrelloComment(at: ago(30), text: "x"), three = ["a", "b", "c"].map { (card: $0, title: "Task \($0)", ask: ask) }
        var box = Outbox()
        let added = box.addTogether(three, text: "Retry from where you stopped.", group: "g", now: noon)
        #expect(added == ["a", "b", "c"] && Set(box.items.map(\.sendAt)) == [noon.addingTimeInterval(5)] && box.items.allSatisfy { $0.group == "g" && !$0.typed })
        let early = box.begin("a", now: noon.addingTimeInterval(4.9)), back = box.undoTogether("g")
        #expect(early == nil && back.map(\.id) == ["a", "b", "c"] && box.items.isEmpty)
        _ = box.addTogether(three, text: "Retry from where you stopped.", group: "h", now: noon)
        _ = box.add(card: "d", title: "Other", text: "yes", typed: true, ask: ask, now: noon)
        let first = box.begin("a", now: noon.addingTimeInterval(5)), rest = box.undoTogether("h")
        #expect(first?.id == "a" && rest.map(\.id) == ["b", "c"])
        #expect(box.items.map(\.id) == ["a", "d"]) // what is being sent, and the answer that is not part of it
    }

    @Test("D5 skips cards that have an answer, and reads older files") func skips() throws {
        let ask = TrelloComment(at: ago(30), text: "x")
        var box = Outbox()
        _ = box.add(card: "b", title: "B", text: "mine", typed: true, ask: ask, now: noon)
        let added = box.addTogether(["a", "b"].map { (card: $0, title: $0, ask: ask) }, text: "Retry", group: "g", now: noon)
        #expect(added == ["a"] && box.items.map(\.text) == ["mine", "Retry"])
        let again = try JSONDecoder().decode(Outbox.self, from: JSONEncoder().encode(box))
        #expect(again == box)
        let old = #"{"items":[{"id":"x","title":"T","text":"per line","typed":true,"ask":{"at":0,"text":"q"},"sendAt":5,"sending":false}]}"#
        let read = try JSONDecoder().decode(Outbox.self, from: json(old))
        #expect(read.items.map(\.id) == ["x"] && read.items.first?.group == nil)
    }

    @Test("D6 sends one after the other and stops when Trello asks for it") func oneByOne() async {
        let w = AnswerWindow(askAt: noon)
        func run(_ results: [String: SendResult]) async -> (GroupResult, [String]) {
            var log: [String] = []
            let r = await sendTogether(["a", "b", "c", "d"], pause: { log.append("pause") }, send: { log.append($0); return results[$0] })
            return (r, log)
        }
        let all = await run(["a": .sent(w), "b": .sent(w), "c": .sent(w), "d": .sent(w)])
        #expect(all.0 == GroupResult(sent: ["a", "b", "c", "d"]) && all.1 == ["a", "pause", "b", "pause", "c", "pause", "d"])
        let some = await run(["a": .sent(w), "b": .notSent("The card was archived."), "c": .unsure("?"), "d": .sent(w)])
        #expect(some.0 == GroupResult(sent: ["a", "d"]))
        let busy = await run(["a": .sent(w), "b": .notSent(trelloBusy), "c": .sent(w), "d": .sent(w)])
        #expect(busy.0 == GroupResult(sent: ["a"], held: ["c", "d"]) && busy.1 == ["a", "pause", "b"])
        let taken = await run(["a": .sent(w)]) // the others were taken back
        #expect(taken.0 == GroupResult(sent: ["a"]))
    }

    @Test("D7 a request for a pause is recognized at every step") func busy() async {
        let reader = TrelloReader(boardID: "b", key: "K", token: "T"), writer = TrelloWriter(key: "K", token: "T")
        let state = DispatcherData(cards: ["id-1": CardState(shortLink: "A", phase: .asking, phaseAt: ago(30), askAt: ago(30))])
        let answer = PendingAnswer(id: "id-1", title: "T", text: "go on", typed: false, ask: TrelloComment(at: ago(30), text: "Q"), sendAt: noon)
        for step in ["card", "comments", "post"] {
            let r = await AnswerSender(reader: reader, writer: writer, dispatcher: { state }, web: { request in
                let path = request.url?.path ?? "", kind = request.httpMethod == "POST" ? "post" : path.hasSuffix("/actions") ? "comments" : "card"
                if kind == step { return (429, Data()) }
                return (200, kind == "card" ? json(#"{"closed":false,"list":{"name":"Needs Sergio"}}"#) : json(#"[{"date":"2026-12-08T11:30:00.000Z","data":{"text":"Dispatcher | Sergio ask: Q"}}]"#))
            }, pause: { _ in }).send(answer)
            #expect(r == .notSent(trelloBusy), "\(step)")
        }
    }
}
