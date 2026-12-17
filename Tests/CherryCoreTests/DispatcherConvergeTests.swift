import Foundation
import Testing
@testable import CherryCore

// CF-380: one test per test of the Node dispatcher's converge.test.mjs (20): review loops that converge on a repo with
// `converge`. Findings get ids in a ledger, the builder fixes or disputes each, the decider rules on disputes and drift, and the
// owner can drop findings. Run on the fakes of FlowWorld with the invented acme/pilot repo, which merges by itself after a PASS.

private func convergeConfig(decider: Bool = false, maxRulings: Int? = nil) -> DispatcherConfig {
    var c = flowConfig(decider: decider)
    c.repos["acme/pilot"]?.converge = true
    if let maxRulings { c.maxRulings = maxRulings }
    return c
}
private func cw(decider: Bool = false, maxRulings: Int? = nil) throws -> FlowWorld {
    try FlowWorld([pilot("c1")], config: convergeConfig(decider: decider, maxRulings: maxRulings))
}
private func card(_ w: FlowWorld) -> DispatcherCardRecord { w.record("c1")! }
private func lastComment(_ w: FlowWorld) -> String { w.comments("c1").last ?? "" }
private func verifierPrompts(_ w: FlowWorld) -> [String] { w.t3.starts.filter { $0.title.hasSuffix(" verify") }.map(\.prompt) }
private func deciderPrompts(_ w: FlowWorld) -> [String] { w.t3.starts.filter { $0.title.hasSuffix(" decide") }.map(\.prompt) }
private func toReview(_ w: inout FlowWorld) async { await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick() }
private func fail(_ w: inout FlowWorld, _ text: String) async { w.reply(card(w).verifier!, text); await w.tick() }
private func builderBack(_ w: inout FlowWorld, _ text: String, head: String? = nil) async {
    if let head { w.gh.info.headSha = head }
    w.reply("T1", "\(text)\nRESULT: PR \(pilotPR)"); await w.tick()
}
private func ledger(_ w: FlowWorld) -> [[String]] { (card(w).ledger ?? []).map { [$0.id, $0.status] } }
private func match(_ pattern: String, _ text: String, _ flags: String = "") -> Bool { JSRegex(pattern, flags).test(text) }
private let first = "VERDICT: FAIL\n1. `a.ts:1` broken -> fix it\n2. `b.ts:2` wrong -> fix that\nFollow-ups (not blocking):\n- old risk -> new card"

@Suite struct DispatcherConvergeTests {
    // MARK: core

    @Test("N converge.test.mjs core: numbered findings stop at Follow-ups and keep the file")
    func numbered() {
        let f = DispatcherCore.parseNumbered("1. `src/a.ts:1` broken -> x\n   more\n2. b.ts:9 wrong\nFollow-ups (not blocking):\n3. not this")
        #expect(f.count == 2)
        #expect(f.first?.file == "src/a.ts")
        #expect(f.first?.text.contains("more") == true)
        #expect(f.last?.file == "b.ts")
    }

    @Test("N converge.test.mjs core: recheck marks earlier findings and lists only new ones as new")
    func recheck() {
        let r = DispatcherCore.parseRecheck("Earlier findings:\n- F1: FIXED\n- **F2**: OPEN still loses the edit\n- F3: WITHDRAWN I misread it\nNew findings:\n1. `c.ts:3` new -> y\nFollow-ups:\n- z")
        #expect(r.marks == ["F1": .init(status: "fixed", why: ""), "F2": .init(status: "open", why: "still loses the edit"), "F3": .init(status: "withdrawn", why: "I misread it")])
        #expect(r.fresh.count == 1)
        #expect(r.fresh.first?.file == "c.ts")
        #expect(r.followups.contains("z"))
    }

    @Test("N converge.test.mjs core: builder replies, decider rulings and the owner's drops")
    func replies() {
        #expect(DispatcherCore.parseReplies("F1: FIXED\nF2: DISPUTE the spec says 0.25\nRESULT: PR x") == ["F1": .init(kind: "fixed", why: ""), "F2": .init(kind: "dispute", why: "the spec says 0.25")])
        #expect(DispatcherCore.parseRulings("DROP F2: out of scope\nKEEP F3\nDECISION: go") == DispatcherCore.Rulings(drop: [(id: "F2", why: "out of scope")], keep: ["F3"]))
        #expect(DispatcherCore.dropIds("ok, drop F4, F5 and f7; keep F6") == ["F4", "F5", "F7"])
        #expect(DispatcherCore.dropIds("drop everything else") == [])
        let entries = [("F1", "fixed", 1), ("F2", "fixed", 1), ("F3", "open", 1), ("F4", "open", 3)].map { DispatcherCore.LedgerEntry(id: $0.0, status: $0.1, round: $0.2) }
        #expect(DispatcherCore.ledgerLine(entries, round: 3, drift: true) == "Round 3: F1–F2 fixed, F3 open, F4 new (drift).")
    }

    // MARK: The loop

    @Test("N converge.test.mjs first FAIL numbers findings F1.. and the builder is asked to fix or dispute each")
    func firstFail() async throws {
        var w = try cw(); await toReview(&w)
        #expect(match("every blocking finding", verifierPrompts(w).first ?? "", "i"))
        await fail(&w, first)
        #expect((card(w).ledger ?? []).map { [$0.id, $0.status, $0.file ?? ""] } == [["F1", "open", "a.ts"], ["F2", "open", "b.ts"]])
        #expect(w.list("c1") == .building)
        #expect(card(w).sendBacks == 1)
        let sent = w.sends.last?.text ?? ""
        #expect(match(#"F1\b[\s\S]*broken"#, sent))
        #expect(sent.contains("DISPUTE"))
    }

    @Test("N converge.test.mjs re-review gets the open findings, the builder's replies and the previous head")
    func reReview() async throws {
        var w = try cw(); await toReview(&w); await fail(&w, first)
        await builderBack(&w, "F1: FIXED\nF2: DISPUTE the card says two steps", head: "bbbbbbb222"); await w.tick()
        #expect(verifierPrompts(w).count == 2)
        let p = verifierPrompts(w).last ?? ""
        #expect(p.contains("F2")); #expect(p.contains("the card says two steps"))
        #expect(p.contains("aaaaaaa111")); #expect(p.contains("bbbbbbb222"))
        #expect(p.contains("F1 [open; builder says fixed]"))
    }

    @Test("N converge.test.mjs same head after a FAIL: no new review; a dispute goes to the decider, then a confirm review")
    func disputeThenConfirm() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w, "F1: DISPUTE this is out of scope") // head unchanged
        #expect(card(w).phase == .deciding)
        #expect(card(w).decision?.kind == "dispute")
        #expect(verifierPrompts(w).count == 1)
        w.reply(card(w).decision!.thread, "DROP F1: out of scope, follow-up\nDECISION: F1 becomes a follow-up"); await w.tick()
        #expect(card(w).ledger?.first?.status == "dropped")
        #expect(card(w).phase == .ci)
        await w.tick()
        #expect(verifierPrompts(w).count == 2)
        #expect(match("no new findings", verifierPrompts(w).last ?? "", "i"))
    }

    @Test("N converge.test.mjs same head and no dispute: one nudge to push, then it counts as a block")
    func nudgeToPush() async throws {
        var w = try cw(); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w, "done")
        #expect(card(w).phase == .building)
        #expect(match("push", w.sends.last?.text ?? "", "i"))
        #expect(verifierPrompts(w).count == 1)
        await builderBack(&w, "done again")
        #expect(card(w).blocked == 1)
        #expect(verifierPrompts(w).count == 1)
    }

    @Test("N converge.test.mjs drift: every earlier finding fixed but new ones appear -> decider, not a send-back")
    func drift() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w, "F1: FIXED", head: "bbbbbbb222"); await w.tick()
        await fail(&w, "VERDICT: FAIL\nEarlier findings:\n- F1: FIXED\nNew findings:\n1. `c.ts:3` new thing -> y")
        #expect(card(w).phase == .deciding)
        #expect(card(w).decision?.kind == "drift")
        #expect(card(w).sendBacks == 1)
        #expect(ledger(w) == [["F1", "fixed"], ["F2", "open"]])
    }

    @Test("N converge.test.mjs a second drift goes to the owner with the progress line")
    func secondDrift() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w, "F1: FIXED", head: "bbbbbbb222"); await w.tick()
        await fail(&w, "VERDICT: FAIL\n- F1: FIXED\nNew findings:\n1. `c.ts:3` new -> y")
        w.reply(card(w).decision!.thread, "KEEP F2\nDECISION: fix F2"); await w.tick()
        #expect(card(w).phase == .building)
        await builderBack(&w, "F2: FIXED", head: "ccccccc333"); await w.tick()
        await fail(&w, "VERDICT: FAIL\n- F2: FIXED\nNew findings:\n1. `d.ts:4` another -> z")
        #expect(w.list("c1") == .needsYou)
        #expect(lastComment(w).hasPrefix("Dispatcher | Pat ask: Round 3: F1–F2 fixed, F3 new (drift)."))
        #expect(lastComment(w).contains("drop F3"))
    }

    @Test("N converge.test.mjs the owner dropping every open finding on the reviewed head is the same as a PASS")
    func ownerDropsAll() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w, "F1: FIXED", head: "bbbbbbb222"); await w.tick()
        await fail(&w, "VERDICT: FAIL\n- F1: FIXED\nNew findings:\n1. `c.ts:3` new -> y")
        w.reply(card(w).decision!.thread, "KEEP F2\nDECISION: fix F2"); await w.tick()
        await builderBack(&w, "F2: FIXED", head: "ccccccc333"); await w.tick()
        await fail(&w, "VERDICT: FAIL\n- F2: FIXED\nNew findings:\n1. `d.ts:4` another -> z")
        w.ownerSays("c1", "drop F3, it is a follow-up")
        await w.tick()
        #expect(card(w).ledger?.first { $0.id == "F3" }?.status == "dropped")
        #expect(w.merges.count == 1)
        #expect(w.merges.first?.hasPrefix("merge \(pilotPR) | ccccccc333 | ") == true)
        #expect(w.list("c1") == .done)
    }

    @Test("N converge.test.mjs the owner's answer resets the counters and reaches the next review as binding")
    func ownerAnswerBinding() async throws {
        var w = try cw(); await toReview(&w) // no decider: the cap goes straight to the owner
        await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        for h in ["bbbbbbb222", "ccccccc333"] {
            await builderBack(&w, "F1: FIXED", head: h); await w.tick(); await fail(&w, "VERDICT: FAIL\n- F1: OPEN still broken")
        }
        #expect(w.list("c1") == .needsYou)
        #expect(lastComment(w).contains("Round 3: F1 open."))
        #expect(lastComment(w).contains("Open findings:\nF1. `a.ts:1` broken"))
        w.ownerSays("c1", "Use the queue order, not the clock.")
        await w.tick()
        #expect(card(w).phase == .building)
        #expect(card(w).sendBacks == 0)
        #expect(card(w).extraRoundUsed == false)
        await builderBack(&w, "F1: FIXED", head: "ddddddd444"); await w.tick()
        #expect(match(#"Pat's latest answer[\s\S]*Use the queue order, not the clock\."#, verifierPrompts(w).last ?? ""))
    }

    @Test("N converge.test.mjs PASS posts the follow-ups and dropped findings on the card")
    func passPostsFollowups() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, first)
        await builderBack(&w, "F1: FIXED\nF2: FIXED", head: "bbbbbbb222"); await w.tick()
        w.reply(card(w).verifier!, "- F1: FIXED\n- F2: FIXED\nVERDICT: PASS\nFollow-ups (not blocking):\n- retry jitter -> card")
        await w.tick()
        #expect(match(#"Follow-ups[\s\S]*old risk[\s\S]*retry jitter"#, w.comments("c1").joined(separator: "\n")))
        #expect(w.list("c1") == .done)
    }

    @Test("N converge.test.mjs a card already at the send-back cap before converge starts over on its first ledger")
    func capStartsOver() async throws {
        var w = try cw(); await toReview(&w)
        w.engine.state.cards["c1"]?.sendBacks = 2
        w.engine.state.cards["c1"]?.extraRoundUsed = true
        await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        #expect(w.list("c1") == .building)
        #expect(card(w).sendBacks == 1)
        #expect(card(w).extraRoundUsed == false)
    }

    @Test("N converge.test.mjs a confirm review that still raises new findings goes to the owner with their ids, not to the decider")
    func confirmRaisesNew() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w, "F1: DISPUTE out of scope")
        w.reply(card(w).decision!.thread, "DROP F1: out of scope\nDECISION: follow-up"); await w.tick(); await w.tick()
        let decisions = card(w).decisions
        await fail(&w, "VERDICT: FAIL\nNew findings:\n1. `z.ts:9` something else -> y")
        #expect(w.list("c1") == .needsYou)
        #expect(card(w).decisions == decisions)
        #expect(lastComment(w).contains("drop F2"))
    }

    @Test("N converge.test.mjs after an override the builder may push nothing: the same head is reviewed, not nudged")
    func overrideReviewed() async throws {
        var w = try cw(); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        w.ownerSays("c1", "override: F1 is fine as it is, change nothing")
        await w.tick() // the override reaches the builder
        await builderBack(&w, "Nothing to change."); await w.tick()
        #expect(verifierPrompts(w).count == 2)
        #expect(match("no new findings", verifierPrompts(w).last ?? "", "i"))
    }

    @Test("N converge.test.mjs a builder question on a card with no findings gets the plain decider prompt")
    func plainDeciderPrompt() async throws {
        var w = try cw(decider: true); await w.tick(); w.reply("T1", "RESULT: QUESTION: which env?"); await w.tick()
        let p = try #require(deciderPrompts(w).last)
        #expect(!p.contains("DROP F<n>"))
    }

    // MARK: Step 7b: locked-test gaps and disputes

    @Test("N converge.test.mjs 7b: rulings on disputes do not use up the decider's rounds")
    func rulingsApart() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        w.engine.state.cards["c1"]?.decisions = 3 // the cap
        await builderBack(&w, "F1: DISPUTE fixing it needs a locked test changed")
        #expect(card(w).phase == .deciding)
        #expect(card(w).decision?.kind == "dispute")
        #expect(card(w).decisions == 3)
        #expect(card(w).rulings == 1)
    }

    @Test("N converge.test.mjs 7b: a dispute that reaches the owner carries each finding, the builder's reason and the drop line")
    func disputeToOwner() async throws {
        var w = try cw(decider: true, maxRulings: 0); await toReview(&w)
        await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x\n2. `b.ts:2` weak -> y")
        await builderBack(&w, "F1: DISPUTE needs a locked test changed\nF2: DISPUTE same")
        #expect(w.list("c1") == .needsYou)
        let c = lastComment(w)
        #expect(match(#"F1\. `a\.ts:1` broken -> x\n\s+Builder: needs a locked test changed"#, c))
        #expect(c.contains("drop F1 F2"))
    }

    @Test("N converge.test.mjs 7b: reviewers and the decider treat a gap only a locked test change can fix as a follow-up")
    func lockedTestGap() async throws {
        var w = try cw(decider: true); await toReview(&w)
        #expect(match(#"locked test[\s\S]*Follow-ups"#, verifierPrompts(w).first ?? "", "i"))
        await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w, "F1: FIXED", head: "bbbbbbb222"); await w.tick()
        #expect(match(#"only by changing a locked test[\s\S]*Follow-ups"#, verifierPrompts(w).last ?? "", "i"))
        var w2 = try cw(decider: true); await toReview(&w2); await fail(&w2, "VERDICT: FAIL\n1. `a.ts:1` broken -> x")
        await builderBack(&w2, "F1: DISPUTE locked")
        #expect(match(#"locked test[\s\S]*DROP"#, deciderPrompts(w2).last ?? "", "i"))
    }

    // MARK: Step 7c: status lines before the VERDICT line

    @Test("N converge.test.mjs 7c: earlier findings marked before the VERDICT line are read")
    func marksBeforeVerdict() async throws {
        var w = try cw(decider: true); await toReview(&w); await fail(&w, "VERDICT: FAIL\n1. `a.ts:1` broken -> x\n2. `b.ts:2` slow -> y")
        await builderBack(&w, "F1: FIXED\nF2: FIXED", head: "bbbbbbb222"); await w.tick()
        await fail(&w, "F1: FIXED  \nF2: OPEN. A split response still took 2.72 seconds. Enforce the deadline across the whole request.\n\n**Verification**\n1. Verify 1 failed\n2. Verify 2 failed\n\nVERDICT: FAIL\n\nNew findings: None.")
        #expect(ledger(w) == [["F1", "fixed"], ["F2", "open"]])
        #expect(card(w).ledger?.last?.note == "A split response still took 2.72 seconds. Enforce the deadline across the whole request.")
        #expect(w.list("c1") == .building, "an earlier finding still open is a send-back, not drift")
        let sent = w.sends.last?.text ?? ""
        #expect(match(#"F2\. `b\.ts:2` slow -> y\n\s+Still open after review 2: A split response still took 2\.72 seconds"#, sent))
        #expect(!sent.contains("F1."))
        #expect(lastComment(w).contains("Round 2: F1 fixed, F2 open."))
    }
}
