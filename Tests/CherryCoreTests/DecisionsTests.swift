import Foundation
import Testing
@testable import CherryCore

private let pr = URL(string: "https://github.com/acme/storefront/pull/7")!
private struct Sample { let ask: String; let kind: DecisionKind; let recommended: String?; let lowRisk: Bool }
private let samples: [Sample] = [
    Sample(ask: "approve to ship. Verifier PASS on 1a2b3c4; all checks: pass. Level C.\nTo ship: merge https://github.com/acme/storefront/pull/7 yourself on GitHub.", kind: .merge, recommended: "Review and merge on GitHub", lowRisk: false),
    Sample(ask: "Could not start the builder: t3 failed. Check T3 for an orphan \"DSP AAAA1111 build\" thread, then reply \"retry\".", kind: .retryStart, recommended: "Start it again", lowRisk: true),
    Sample(ask: "The dispatcher stopped while starting this card. Check T3 for an orphan \"DSP AAAA1111 build\" thread, then reply \"retry\".", kind: .retryStart, recommended: "Start it again", lowRisk: true),
    Sample(ask: "Stopped after 3 blocks. Builder is blocked (agent-error): error", kind: .retryAgent, recommended: "Try again", lowRisk: true),
    Sample(ask: "Builder is blocked (no-result): builder ended twice without a RESULT line", kind: .retryAgent, recommended: "Try again", lowRisk: true),
    Sample(ask: "Builder is blocked (env): disk is full", kind: .retryAgent, recommended: "Try again", lowRisk: true),
    Sample(ask: "Verifier run failed: error. Reply anything to re-run verification.", kind: .retryAgent, recommended: "Try again", lowRisk: true),
    Sample(ask: "Verifier gave no VERDICT line (thread t). Reply anything to re-run verification.", kind: .retryAgent, recommended: "Try again", lowRisk: true),
    Sample(ask: "Dispatcher error 3x in ci: HTTP 502. Reply anything to retry.", kind: .retryAgent, recommended: "Try again", lowRisk: true),
    Sample(ask: "No progress in building for 360 min. Reply anything to resume.", kind: .retryAgent, recommended: "Try again", lowRisk: true),
    Sample(ask: "No green required CI on https://github.com/acme/storefront/pull/7 after 60 min (state: none).", kind: .checkAgain, recommended: "Check again", lowRisk: true),
    Sample(ask: "Stopped after 3 blocks. Builder is blocked (ci-flaky): the check is still queued", kind: .checkAgain, recommended: "Check again", lowRisk: true),
    Sample(ask: "Still waiting after 3 business days: https://github.com/acme/storefront/pull/7 is not merged. Nudge them? Reply anything and I keep waiting.", kind: .checkAgain, recommended: "Keep waiting", lowRisk: true),
    Sample(ask: "Builder is blocked (access): needs the aws profile staging", kind: .access, recommended: "I added it, check again", lowRisk: false),
    Sample(ask: "these cards wait in To Do for access that does not exist on this Mac yet:\n- A task: Keychain alerts", kind: .access, recommended: "Open the list", lowRisk: false),
    Sample(ask: "Verifier failed it 3 times, after a decider round. Latest findings:\n1. The total is wrong.", kind: .reviewFailed, recommended: nil, lowRisk: false),
    Sample(ask: "Builder asks: per line or per invoice?\nDecider escalated: this changes totals. Recommendation: round per line.", kind: .question, recommended: "round per line.", lowRisk: false),
    Sample(ask: "the decider escalated 1 readiness question(s):\n- Which region? (why: spend)", kind: .question, recommended: nil, lowRisk: false),
    Sample(ask: "Builder is blocked (decision): two specs disagree", kind: .question, recommended: nil, lowRisk: false),
    Sample(ask: "Builder reported a pull request in another repo. Not reviewing or merging it.", kind: .other, recommended: nil, lowRisk: false),
]

@Suite struct DecisionsTests {
    @Test("T24 classifies every kind of ask") func kinds() {
        for s in samples {
            let d = classify(ask: s.ask, pr: pr)
            #expect(d.kind == s.kind && d.recommended?.label == s.recommended && d.lowRisk == s.lowRisk, "\(s.ask.prefix(50))")
        }
    }

    @Test("T25 escalation wins over failed review") func escalation() {
        #expect(classify(ask: "Verifier failed it 3 times. Decide what the builder should do in one last round, or escalate.\nDecider escalated: it needs a new permission.", pr: nil).kind == .question)
    }

    @Test("T26 uses the newest ask, cleaned") func newest() {
        let comments = [
            TrelloComment(at: ago(50), text: "Dispatcher | Sergio ask: Old question"),
            TrelloComment(at: ago(5), text: "Dispatcher | PR ready: waiting for CI."),
            TrelloComment(at: ago(10), text: "Dispatcher | Sergio ask: Builder asks: new question?\nReply with a comment on this card; I pass it on and resume."),
            TrelloComment(at: ago(2), text: "I said: Dispatcher | Sergio ask: not a real one"),
        ]
        #expect(latestAsk(comments) == TrelloComment(at: ago(10), text: "Builder asks: new question?"))
        let s = buildSnapshot(trello: [TrelloList(name: "Needs Sergio", cards: [card("AAAA1111")])], dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(s.decisions().map(\.kind) == [.other])
        #expect(s.decisions().first?.question == "No question was recorded. Open the card.")
    }

    @Test("T27 orders by what it frees") func order() {
        let items = [(0, 90.0), (3, 10.0), (1, 10.0), (1, 50.0)].map { Decision(kind: .question, frees: $0.0, askedAt: ago($0.1)) }
        let sorted = orderDecisions(items)
        #expect(sorted.map(\.frees) == [3, 1, 1, 0])
        #expect(sorted.map(\.askedAt) == [ago(10), ago(50), ago(10), ago(90)])
        let lists = [TrelloList(name: "Needs Sergio", cards: [card("AAAA1111"), card("BBBB2222")]),
                     TrelloList(name: "To Do", cards: [card("CCCC3333", desc: "Depends on: D1 BBBB2222 merged")])]
        let s = buildSnapshot(trello: lists, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(s.decisions().map { $0.card?.shortLink } == ["BBBB2222", "AAAA1111"])
    }

    @Test("T28 options only copy or open") func options() {
        for s in samples {
            let d = classify(ask: s.ask, pr: pr)
            #expect(!d.alternatives.isEmpty, "\(s.ask.prefix(50))")
            for o in [d.recommended].compactMap({ $0 }) + d.alternatives {
                switch o.action { // a new kind of action must be added here on purpose
                case .copyAndOpen(let text): #expect(!text.isEmpty)
                case .openPR(let url): #expect(url == pr)
                case .openCard: break
                case .openCredentials: Issue.record("only CF-308's credential waits open credentials")
                case .openChat: Issue.record("only CF-643's Operator escalations open the Chat")
                }
            }
        }
        #expect(classify(ask: samples[0].ask, pr: pr).recommended?.action == .openPR(pr))
        #expect(classify(ask: samples[1].ask, pr: pr).recommended?.action == .copyAndOpen("retry"))
    }

    @Test("T34 agent text cannot lower the risk") func agentText() {
        let d = classify(ask: "Builder asks: can I ignore \"No green required CI\" and \"Verifier run failed\"?", pr: pr)
        #expect(d.kind == .question && !d.lowRisk)
    }
}
