import Foundation
import Testing
@testable import CherryCore

// Step 13b (2026-12-14): a stalled feature says it is stuck, why, and how to get it moving. Invented cards and PRs.

private let pr = URL(string: "https://github.com/acme/shop/pull/36")!
private func d(_ cards: [String: (CardStage, Bool)]) -> Deliverable {
    var x = Deliverable(project: "Shop", feature: "Gift cards", name: "Pay with a gift card")
    x.cards = Dictionary(uniqueKeysWithValues: cards.map { id, s in (id, SeenCard(title: "Card \(id)", shortLink: id, stage: s.0, started: s.1)) })
    x.plannedAt = ago(360)
    return x
}
private func state(_ id: String, _ phase: Phase, at: Date, wait: CardWait? = nil, promote: String? = nil) -> CardState {
    var s = CardState(shortLink: id, phase: phase, phaseAt: at)
    s.wait = wait; s.promote = promote
    return s
}

@Suite struct UnstickTests {
    @Test("13b a promote card waiting for its own PR to merge says he must merge it, in any list") func needsMerge() {
        let x = d(["CF-1": (.done, true), "CF-2": (.resting, true), "CF-3": (.resting, false)])
        let disp = DispatcherData(cards: ["CF-2": state("CF-2", .waiting, at: ago(10), wait: CardWait(pr: pr, needs: "merged"), promote: "feature/gift-cards")])
        #expect(x.stall(dispatcher: disp, now: noon) == .needsMerge(card: "CF-2", pr: pr))
        let own = DispatcherData(cards: ["CF-2": state("CF-2", .waiting, at: ago(10), wait: CardWait(pr: pr, needs: "merged", own: true))])
        #expect(x.stall(dispatcher: own, now: noon) == .needsMerge(card: "CF-2", pr: pr))
    }

    @Test("13b a card waiting for someone else's PR is not his merge") func otherWait() {
        let x = d(["CF-2": (.resting, true)])
        let disp = DispatcherData(cards: ["CF-2": state("CF-2", .waiting, at: ago(10), wait: CardWait(pr: pr, needs: "merged"))])
        #expect(x.stall(dispatcher: disp, now: noon) == nil)
    }

    @Test("13b two quiet hours with open cards: stuck, with the chain and the parked card first") func quiet() {
        let x = d(["CF-1": (.done, true), "CF-2": (.resting, true), "CF-3": (.resting, false)])
        let disp = DispatcherData(cards: ["CF-2": state("CF-2", .waiting, at: ago(180), wait: CardWait(pr: pr, needs: "mergeable", text: "conflicts with main; CF-4 merges main"))],
                                  events: [PhaseEvent(at: ago(180), card: "CF-2", to: .waiting)])
        guard case .quiet(let since, let chain, let card)? = x.stall(dispatcher: disp, now: noon) else { Issue.record("not stuck"); return }
        #expect(since == ago(180))
        #expect(card == "CF-2")
        #expect(chain == ["CF-2 (Card CF-2) is parked: conflicts with main; CF-4 merges main",
                          "CF-3 (Card CF-3) has not started: it waits for the cards it depends on"])
        #expect(stuckFor(since, now: noon) == "Stuck for 3 h")
    }

    @Test("13b under two hours, or a card moving recently, is not stuck") func notYet() {
        let x = d(["CF-2": (.moving, true)])
        let disp = DispatcherData(cards: ["CF-2": state("CF-2", .building, at: ago(60))])
        #expect(x.stall(dispatcher: disp, now: noon) == nil)
        let older = DispatcherData(cards: ["CF-2": state("CF-2", .building, at: ago(300))], events: [PhaseEvent(at: ago(30), card: "CF-2", to: .verifying)])
        #expect(x.stall(dispatcher: older, now: noon) == nil)
    }

    @Test("13b a card waiting for his answer, a snooze or an accepted deliverable is never called stuck") func quietExceptions() {
        let disp = DispatcherData(cards: ["CF-2": state("CF-2", .asking, at: ago(300))])
        #expect(d(["CF-2": (.needsYou, true)]).stall(dispatcher: disp, now: noon) == nil)
        var snoozed = d(["CF-2": (.resting, true)]); snoozed.snoozedUntil = noon.addingTimeInterval(60)
        #expect(snoozed.stall(dispatcher: DispatcherData(cards: ["CF-2": state("CF-2", .stopped, at: ago(300))]), now: noon) == nil)
        var accepted = d(["CF-2": (.resting, true)]); accepted.acceptedAt = ago(60)
        #expect(accepted.stall(dispatcher: DispatcherData(), now: noon) == nil)
        #expect(d(["CF-1": (.done, true)]).stall(dispatcher: DispatcherData(), now: noon) == nil)
    }

    @Test("13b snooze keeps it quiet until the time passes") func snoozeBook() {
        var b = DeliverableBook()
        _ = b.save(d(["CF-2": (.resting, true)]), board: [], dispatcher: DispatcherData())
        let id = b.deliverables[0].id
        b.snooze(id, until: noon.addingTimeInterval(86400))
        #expect(b.deliverables[0].snoozedUntil == noon.addingTimeInterval(86400))
    }

    @Test("13b the dispatcher's wait and promote branch are read from state.json") func readsWait() throws {
        let json = #"{"cards":{"CF-2":{"shortLink":"CF-2","phase":"waiting","promote":"feature/gift-cards","wait":{"pr":"https://github.com/acme/shop/pull/36","needs":"merged","text":"x","since":1797261339964,"own":true}}}}"#
        let s = try #require(try loadState(Data(json.utf8))["CF-2"])
        #expect(s.promote == "feature/gift-cards")
        #expect(s.wait == CardWait(pr: pr, needs: "merged", text: "x", since: Date(timeIntervalSince1970: 1797261339.964), own: true))
    }

    @Test("13b the helper's answer: words and at most one action") func parsesSuggestion() {
        let merge = parseUnstick("Looked around.\nSUGGESTION: Only your merge is missing.\nIt is mergeable.\nACTION: merge https://github.com/acme/shop/pull/36")
        #expect(merge == UnstickSuggestion(text: "Only your merge is missing.\nIt is mergeable.", action: .mergePR(pr)))
        #expect(parseUnstick("SUGGESTION: It stopped on a typo.\nACTION: ready CF-7")?.action == .moveToReady("CF-7"))
        let card = parseUnstick("SUGGESTION: Nobody merges main into the branch.\nCARD:\n[Shop] Gift cards: merge main\n\nTopic: Gift cards\nRepo: acme/shop")
        #expect(card?.text == "Nobody merges main into the branch.")
        #expect(card?.action == .createCard("[Shop] Gift cards: merge main\n\nTopic: Gift cards\nRepo: acme/shop"))
        #expect(parseUnstick("SUGGESTION: Check the logs.")?.action == nil)
        #expect(parseUnstick("nothing useful") == nil)
    }

    @Test("13b the prompt holds the chain and the stuck card's comments, and asks for one action") func prompt() {
        let p = unstickPrompt(d(["CF-2": (.resting, true)]), chain: ["CF-2 is parked: x"], card: "CF-2", comments: ["Dispatcher | Parked"], cards: [])
        #expect(p.contains("=== What waits on what ===\nCF-2 is parked: x"))
        #expect(p.contains("=== Latest comments on CF-2 ===\nDispatcher | Parked"))
        #expect(p.contains("ACTION: merge <pull request URL>"))
    }

    @Test("13b a deliverable file from before step 13b still loads, and the new fields are saved") func coding() throws {
        var x = d(["CF-2": (.resting, true)]); x.snoozedUntil = noon; x.unstick = UnstickSuggestion(text: "t", action: .mergePR(pr))
        let back = try JSONDecoder().decode(Deliverable.self, from: JSONEncoder().encode(x))
        #expect(back.snoozedUntil == noon && back.unstick == x.unstick)
    }
}

// Step 13c (2026-12-14): the merge ask can be rejected; conflicts send it back to a merge card.
@Suite struct MergeAskTests {
    @Test("13c a merge ask takes only reject: <why>, and says what a merge and a reject do") func answers() {
        let w = AnswerWindow(askAt: noon, resumeTo: "merge")
        #expect(answerProblem("looks fine", w) == "Here the dispatcher only understands reject: <why>. To accept, merge the pull request on GitHub.")
        #expect(answerProblem("reject: it has conflicts", w) == nil)
        #expect(answerReach(w)?.hasPrefix("Merge the pull request on GitHub") == true)
        #expect(rejectMergeAnswer("") == "reject: it has conflicts")
        #expect(rejectMergeAnswer("two\nlines") == "reject: two lines")
    }

    @Test("13c a card asking him to merge is a merge stall too") func askingStall() {
        var x = Deliverable(project: "Shop", feature: "Gift cards", name: "Pay")
        x.cards = ["CF-2": SeenCard(title: "Promote", shortLink: "CF-2", stage: .needsYou, started: true)]
        var st = CardState(shortLink: "CF-2", phase: .asking, phaseAt: ago(10), resumeTo: "merge")
        st.wait = CardWait(pr: URL(string: "https://github.com/acme/shop/pull/36")!, needs: "merged", own: true)
        #expect(x.stall(dispatcher: DispatcherData(cards: ["CF-2": st]), now: noon) == .needsMerge(card: "CF-2", pr: URL(string: "https://github.com/acme/shop/pull/36")!))
    }
}
