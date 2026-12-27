import Foundation
import Testing
@testable import CherryCore

private let asked = ago(30)
private let question = CardComment(at: asked, text: "Dispatcher | Sergio ask: Builder asks: per line or per invoice?\nReply with a comment on this card; I pass it on and resume.")
private func ms(_ d: Date) -> Int { Int(d.timeIntervalSince1970 * 1000) }
private func state(_ phase: Phase, _ link: String = "AAAA1111") -> CardState { CardState(shortLink: link, phase: phase, phaseAt: asked, askAt: asked) }
private func yes(_ a: Answerable) -> Bool { if case .yes = a { true } else { false } }
private func why(_ a: Answerable) -> String? { if case .no(let s) = a { s } else { nil } }
private let stateJSON = """
{"cards":{
 "id-1":{"shortLink":"AAAA1111","phase":"asking","phaseAt":\(ms(asked)),"askAt":\(ms(asked)),"resume":{"to":"starting"},"pr":null},
 "id-2":{"shortLink":"BBBB2222","phase":"approval","askAt":\(ms(asked)),"pr":"https://github.com/acme/storefront/pull/7","pi34Attempted":true},
 "id-3":{"shortLink":"CCCC3333","phase":"asking","askAt":\(ms(asked)),"resume":{"to":"ci"},"pr":"https://github.com/acme/storefront/pull/7"},
 "id-4":{"shortLink":"DDDD4444","phase":"asking","askAt":\(ms(asked)),"resume":{"to":"ci"},"pr":"https://github.com/acme/storefront/pull/8"}},
 "groom":{"id-5":{"phase":"escalated","askAt":\(ms(asked)),"escalated":[{"line":"- a","question":"a"},{"line":"- b","question":"b"}]},
          "id-6":{"phase":"running","thread":"t"},"id-7":{"access":"a key"}}}
"""
private func loaded() throws -> DispatcherData { DispatcherData(cards: try loadState(json(stateJSON)), readiness: try loadReadiness(json(stateJSON))) }

@Suite struct AnsweringTests {
    @Test("A4 who can be answered") func who() throws {
        let d = try loaded()
        #expect(answerable(card: "id-1", dispatcher: d, comments: []) == .yes(AnswerWindow(askAt: asked, phaseAt: asked, resumeTo: "starting")))
        #expect(answerable(card: "id-5", dispatcher: d, comments: []) == .yes(AnswerWindow(askAt: asked, questions: 2)))
        for id in ["id-6", "id-7", "id-unknown"] { #expect(why(answerable(card: id, dispatcher: d, comments: []))?.isEmpty == false, "\(id)") }
        var reasons: [String] = []
        for phase in [Phase.approval, .stopped, .done, .building, .starting, .ci, .verifying, .deciding, .waiting, .unknown("dancing")] {
            let a = answerable(card: "x", dispatcher: DispatcherData(cards: ["x": state(phase)]), comments: [])
            #expect(why(a)?.isEmpty == false, "\(phase)")
            reasons.append(why(a) ?? "")
        }
        #expect(Set(reasons.prefix(4)).count == 4) // merge, stopped, done and working are told apart
        var noTime = state(.asking); noTime.askAt = nil
        #expect(!yes(answerable(card: "x", dispatcher: DispatcherData(cards: ["x": noTime]), comments: [])))
    }

    @Test("A5 cards under a scoped review take no reply") func scoped() throws {
        let d = try loaded()
        #expect(!yes(answerable(card: "id-2", dispatcher: d, comments: [])))
        #expect(!yes(answerable(card: "id-3", dispatcher: d, comments: []))) // only shares the pull request
        #expect(yes(answerable(card: "id-4", dispatcher: d, comments: [])))
        #expect(yes(answerable(card: "id-1", dispatcher: d, comments: []))) // having no pull request is not sharing one
    }

    @Test("A6 already answered") func answered() {
        let d = DispatcherData(cards: ["x": state(.asking)], readiness: ["y": Readiness(askAt: asked, questions: 1)])
        for id in ["x", "y"] {
            #expect(yes(answerable(card: id, dispatcher: d, comments: [question])))
            #expect(yes(answerable(card: id, dispatcher: d, comments: [question, CardComment(at: ago(40), text: "per line"), CardComment(at: ago(5), text: "Trello Desk | moved it")])))
            #expect(why(answerable(card: id, dispatcher: d, comments: [CardComment(at: ago(5), text: "per line"), question]))?.contains("answered") == true)
        }
    }

    @Test("A7 decisions carry their ask") func carry() {
        let c = card("AAAA1111"), lists = [CardList(name: "Needs Sergio", cards: [c])], d = DispatcherData(cards: [c.id: state(.asking)])
        let read = buildSnapshot(boardLists: lists, dispatcher: d, t3: nil, comments: [c.id: [question]], now: noon).decisions[0]
        #expect(read.ask == latestAsk([question]))
        #expect(read.answer == .yes(AnswerWindow(askAt: asked, phaseAt: asked)))
        let unread = buildSnapshot(boardLists: lists, dispatcher: d, t3: nil, comments: [c.id: [question]], unread: [c.id], now: noon).decisions[0]
        #expect(unread.ask == nil && !yes(unread.answer))
        let none = buildSnapshot(boardLists: lists, dispatcher: d, t3: nil, now: noon).decisions[0]
        #expect(none.ask == nil && !yes(none.answer))
    }

    @Test("A8 recognizes the dispatcher's signature rule") func signature() {
        let long = String(repeating: "a", count: 40)
        for t in ["Dispatcher | hi", "Trello Desk | hi", "  Trello Desk | hi", "\n\nAB | x", "use A |", long + " |", "Option A | Option B", "  a | b"] { #expect(looksSigned(t), "\(t)") }
        for t in ["use A", "a | b", long + "a | x", "use A|B", "first line\nuse A | B", "", " |", "| a | b |"] { #expect(!looksSigned(t), "\(t)") }
    }

    @Test("A9 refuses what would be misread") func refuses() {
        let open = AnswerWindow(askAt: asked, resumeTo: "building"), start = AnswerWindow(askAt: asked, resumeTo: "starting")
        for t in ["", "  \n ", "Sergio | per line", "override: per line", " Override: x", String(repeating: "a", count: 16_385)] { #expect(answerProblem(t, open)?.isEmpty == false, "\(t.prefix(20))") }
        for t in ["per line", "Retry the checks.", "I would override: no", String(repeating: "a", count: 16_384)] { #expect(answerProblem(t, open) == nil, "\(t.prefix(20))") }
        for t in ["retry", " Retry\n"] { #expect(answerProblem(t, start) == nil) }
        for t in ["retry.", "yes", "retry please"] { #expect(answerProblem(t, start)?.contains("retry") == true, "\(t)") }
    }

    @Test("A10 explains what gets cut") func cut() {
        let open = AnswerWindow(askAt: asked, resumeTo: "building"), one = AnswerWindow(askAt: asked, questions: 1), three = AnswerWindow(askAt: asked, questions: 3)
        func text(_ n: Int) -> String { String(repeating: "a", count: n) }
        #expect(answerNotes(text(600), one, kind: .question).isEmpty)
        #expect(answerNotes(text(601), one, kind: .question).contains { $0.contains("600") })
        #expect(answerNotes(text(300) + String(repeating: " ", count: 400) + text(200), one, kind: .question).isEmpty) // spaces are joined first
        #expect(answerNotes("yes", three, kind: .question).contains { $0.contains("3") })
        #expect(answerNotes(text(700), open, kind: .question).isEmpty)
        #expect(answerNotes(text(701), open, kind: .question).contains { $0.contains("700") })
        for t in ["go with A", "Retry with B", "re-run it on C"] { #expect(answerNotes(t, open, kind: .question).count == 1, "\(t)") }
        for t in ["google it", "use A", "Let it go"] { #expect(answerNotes(t, open, kind: .question).isEmpty, "\(t)") }
        for k in [DecisionKind.retryStart, .retryAgent, .checkAgain] { #expect(answerNotes("retry", open, kind: k).isEmpty) }
    }

    @Test("A11 five seconds to undo") func undo() {
        var box = Outbox()
        let r1 = box.add(card: "x", title: "A task", text: "per line", typed: true, ask: question, now: noon)
        #expect(r1)
        let r2 = box.begin("x", now: noon.addingTimeInterval(4.9))
        #expect(r2 == nil)
        #expect(box.items.map(\.sending) == [false])
        let r3 = box.undo("x")
        #expect(r3?.text == "per line")
        #expect(box.items.isEmpty)
        let r4 = box.begin("x", now: noon.addingTimeInterval(60))
        #expect(r4 == nil) // undone stays undone

        let r5 = box.add(card: "x", title: "A task", text: "per invoice", typed: false, ask: question, now: noon)
        #expect(r5)
        let r6 = box.begin("x", now: noon.addingTimeInterval(5))
        #expect(r6?.text == "per invoice")
        let r7 = box.begin("x", now: noon.addingTimeInterval(6))
        #expect(r7 == nil) // only once
        let r8 = box.undo("x")
        #expect(r8 == nil && box.items.count == 1)
        box.finish("x")
        #expect(box.items.isEmpty)
    }

    @Test("A12 one answer per card") func one() {
        var box = Outbox()
        let r9 = box.add(card: "x", title: "A task", text: "first", typed: false, ask: question, now: noon)
        #expect(r9)
        let r10 = box.add(card: "x", title: "A task", text: "second", typed: false, ask: question, now: noon)
        #expect(!r10)
        let r11 = box.add(card: "y", title: "Another", text: "other", typed: false, ask: question, now: noon)
        #expect(r11)
        #expect(box.items.map(\.text) == ["first", "other"])
    }

    @Test("A13 says what happened to an answer after quitting") func quitting() throws {
        var box = Outbox()
        _ = box.add(card: "x", title: "A task", text: "per line", typed: true, ask: question, now: noon)
        _ = box.add(card: "y", title: "Another", text: "go on", typed: false, ask: question, now: noon)
        _ = box.begin("y", now: noon.addingTimeInterval(5))
        let again = try JSONDecoder().decode(Outbox.self, from: JSONEncoder().encode(box))
        #expect(again == box && again.items.count == 2)
        let messages = box.items.map(afterQuitting)
        #expect(messages.first?.contains("was not sent") == true)
        #expect(messages.last?.contains("may have") == true)
    }

    @Test("A18 follows the answer") func follows() {
        let w = AnswerWindow(askAt: asked, phaseAt: asked)
        func result(_ s: CardState?) -> Outcome { outcome(card: "x", sent: w, dispatcher: DispatcherData(cards: s.map { ["x": $0] } ?? [:])) }
        #expect(result(state(.asking)) == .waiting)
        for p in [Phase.building, .ci, .waiting, .done] { #expect(result(state(p)) == .pickedUp, "\(p)") }
        #expect(result(nil) == .pickedUp)
        #expect(result(state(.stopped)) == .stopped)
        var moved = state(.asking); moved.askAt = ago(1)
        #expect(result(moved) == .lost)
        moved.phaseAt = ago(1)
        #expect(result(moved) == .pickedUp) // it went on and asked something new
        let r = AnswerWindow(askAt: asked, questions: 1)
        #expect(outcome(card: "x", sent: r, dispatcher: DispatcherData(readiness: ["x": Readiness(askAt: asked, questions: 1)])) == .waiting)
        #expect(outcome(card: "x", sent: r, dispatcher: DispatcherData(readiness: ["x": Readiness(askAt: ago(1), questions: 1)])) == .pickedUp)
        #expect(outcome(card: "x", sent: r, dispatcher: DispatcherData()) == .pickedUp)
    }
}
