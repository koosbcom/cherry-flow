import Foundation
import Testing
@testable import CherryCore

// Step 7 (2026-12-10): review loops. Every sample is invented.
private func at(_ minutes: Double, _ text: String) -> TrelloComment { TrelloComment(at: ago(minutes), text: text) }
private func started(_ minutes: Double, _ head: String) -> TrelloComment { at(minutes, "Dispatcher | No required CI check on \(head). Verifier started: T3 thread t-\(Int(minutes)) (model).") }
private func failed(_ minutes: Double, _ n: Int, _ finding: String) -> TrelloComment { at(minutes, "Dispatcher | Verifier: FAIL (send-back \(n)/2). Findings sent to builder:\n1. \(finding)") }

/// The shape of the loop seen on 2026-12-10: new files every round, the last three reviews on one commit.
private let drifting: [TrelloComment] = [
    started(120, "1ccdbf6"), failed(100, 1, "`apps/tests/test_care.py:16` T37 raises -> x"),
    started(96, "1a3585a"), failed(80, 2, "`apps/support/e2e.py:66` AC1: a stack -> y"),
    started(76, "f8b4757"), at(60, "Dispatcher | Decider started on: Verifier failed it 3 times. Decide what the builder should do in one last round, or escalate."),
    started(56, "c10ed88"), failed(44, 2, "`apps/support/e2e.py:238` the visibility -> z"),
    started(40, "c10ed88"), at(30, "Dispatcher | Sergio ask: Verifier failed it 3 times, after a decider round. Latest findings:\n1. `.github/workflows/ci.yml:144` hosted -> w"),
    started(20, "c10ed88"), at(5, "Dispatcher | Sergio ask: Verifier failed it 3 times, after a decider round. Latest findings:\n1. `apps/tests/integration/test_send.py:9` sends -> v"),
]

private let driftAsk = """
Round 3: F1–F2 fixed, F3 new (drift). Every earlier finding is fixed, withdrawn or dropped, and the reviewer raised new ones on code it had already seen. Reply "drop F3" to make them follow-ups (dropping every open one accepts this head), or say what the builder must fix.
F3. `src/queue.ts:4` **AC2.** Two sends at once lose one -> keep both
"""
private let capAsk = """
Round 4: F1 fixed, F2 open, F4 new. Verifier failed it 3 times, after a decider round. Open findings:
F2. `src/a.ts:1` still broken -> fix it
F4. `src/b.ts:2` new thing
   with a second line
Reply with what to do; "drop F<n> ..." makes findings follow-ups.
"""

@Suite struct ReviewLoopTests {
    @Test("R120 counts reviews, the commit reviewed most, asks, and whether findings came back") func drift() throws {
        let loop = try #require(reviewLoop(id: "id-x", shortLink: "x", state: nil, events: [], comments: drifting))
        #expect(loop.reviews == 6); #expect(loop.sameCommit == 3); #expect(loop.asks == 2); #expect(loop.repeated == false)
        #expect(loop.looping); #expect(loop.drifting)
        #expect(loop.summary == "6 reviews, 3 on the same commit, no finding came back, 2 asks to you.")
        #expect(loop.reading?.hasPrefix("The reviewer keeps raising new findings") == true)
    }

    @Test("R120 a finding that comes back means the builder is not fixing it") func repeats() throws {
        let comments = [started(50, "aaaaaaa"), failed(40, 1, "`src/a.ts:1` **AC3.** broken"), started(30, "bbbbbbb"), failed(20, 2, "**AC3.** still broken in `src/c.ts`"), started(10, "ccccccc")]
        let loop = try #require(reviewLoop(id: "id-x", shortLink: "x", state: nil, events: [], comments: comments))
        #expect(loop.repeated == true); #expect(!loop.drifting)
        #expect(loop.reading?.hasPrefix("The same findings keep coming back") == true)
    }

    @Test("R120 without comments, phase events and the dispatcher's count still give the reviews") func fromEvents() throws {
        let events = history("x", [(90, .verifying), (80, .building), (60, .verifying), (50, .building)]) + history("other", [(40, .verifying)])
        var state = CardState(shortLink: "x", phase: .building)
        #expect(reviewLoop(id: "id-x", shortLink: "x", state: state, events: events, comments: [])?.reviews == 2)
        state.reviews = 4; state.ledger = [LedgerFinding(id: "F1", text: "a", status: "fixed"), LedgerFinding(id: "F2", text: "b", status: "disputed")]
        let loop = try #require(reviewLoop(id: "id-x", shortLink: "x", state: state, events: events, comments: []))
        #expect(loop.reviews == 4); #expect(loop.repeated == nil)
        #expect(loop.summary == "4 reviews, 1 of 2 findings settled, 1 open.")
        #expect(reviewLoop(id: "id-y", shortLink: "y", state: nil, events: events, comments: []) == nil)
    }

    @Test("R120 the ledger is read from state.json") func ledgerState() throws {
        let data = json(#"{"cards":{"id-x":{"shortLink":"x","phase":"building","reviews":3,"ledger":[{"id":"F1","text":"a","status":"fixed","round":1,"file":"a.ts"},{"id":"F2","text":"b","status":"open","round":3}]}}}"#)
        let s = try #require(try loadState(data)["id-x"])
        #expect(s.reviews == 3); #expect(s.ledger.map(\.id) == ["F1", "F2"]); #expect(s.ledger.filter(\.isOpen).map(\.id) == ["F2"])
        #expect(try loadState(json(#"{"cards":{"id-y":{"shortLink":"y","phase":"done"}}}"#))["id-y"]?.ledger == [])
    }

    @Test("R121 a drift ask recommends moving the new findings to follow-ups") func driftDecision() throws {
        let d = classify(ask: driftAsk, pr: nil)
        #expect(d.kind == .reviewFailed)
        #expect(d.question == "The reviewer keeps finding new things. Move them to follow-ups?")
        #expect(d.recommended?.label == "Move it to follow-ups")
        #expect(d.recommended?.action == .copyAndOpen("drop F3: they become follow-up tasks, and no review may fail because of them."))
    }

    @Test("R121 a ledger ask lets him fix some findings and drop the rest, by id") func ledgerReply() throws {
        let r = try #require(failedReview(ask: TrelloComment(at: noon, text: capAsk), comments: [], full: nil))
        #expect(r.ledger); #expect(r.findings.map(\.number) == [2, 4]); #expect(r.findings.last?.text == "`src/b.ts:2` new thing\n   with a second line")
        let some = try #require(r.reply(fixing: [2], rest: .newTask))
        #expect(some.hasPrefix("drop F4: they become follow-up tasks"))
        #expect(some.contains("Fix F2 in one more round")); #expect(some.contains("F2. `src/a.ts:1` still broken -> fix it")); #expect(!some.contains("F4. "))
        #expect(r.reply(fixing: [], rest: .leaveOut) == "drop F2, F4: leave them out of this task, and no review may fail because of them.\n\nNothing else needs to change on this pull request.")
        #expect(r.notes(fixing: [2], rest: .newTask).isEmpty)
        // The dispatcher reads only the ids after "drop", up to the end of the sentence.
        #expect(some.firstMatch(of: /\bdrop\b([^.;\n]*)/).map { String($0.1) }?.matches(of: /F\d+/).map { String($0.output) } == ["F4"])
    }

    @Test("R122 reviews per finished task, by repo, most first") func perRepo() {
        let cards: [String: CardState] = [
            "a": CardState(shortLink: "a", repo: "org/deals", phase: .done, doneAt: ago(60)),
            "b": CardState(shortLink: "b", repo: "org/deals", phase: .done, doneAt: ago(30)),
            "c": CardState(shortLink: "c", repo: "org/web", phase: .done, doneAt: ago(30)),
            "d": CardState(shortLink: "d", repo: "org/web", phase: .done, doneAt: ago(60 * 24 * 30)),
            "e": CardState(shortLink: "e", repo: "org/web", phase: .building),
        ]
        let events = history("a", [(90, .verifying), (80, .verifying), (70, .verifying)]) + history("b", [(50, .verifying)]) + history("c", [(40, .verifying)])
        let r = reviewsPerTask(cards: cards, events: events, since: ago(60 * 24 * 14))
        #expect(r.map(\.repo) == ["org/deals", "org/web"]); #expect(r.map(\.tasks) == [2, 1]); #expect(r.map(\.reviews) == [2, 1])
    }
}

@Suite struct RefuterLoopRulesTests {
    @Test("R123 the refuter limits acceptance criteria and flags ones only live cloud resources can prove") func refuter() {
        let p = refuterPrompt(plan: FeaturePlan(cards: []), deliverable: DeliverableDraft(feature: "Sync", runsIn: .production))
        #expect(p.contains("none has more than 6 acceptance criteria"))
        #expect(p.contains("9. Provable where it is reviewed"))
        #expect(!p.contains("10. Attached documents"))
    }
}

@Suite struct LedgerAskCountTests {
    @Test("R121 a ledger cap ask without a decider still carries its findings, and the decider's start counts as a failure") func counts() throws {
        let ask = "Round 3: F1 open. Verifier failed it 3 times. Decide what the builder should do in one last round, or escalate.\nOpen findings:\nF1. `a.ts:1` broken -> x"
        let comments = [TrelloComment(at: ago(30), text: "Dispatcher | Verifier: FAIL (send-back 1/2). Round 1: F1 new.\nFindings sent to builder:\nF1. `a.ts:1` broken -> x"),
                        TrelloComment(at: ago(20), text: "Dispatcher | Decider started on: Round 3: F1 open. Verifier failed it 3 times. Decide what (T3 thread t)."),
                        TrelloComment(at: ago(5), text: "Dispatcher | Sergio ask: \(ask)")]
        let r = try #require(failedReview(ask: TrelloComment(at: ago(5), text: ask), comments: comments, full: nil))
        #expect(r.findings.map(\.number) == [1]); #expect(r.failures == 2); #expect(r.problem == nil)
    }
}

@Suite struct DisputeAskTests {
    @Test("7b a dispute ask offers to drop the disputed findings, with or without the list") func dispute() throws {
        let old = classify(ask: "Round 1: F1–F3 disputed. The builder disputes F1, F2, F3 and pushed nothing (head 1193c00). Rule on each disputed finding.", pr: nil)
        #expect(old.kind == .reviewFailed); #expect(old.question == "The builder says these findings are wrong. Move them to follow-ups?")
        #expect(old.recommended?.action == .copyAndOpen("drop F1, F2, F3: they become follow-up tasks, and no review may fail because of them."))
        let ask = "Round 1: F1–F2 disputed. The builder disputes F1, F2 and pushed nothing (head 1193c00). Rule on each disputed finding.\nDisputed findings:\nF1. `a.py:1` weak -> x\n   Builder: needs a locked test changed\nF2. `b.py:2` loose -> y\n   Builder: locked\nReply \"drop F1 F2\" to make them follow-ups, or say what the builder must fix."
        let r = try #require(failedReview(ask: TrelloComment(at: noon, text: ask), comments: [], full: nil))
        #expect(r.findings.map(\.number) == [1, 2]); #expect(r.findings.first?.text.contains("Builder: needs a locked test changed") == true)
    }
}
