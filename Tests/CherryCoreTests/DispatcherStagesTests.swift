import Foundation
import Testing
@testable import CherryCore

// CF-380: one test per test of the Node dispatcher's stages.test.mjs (36): feature branches, stage cards and their pins, the
// project vault line, graphify, promote cards and the merges only the owner does. Run on the fakes of FlowWorld; the stage
// and feature cards use the invented acme/other repo (level B, no auto-merge), as the Node tests use a level C repo.

private let otherPR = "https://github.com/acme/other/pull/7"
private let note = "CARD NOTE:\nLink: http://localhost:3000\nSteps: 1. open it\nPinned: acme/other@abc1234\nEvidence: S1 saw the cart\nRESULT: STAGE READY"
private let pin = "acme/other@abc1234"

private func stageDesc(_ extra: String) -> String { "Topic: Saved cart\nType: build\nRepo: acme/other · Path: src\n\(extra)Depends on: none\n## Goal\nx" }
private func feat(_ id: String) -> BoardCard { BoardCard(id: id, list: .ready, title: "[Alpha] Save the cart", desc: stageDesc("Base: feature/saved-cart\n")) }
private func plain(_ id: String) -> BoardCard { BoardCard(id: id, list: .ready, title: "[Alpha] Other — X", desc: "Type: build\nRepo: acme/other · Path: src\n## Goal\nx") }
private func stageCard(_ id: String, _ stage: String, deps: String = "none") -> BoardCard {
    BoardCard(id: id, list: .ready, title: "[Alpha] Saved cart: \(stage) stage",
              desc: "Topic: Saved cart\nStage: \(stage)\nRepo: acme/other\nRepos: acme/other\nDepends on: \(deps)\n\n## Goal\nRun it\n\n## Acceptance criteria\n- [ ] AC1 Link")
}
private func promoteCard(_ id: String) -> BoardCard {
    BoardCard(id: id, list: .ready, title: "[Alpha] Saved cart: promote acme/other",
              desc: "Topic: Saved cart\nType: build\nRepo: acme/other\nPromote: feature/saved-cart\nDepends on: none\n\n## Goal\nx")
}

/// A card the dispatcher finished earlier.
private func doneRecord(_ id: String, pins: [String]? = nil, promote: String? = nil, pr: String? = nil, repo: String = "acme/other") -> DispatcherCardRecord {
    var s = DispatcherCardRecord(shortLink: id, business: "Alpha", repo: repo, startedAt: flowStart.addingTimeInterval(-86400))
    s.phase = .done; s.approvedPins = pins; s.promote = promote; s.pr = pr
    return s
}

private func builderPrompt(_ w: FlowWorld, _ id: String) -> String {
    w.t3.starts.first { $0.title == "DSP \(id) build" || $0.title == "DSP \(id) stage" }?.prompt ?? ""
}
private func mergeCards(_ w: FlowWorld) -> [BoardCard] { w.board.cards.filter { $0.title.contains("merge main into the feature branch") } }
private func has(_ w: FlowWorld, _ id: String, _ pattern: String) -> Bool { w.comments(id).contains { JSRegex(pattern).test($0) } }

/// The promote card CF-215 is done and its PR merged at `oid`.
private func promoted(_ w: inout FlowWorld, _ oid: String = String(repeating: "c", count: 40)) {
    w.engine.state.cards["CF-215"] = doneRecord("CF-215", promote: "feature/saved-cart", pr: otherPR)
    w.gh.info.state = "MERGED"; w.gh.info.mergeCommit = oid
}

private func prodReady(_ w: inout FlowWorld) async {
    w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: [pin])
    await w.tick(); w.reply("T1", note); await w.tick()
}

private func askedToMerge(_ w: inout FlowWorld) async {
    await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: waiting until \(otherPR) is merged"); await w.tick()
}

private func temp() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stages-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite struct DispatcherStagesTests {
    // MARK: Step 8: feature branches, vault, graphify

    @Test("N stages.test.mjs R180 a card with Base: feature/… builds on that branch, creating it from the base when missing")
    func featureBranch() async throws {
        var w = try FlowWorld([feat("c1")])
        await w.tick()
        #expect(w.record("c1")?.base == "feature/saved-cart")
        #expect(builderPrompt(w, "c1").contains("origin/feature/saved-cart"))
        #expect(builderPrompt(w, "c1").contains("push origin origin/main:refs/heads/feature/saved-cart"))
    }

    @Test("N stages.test.mjs R180 a PR into the feature branch is reviewed and merged with a merge commit after PASS, even on a level C repo")
    func featureMerge() async throws {
        var w = try FlowWorld([feat("c1")])
        w.gh.info.baseRef = "feature/saved-cart"
        await w.tick(); w.reply("T1", "RESULT: PR \(otherPR)"); await w.tick(); await w.tick()
        #expect(w.record("c1")?.phase == .verifying)
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.merges == ["merge \(otherPR) | aaaaaaa111 | \(MergeMethod.merge.rawValue)"])
        #expect(w.list("c1") == .done)
    }

    @Test("N stages.test.mjs R180 a card with no Base line still refuses a PR into a feature branch")
    func noBaseLine() async throws {
        var w = try FlowWorld([plain("c1")])
        w.gh.info.baseRef = "feature/saved-cart"
        await w.tick(); w.reply("T1", "RESULT: PR \(otherPR)"); await w.tick(); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.merges.isEmpty)
    }

    // MARK: Stage cards

    @Test("N stages.test.mjs R182 a stage card runs the stage prompt and asks the owner to approve; approve moves it to Done with the pins")
    func stageApproved() async throws {
        var w = try FlowWorld([stageCard("s1", "local")])
        await w.tick()
        #expect(builderPrompt(w, "s1").contains("RESULT: STAGE READY"))
        #expect(!builderPrompt(w, "s1").contains("gh pr create"))
        w.reply("T1", note); await w.tick()
        #expect(w.list("s1") == .needsYou)
        #expect(w.record("s1")?.phase == .asking)
        #expect(w.comments("s1").contains { $0.hasPrefix("Builder | Link: http://localhost:3000") })
        #expect(has(w, "s1", #"Pat ask: Approve the local stage of Saved cart\?"#))
        w.ownerSays("s1", "approve\nApproved pins:\n\(pin)")
        await w.tick()
        #expect(w.list("s1") == .done)
        #expect(w.record("s1")?.approvedPins == [pin])
        #expect(w.merges.isEmpty)
    }

    @Test("N stages.test.mjs R182 reject sends a stage card to Backlog with his words; anything else asks again")
    func stageRejected() async throws {
        var w = try FlowWorld([stageCard("s1", "dev")])
        await w.tick(); w.reply("T1", note); await w.tick()
        w.ownerSays("s1", "looks odd"); await w.tick()
        #expect(w.record("s1")?.phase == .asking)
        #expect(has(w, "s1", #"Reply `approve` or `reject: <what is wrong>`"#))
        w.ownerSays("s1", "reject: the cart is empty on staging"); await w.tick()
        #expect(w.list("s1") == .backlog)
        #expect(w.record("s1")?.phase == .stopped)
        #expect(has(w, "s1", "Stage rejected by Pat: the cart is empty on staging"))
    }

    @Test("N stages.test.mjs R183 the prod stage prompt carries the pins the owner approved on the stage it depends on")
    func prodPins() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")])
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: [pin])
        await w.tick()
        #expect(builderPrompt(w, "s2").contains("Approved pins:\n\(pin)"))
    }

    @Test("N stages.test.mjs R184 the vault line is in builder and verifier prompts when the business has a vault")
    func vaultLine() async throws {
        var config = flowConfig(); config.vaults = ["Alpha": "~/Vaults/Alpha"]
        var w = try FlowWorld([pilot("c1")], config: config)
        await w.tick()
        #expect(builderPrompt(w, "c1").contains("Project vault: ~/Vaults/Alpha. Read INDEX.md first"))
        w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick()
        #expect(w.t3.starts.first { $0.title == "DSP c1 verify" }?.prompt.contains("Project vault: ~/Vaults/Alpha") == true)
        var bare = try FlowWorld([pilot("c1")]); await bare.tick()
        #expect(!builderPrompt(bare, "c1").contains("Project vault"))
    }

    @Test("N stages.test.mjs R185/R186 graphify: the builder is told to build the graph; a PR with no graph gets one nudge, then goes on")
    func graphifyNudge() async throws {
        var config = flowConfig()
        config.graphify = DispatcherGraphify(script: "~/bin/graph-card.sh", version: "1.2.3")
        config.repos["acme/pilot"]?.localPath = try temp().path
        var w = try FlowWorld([pilot("c1")], config: config)
        await w.tick()
        let p = builderPrompt(w, "c1")
        #expect(p.contains("~/bin/graph-card.sh "))
        #expect(p.contains("never run `graphify claude install`"))
        w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        #expect(w.record("c1")?.phase == .building)
        #expect(w.sends.last?.text.contains("graph-card.sh") == true)
        w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        #expect(w.record("c1")?.phase == .ci)
        #expect(w.sink.events.contains { $0.graphify == "missing" && $0.card == "c1" })
    }

    @Test("N stages.test.mjs R185 a graph built in the worktree lets the PR through at once and is logged")
    func graphifyBuilt() async throws {
        var config = flowConfig()
        config.graphify = DispatcherGraphify(script: "~/bin/graph-card.sh", version: "1.2.3")
        config.repos["acme/pilot"]?.localPath = try temp().path
        var w = try FlowWorld([pilot("c1")], config: config)
        await w.tick()
        let worktree = try #require(w.record("c1")?.worktree)
        let out = URL(fileURLWithPath: "\(worktree)/graphify-out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: out.appendingPathComponent(".cherry-graphify.json"))
        w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        #expect(w.record("c1")?.phase == .ci)
        #expect(w.sink.events.contains { $0.graphify == "ok" && $0.card == "c1" })
    }

    @Test("N stages.test.mjs step 8 lines are absent from prompts when neither vaults nor graphify are configured")
    func noStep8() async throws {
        var w = try FlowWorld([pilot("c1")]); await w.tick()
        let p = builderPrompt(w, "c1")
        #expect(!JSRegex(#"graph-card|Code graph|Project vault|feature\/"#).test(p))
    }

    // MARK: Step 12c: prod after promote cards

    @Test("N stages.test.mjs 12c prod after a promote card gets the merge commit of its PR as the approved pin")
    func promotePin() async throws {
        var w = try FlowWorld([stageCard("s3", "prod", deps: "U1 CF-215")])
        promoted(&w)
        await w.tick()
        #expect(builderPrompt(w, "s3").contains("Approved pins:\nacme/other@" + String(repeating: "c", count: 40)))
    }

    @Test("N stages.test.mjs 12c a promote PR that is not merged gives no pin, so prod still blocks")
    func promoteNotMerged() async throws {
        var w = try FlowWorld([stageCard("s3", "prod", deps: "U1 CF-215")])
        promoted(&w); w.gh.info.state = "OPEN"
        await w.tick()
        #expect(builderPrompt(w, "s3").contains("none found: end with RESULT: BLOCKED decision: no approved pins"))
    }

    @Test("N stages.test.mjs 12c a GitHub error reading the PR leaves prod in Ready, and the next tick starts it")
    func promoteGitHubDown() async throws {
        var w = try FlowWorld([stageCard("s3", "prod", deps: "U1 CF-215")])
        promoted(&w); w.gh.prDown = "gh: rate limited"
        await w.tick()
        #expect(w.t3.starts.isEmpty)
        #expect(w.list("s3") == .ready)
        #expect(w.sink.events.contains { ($0.note ?? "").contains("merge commit not read") && ($0.note ?? "").contains("gh: rate limited") })
        w.gh.prDown = nil; await w.tick()
        #expect(JSRegex(#"Approved pins:\nacme\/other@c{40}"#).test(builderPrompt(w, "s3")))
    }

    @Test("N stages.test.mjs 12c two repos, one promote PR not merged: no pins at all, so prod blocks instead of deploying half")
    func promoteHalf() async throws {
        var w = try FlowWorld([stageCard("s3", "prod", deps: "U1 CF-215, U2 CF-217")])
        promoted(&w)
        w.engine.state.cards["CF-217"] = doneRecord("CF-217", promote: "feature/saved-cart", pr: otherPR + "8", repo: "acme/second")
        w.gh.prByURL[otherPR + "8"] = PRInfo(state: "CLOSED")
        await w.tick()
        #expect(builderPrompt(w, "s3").contains("none found: end with RESULT: BLOCKED decision: no approved pins"))
    }

    @Test("N stages.test.mjs 12c one pin per repo: a promote merge after an approved stage replaces its pin for that repo")
    func onePinPerRepo() async throws {
        var w = try FlowWorld([stageCard("s3", "prod", deps: "U1 CF-201, U2 CF-215")])
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: [pin, "acme/second@def5678"])
        promoted(&w, "ddddddd")
        await w.tick()
        let after = builderPrompt(w, "s3").components(separatedBy: "Approved pins:\n")
        let pins = after.count > 1 ? after[1].components(separatedBy: "\n(")[0].jsTrimmed.components(separatedBy: "\n") : []
        #expect(pins == ["acme/other@ddddddd", "acme/second@def5678"])
    }

    // MARK: Step 13: prod is approved only with its pins

    @Test("N stages.test.mjs 13 the prod ask sends him to Cherry Flow and says a bare approve is not taken")
    func prodAsk() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")])
        await prodReady(&w)
        #expect(w.record("s2")?.phase == .asking)
        #expect(w.record("s2")?.givenPins == [pin])
        #expect(has(w, "s2", #"Pat ask: Approve the prod stage of Saved cart\? Test and approve it in Cherry Flow ▸ Deliverables"#))
        #expect(has(w, "s2", "A bare `approve` on this card is not taken for prod"))
    }

    @Test("N stages.test.mjs 13 a bare approve on a prod stage is refused and the card keeps waiting")
    func bareApproveRefused() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")])
        await prodReady(&w)
        w.ownerSays("s2", "approve"); await w.tick()
        #expect(w.record("s2")?.phase == .asking)
        #expect(w.list("s2") == .needsYou)
        #expect(has(w, "s2", "Approve this in Cherry Flow ▸ Deliverables, where the test steps are"))
        w.ownerSays("s2", "approve\nApproved pins:\n\(pin)"); await w.tick()
        #expect(w.list("s2") == .done)
        #expect(w.record("s2")?.approvedPins == [pin])
    }

    @Test("N stages.test.mjs 13 a bare approve still passes a local or dev stage, and their ask names Cherry Flow too")
    func bareApproveDev() async throws {
        var w = try FlowWorld([stageCard("s1", "dev")])
        await w.tick(); w.reply("T1", note); await w.tick()
        #expect(has(w, "s1", #"Pat ask: Approve the dev stage of Saved cart\? Test and approve it in Cherry Flow ▸ Deliverables"#))
        w.ownerSays("s1", "approve"); await w.tick()
        #expect(w.list("s1") == .done)
    }

    @Test("N stages.test.mjs 13 a prod agent that would ship other commits asks the owner to choose, with no decider")
    func wouldShip() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")], config: flowConfig(decider: true))
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: [pin])
        await w.tick()
        w.reply("T1", "CARD NOTE:\nWould ship: acme/other@def5678def5678\nRESULT: BLOCKED decision: pins differ"); await w.tick()
        #expect(w.record("s2")?.phase == .asking)
        #expect(w.record("s2")?.resume?.to == .pins)
        #expect(!w.t3.starts.contains { $0.title.contains("decide") })
        let ask = w.comments("s2").first { $0.contains("Prod would ship code you didn't approve") } ?? ""
        #expect(ask.contains("Approved: acme/other@abc1234"))
        #expect(ask.contains("Would ship: acme/other@def5678def5678"))
        #expect(ask.contains("Nothing was deployed"))
        #expect(w.record("s2")?.pinsAsk?.would == ["acme/other@def5678def5678"])
    }

    @Test("N stages.test.mjs 13 BLOCKED pins differ without Would ship lines still goes to the owner, not the decider")
    func pinsDifferBare() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")], config: flowConfig(decider: true))
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: [pin])
        await w.tick(); w.reply("T1", "RESULT: BLOCKED decision: pins differ"); await w.tick()
        #expect(w.record("s2")?.resume?.to == .pins)
        #expect(!w.t3.starts.contains { $0.title.contains("decide") })
    }

    @Test("N stages.test.mjs 13 a STAGE READY note pinning other commits than prod was given becomes the pins choice")
    func notePinsDiffer() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")])
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: ["acme/other@fff9999"])
        await w.tick(); w.reply("T1", note); await w.tick()
        #expect(w.record("s2")?.resume?.to == .pins)
        #expect(has(w, "s2", #"Would ship: acme\/other@abc1234[\s\S]*The stage note pins these commits"#))
    }

    @Test("N stages.test.mjs 13 a short pin matches the full sha it starts, so the same commit is never a difference")
    func shortPin() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")])
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: ["acme/other@abc1234" + String(repeating: "f", count: 33)])
        await w.tick(); w.reply("T1", note); await w.tick()
        #expect(w.record("s2")?.resume?.to == .stage)
    }

    @Test("N stages.test.mjs 13 on the pins choice: anything else asks again; ship anyway needs pins and a reason, then resumes with them")
    func shipAnyway() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")])
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: [pin])
        await w.tick(); w.reply("T1", "Would ship: acme/other@def5678\nRESULT: BLOCKED decision: pins differ"); await w.tick()
        w.ownerSays("s2", "go ahead"); await w.tick()
        #expect(w.record("s2")?.resume?.to == .pins)
        #expect(w.comments("s2").contains { $0.hasPrefix("Dispatcher | Choose in Cherry Flow ▸ Deliverables: test it again from local, or ship it anyway") })
        w.ownerSays("s2", "ship anyway: docs only"); await w.tick()
        #expect(w.record("s2")?.resume?.to == .pins)
        w.ownerSays("s2", "ship anyway: only a README commit\nShip pins:\nacme/other@def5678"); await w.tick()
        #expect(w.record("s2")?.phase == .building)
        #expect(w.record("s2")?.givenPins == ["acme/other@def5678"])
        #expect(w.record("s2")?.shipAnyway?.reason == "only a README commit")
        #expect(w.sends.contains { $0.text.contains("Deploy exactly these, nothing else:\nacme/other@def5678\nPat's reason: only a README commit") })
        w.reply("T1", note.replacingOccurrences(of: "abc1234", with: "def5678")); await w.tick()
        #expect(w.record("s2")?.resume?.to == .stage)
    }

    @Test("N stages.test.mjs 13 on the pins choice, reject sends prod to Backlog so the stages start again from local")
    func pinsReject() async throws {
        var w = try FlowWorld([stageCard("s2", "prod", deps: "U1 CF-201")])
        w.engine.state.cards["CF-201"] = doneRecord("CF-201", pins: [pin])
        await w.tick(); w.reply("T1", "Would ship: acme/other@def5678\nRESULT: BLOCKED decision: pins differ"); await w.tick()
        w.ownerSays("s2", "reject: pins differ, test it again from local"); await w.tick()
        #expect(w.list("s2") == .backlog)
        #expect(w.record("s2")?.phase == .stopped)
        #expect(has(w, "s2", "Pat chose to test it again from local: pins differ"))
    }

    @Test("N stages.test.mjs 13 a local or dev agent's BLOCKED decision still goes to the decider as before")
    func devDecision() async throws {
        var w = try FlowWorld([stageCard("s1", "dev")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED decision: pins differ"); await w.tick()
        #expect(w.record("s1")?.resume?.to != .pins)
        #expect(w.record("s1")?.phase == .deciding)
    }

    // MARK: Step 13b: promote PRs that conflict, merges only the owner does

    @Test("N stages.test.mjs 13b the promote prompt says to report conflicts, not resolve them")
    func promotePrompt() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await w.tick()
        #expect(builderPrompt(w, "p1").contains("If the PR conflicts with `main`, change nothing (no merge, no rebase) and end with `RESULT: BLOCKED dependency: <PR url> conflicts with main`"))
    }

    @Test("N stages.test.mjs 13b a conflicting promote PR gets a merge card in To Do, no decider, and parks until the PR is mergeable")
    func conflictMergeCard() async throws {
        var w = try FlowWorld([promoteCard("p1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: \(otherPR) conflicts with main"); await w.tick()
        let s = try #require(w.record("p1"))
        #expect(s.phase == .waiting)
        #expect(s.wait?.needs == "mergeable")
        #expect(s.wait?.pr == otherPR)
        #expect(w.list("p1") == .ready)
        #expect(!w.t3.starts.contains { $0.title.contains("decide") })
        let made = try #require(mergeCards(w).first)
        #expect(made.list == .toDo)
        #expect(s.mergeCard == made.id)
        #expect(made.title == "[Alpha] Saved cart: merge main into the feature branch")
        #expect(made.desc.hasPrefix("Topic: Saved cart\nType: build\nRepo: acme/other\nBase: feature/saved-cart\nDepends on: none"))
        #expect(w.comments("p1").contains { $0.contains("Created \(made.id) to merge main into feature/saved-cart") })
    }

    @Test("N stages.test.mjs 13b a second conflict report makes no second merge card")
    func oneMergeCard() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: \(otherPR) conflicts with main"); await w.tick()
        w.gh.reviewState.mergeable = "MERGEABLE"; w.clock.advance(31); await w.tick()
        #expect(w.record("p1")?.phase == .building)
        #expect(w.sends.contains { JSRegex("The conflicts are resolved: .* is mergeable now").test($0.text) })
        w.reply("T1", "RESULT: BLOCKED dependency: \(otherPR) conflicts with main"); await w.tick()
        #expect(mergeCards(w).count == 1)
    }

    @Test("N stages.test.mjs 13b a promote card waiting for its own PR to merge becomes the owner's ask, and finishes when he merges it")
    func ownMergeAsk() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await askedToMerge(&w)
        let s = try #require(w.record("p1"))
        #expect(s.phase == .asking)
        #expect(s.resume?.to == .merge)
        #expect(s.wait?.own == true)
        #expect(w.list("p1") == .needsYou)
        #expect(has(w, "p1", #"Pat ask: Merge https:\/\/github\.com\/acme\/other\/pull\/7 yourself on GitHub"#))
        w.gh.reviewState.state = "MERGED"; w.clock.advance(31); await w.tick()
        #expect(w.record("p1")?.phase == .done)
        #expect(w.list("p1") == .done)
        #expect(w.record("p1")?.pr == otherPR)
    }

    @Test("N stages.test.mjs 13b a wait parked before step 13b on its own promote PR is turned into the ask on the next tick")
    func oldWaitBecomesAsk() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await w.tick()
        w.engine.state.cards["p1"]?.phase = .waiting
        w.engine.state.cards["p1"]?.wait = DispatcherWait(pr: otherPR, needs: "merged", since: .distantPast, checkedAt: .distantPast, text: "x")
        await w.tick()
        #expect(w.list("p1") == .needsYou)
        #expect(w.record("p1")?.wait?.own == true)
    }

    @Test("N stages.test.mjs 13b an ordinary card waiting for another PR still parks in Ready as before")
    func ordinaryWait() async throws {
        var w = try FlowWorld([feat("c1")])
        await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: waiting until https://github.com/acme/other/pull/99 is merged"); await w.tick()
        #expect(w.list("c1") == .ready)
        #expect(w.record("c1")?.wait?.own == false)
    }

    // MARK: Step 13c: the merge ask can be rejected, and follows conflicts

    @Test("N stages.test.mjs 13c the merge ask says he may reject it")
    func mayReject() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await askedToMerge(&w)
        #expect(has(w, "p1", "If it should not be merged, reply `reject: <why>`"))
    }

    @Test("N stages.test.mjs 13c a merge ask whose PR conflicts again goes back to a merge card by itself")
    func conflictsAgain() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await askedToMerge(&w)
        w.gh.reviewState.mergeable = "CONFLICTING"; w.clock.advance(31); await w.tick()
        let s = try #require(w.record("p1"))
        #expect(s.phase == .waiting)
        #expect(s.wait?.needs == "mergeable")
        #expect(w.list("p1") == .ready)
        #expect(mergeCards(w).count == 1)
    }

    @Test("N stages.test.mjs 13c reject on a conflicting promote PR makes the merge card; a second round makes a new one once the first is done")
    func rejectConflicting() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await askedToMerge(&w)
        w.gh.reviewState.mergeable = "CONFLICTING"
        w.ownerSays("p1", "reject: it has conflicts"); await w.tick()
        #expect(w.record("p1")?.wait?.needs == "mergeable")
        let first = try #require(mergeCards(w).first)
        w.engine.state.cards[first.id] = doneRecord(first.id)
        w.gh.reviewState.mergeable = "MERGEABLE"; w.clock.advance(31); await w.tick()
        w.reply("T1", "RESULT: BLOCKED dependency: \(otherPR) conflicts with main"); await w.tick()
        #expect(mergeCards(w).count == 2)
    }

    @Test("N stages.test.mjs 13c reject without conflicts sends the card to Backlog with his reason; anything else asks again")
    func rejectMerge() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await askedToMerge(&w)
        w.gh.reviewState.mergeable = "MERGEABLE"
        w.ownerSays("p1", "looks fine"); await w.tick()
        #expect(w.record("p1")?.phase == .asking)
        #expect(has(w, "p1", "Merge .* on GitHub and I continue by myself, or reply `reject: <why>`"))
        w.ownerSays("p1", "reject: not this week"); await w.tick()
        #expect(w.list("p1") == .backlog)
        #expect(w.record("p1")?.phase == .stopped)
        #expect(has(w, "p1", "Merge rejected by Pat: not this week"))
    }

    @Test("N stages.test.mjs 13c a 13b-style merge wait (phase waiting) becomes the asking question")
    func ownWaitBecomesAsk() async throws {
        var w = try FlowWorld([promoteCard("p1")])
        await w.tick()
        var wait = DispatcherWait(pr: otherPR, needs: "merged", since: .distantPast, checkedAt: .distantPast, text: "x")
        wait.own = true
        w.engine.state.cards["p1"]?.phase = .waiting
        w.engine.state.cards["p1"]?.wait = wait
        await w.tick()
        #expect(w.record("p1")?.phase == .asking)
        #expect(w.record("p1")?.resume?.to == .merge)
    }
}
