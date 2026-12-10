import Foundation
import Testing
@testable import CherryCore

private let pr = URL(string: "https://github.com/acme/storefront/pull/7")!

@Suite struct DecisionTalkTests {
    @Test("R101 who asked: the agent named at the start of the ask, else the dispatcher") func asker() {
        #expect(whoAsked("Builder asks: should tax be rounded per line or per invoice?") == .builder)
        #expect(whoAsked("Verifier asks: is the old export still needed?") == .verifier)
        #expect(whoAsked("Decider escalated: both are in use. Recommendation: Round per line.") == .decider)
        #expect(whoAsked("the decider escalated 2 questions:\n1. A\n2. B") == .decider)
        #expect(whoAsked("Stopped after 3 blocks. Builder is blocked (agent-error): error") == .builder)
        #expect(whoAsked("Builder is blocked (question): which table?") == .builder)
        // The builder's question stays the builder's, even when a decider passed it on.
        #expect(whoAsked("Builder asks: per line?\nDecider escalated: both are in use.") == .builder)
        // The dispatcher's own asks, and anything it reports about an agent.
        for text in ["No green required CI on \(pr.absoluteString) after 60 min (state: none).", "Could not start the builder: no thread", "approve to ship. Verifier PASS on 1a2b3c4.",
                     "Verifier run failed: the model did not answer.", "Verifier failed it 3 times, after a decider round.", "these cards wait in To Do for access", "Still waiting after 2 h", ""] {
            #expect(whoAsked(text) == .dispatcher, "\(text)")
        }
        // A quote inside the text does not change who asked.
        #expect(whoAsked("No progress in 30 min.\nBuilder asks: should I stop?") == .dispatcher)
    }

    @Test("R102 only the current decision and the next one are briefed") func ahead() {
        #expect(toBrief(["a", "b", "c", "d"], current: "b") == ["b", "c"])
        #expect(toBrief(["a", "b", "c"], current: "c") == ["c"])
        #expect(toBrief(["a", "b", "c"], current: nil) == ["a", "b"])
        #expect(toBrief(["a", "b", "c"], current: "gone") == ["a", "b"])
        #expect(toBrief(["a"], current: "a") == ["a"])
        #expect(toBrief([], current: nil).isEmpty)
    }

    @Test("R103 the option labels are the ones on the screen: the recommendation, then the alternatives it offers") func labels() {
        var d = classify(ask: "Builder asks: per line or per invoice?\nDecider escalated: both are in use. Recommendation: Round per line.", pr: pr)
        d.answer = .yes(AnswerWindow(askAt: noon, questions: 1))
        #expect(optionLabels(d) == ["Round per line.", "Look at the pull request", "Open the card"])
        d.answer = .no("closed")
        // Replies nobody would read are not shown, so they are not explained either.
        #expect(optionLabels(d) == ["Look at the pull request", "Open the card"])
    }

    @Test("R103 what an option leads to is matched by its label, whatever the case") func leads() {
        let brief = DecisionBrief(context: "c", problem: "p", ask: "a", options: [OptionNote(label: "round per line", leadsTo: "Totals match the old invoices."), OptionNote(label: "Open the card", leadsTo: "")])
        #expect(leadsTo("Round per line", in: brief) == "Totals match the old invoices.")
        #expect(leadsTo("Open the card", in: brief) == nil) // nothing to say
        #expect(leadsTo("Look at the pull request", in: brief) == nil)
        #expect(leadsTo("Round per line", in: nil) == nil)
    }

    @Test("R104 one fix is asked, for the brief or the last answer, once the run is over") func fix() {
        let bad = ["block 1 has no \"type\""]
        #expect(fixDue(HelperTalk(briefText: "x", briefProblems: bad))! == (bad, true))
        #expect(fixDue(HelperTalk(turns: [.init(question: "Why?", answer: "x", problems: bad)]))! == (bad, false))
        #expect(fixDue(HelperTalk(briefText: "x", briefProblems: bad, briefing: true)) == nil) // still writing
        #expect(fixDue(HelperTalk(turns: [.init(question: "Why?", problems: bad)], working: true)) == nil)
        #expect(fixDue(HelperTalk(briefText: "x", briefProblems: bad, fixesAsked: 1)) == nil) // never a second fix
        #expect(fixDue(HelperTalk(turns: [.init(question: "Why?", answer: "x", problems: bad)], fixesAsked: 1)) == nil)
        #expect(fixDue(HelperTalk(turns: [.init(question: "Why?", answer: "x")])) == nil)
        // An old brief is not fixed once he has asked something; the last answer is what counts.
        #expect(fixDue(HelperTalk(turns: [.init(question: "Why?", answer: "x")], briefText: "x", briefProblems: bad)) == nil)
    }

    @Test("R105 the thread has said something for the follower to keep: the brief, or the last answer") func answered() {
        #expect(!hasSaid(HelperTalk()))
        #expect(hasSaid(HelperTalk(brief: DecisionBrief(context: "c", problem: "p", ask: "a"))))
        #expect(hasSaid(HelperTalk(briefText: "plain text")))
        #expect(!hasSaid(HelperTalk(turns: [.init(question: "Why?")], brief: DecisionBrief(context: "c", problem: "p", ask: "a"))))
        #expect(hasSaid(HelperTalk(turns: [.init(question: "Why?", answer: "Because.")])))
    }

    @Test("R103 a label matches without its trailing period or extra spaces") func leadsLoose() {
        let brief = DecisionBrief(context: "c", problem: "p", ask: "a", options: [OptionNote(label: "Round  per line", leadsTo: "Totals match.")])
        #expect(leadsTo("Round per line.", in: brief) == "Totals match.")
        #expect(leadsTo("round per line", in: brief) == "Totals match.")
        #expect(leadsTo("Round per invoice", in: brief) == nil)
        let dotted = DecisionBrief(context: "c", problem: "p", ask: "a", options: [OptionNote(label: "Round per line.", leadsTo: "Totals match.")])
        #expect(leadsTo("Round per line", in: dotted) == "Totals match.")
    }

    @Test("R102 one brief per decision; a question started first, or a brief starting, wins") func oneBrief() {
        #expect(shouldBrief(canAsk: true, talk: nil, hasThread: false, starting: false))
        #expect(!shouldBrief(canAsk: false, talk: nil, hasThread: false, starting: false))
        #expect(!shouldBrief(canAsk: true, talk: nil, hasThread: true, starting: false)) // briefed before, or asked before a restart
        #expect(!shouldBrief(canAsk: true, talk: nil, hasThread: false, starting: true))
        #expect(!shouldBrief(canAsk: true, talk: HelperTalk(turns: [.init(question: "Why?")], working: true), hasThread: false, starting: false)) // his question is starting the thread
        #expect(!shouldBrief(canAsk: true, talk: HelperTalk(problem: "The helper could not explain this"), hasThread: false, starting: false)) // never twice
        // And his question waits while a brief is starting or being written.
        #expect(mayAsk(HelperTalk(), briefStarting: false))
        #expect(mayAsk(nil, briefStarting: false))
        #expect(!mayAsk(nil, briefStarting: true))
        #expect(!mayAsk(HelperTalk(briefing: true), briefStarting: false))
        #expect(!mayAsk(HelperTalk(working: true), briefStarting: false))
    }

    @Test("R104 one fix per thread, also after a restart") func oneFix() {
        let bad = ["block 1 has no \"type\""]
        let talk = HelperTalk(turns: [.init(question: "Why?", answer: "x", problems: bad)])
        #expect(fixToSend(talk, sentHere: false)! == (bad, false))
        #expect(fixToSend(talk, sentHere: true) == nil) // sent in this run of the app, not yet in the thread
        var restarted = talk
        restarted.fixesAsked = 1 // the thread holds one from before the restart
        #expect(fixToSend(restarted, sentHere: false) == nil)
    }

    @Test("R105 a thread is followed again after a restart or after reading it gave up, never twice at once") func followAgain() {
        #expect(shouldFollow(nil, hasThread: true, followed: false))
        #expect(shouldFollow(HelperTalk(problem: "The answer could not be read. T3 is not running."), hasThread: true, followed: false))
        #expect(!shouldFollow(HelperTalk(problem: "x"), hasThread: true, followed: true))
        #expect(!shouldFollow(nil, hasThread: false, followed: false))
        #expect(!shouldFollow(HelperTalk(turns: [.init(question: "Why?", answer: "Because.")]), hasThread: true, followed: false))
    }

    @Test("R101 his own answer goes to whoever asked; a decider's escalation goes to the agents") func target() {
        #expect(answerTarget(.builder) == "the builder")
        #expect(answerTarget(.verifier) == "the verifier")
        #expect(answerTarget(.dispatcher) == "the dispatcher")
        #expect(answerTarget(.decider) == "the agents")
    }
}
