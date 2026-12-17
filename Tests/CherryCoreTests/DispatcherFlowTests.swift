import Foundation
import Testing
@testable import CherryCore

// CF-374: the Node dispatcher's flow.test.mjs tests on groom, builder start, CI wait and nudges, run on the fakes of the ports.
// CF-379: the rest of flow.test.mjs (verify, send-back, decider, ask, override, merge) and the provider switch, in the extension
// at the end of this file.
// Businesses (Alpha, Gamma, Lane), repos, people and ids are invented. The clock starts on a Wednesday, as the Node tests do.

/// Wednesday 2026-12-02 12:00 UTC.
let flowStart = noon.addingTimeInterval(-6 * 86400)
let pilotPR = "https://github.com/acme/pilot/pull/7"

/// Collects the engine's events.
final class EventSink: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [DispatcherEvent] = []
    var events: [DispatcherEvent] { lock.lock(); defer { lock.unlock() }; return list }
    func add(_ e: DispatcherEvent) { lock.lock(); list.append(e); lock.unlock() }
    var acts: [String] { events.compactMap(\.act) }
}

/// T3 for engine tests: the locked FakeT3, plus a start that can fail, and what the state store held when each start came.
final class GateT3: T3Threads, @unchecked Sendable {
    let fake = FakeT3()
    let store: FakeStateStore
    private let lock = NSLock()
    private var _failStart = false, _starts: [T3Start] = [], _savedAtStart: [Data?] = []
    init(store: FakeStateStore) { self.store = store }
    var failStart: Bool { get { lock.lock(); defer { lock.unlock() }; return _failStart } set { lock.lock(); _failStart = newValue; lock.unlock() } }
    var starts: [T3Start] { lock.lock(); defer { lock.unlock() }; return _starts }
    var savedAtStart: [Data?] { lock.lock(); defer { lock.unlock() }; return _savedAtStart }

    func start(_ s: T3Start) async throws -> String {
        let saved = store.data
        lock.withLock { _starts.append(s); _savedAtStart.append(saved) }
        if failStart { throw FakeError(message: "rpc timeout") }
        return try await fake.start(s)
    }
    func send(_ thread: String, _ prompt: String) async throws { try await fake.send(thread, prompt) }
    func status(_ thread: String) async throws -> T3Status { try await fake.status(thread) }
    func read(_ thread: String) async throws -> String { try await fake.read(thread) }
    func pending(_ thread: String) async throws -> [T3Pending] { try await fake.pending(thread) }
    func answer(_ thread: String, request: String, text: String) async throws { try await fake.answer(thread, request: request, text: text) }
    func stop(_ thread: String) async throws { try await fake.stop(thread) }
    func stop(_ thread: String, reason: String) async throws { try await fake.stop(thread, reason: reason) }
    func status(thread: String) async throws -> T3ThreadStatus { try await fake.status(thread: thread) }
    func availableModels() async throws -> [String: [String]] { try await fake.availableModels() }
    func settle(_ thread: String) async throws { try await fake.settle(thread) }
    func limits() async throws -> [T3Limit] { try await fake.limits() }
    func switchModel(_ thread: String, to pick: T3Pick) async throws { try await fake.switchModel(thread, to: pick) }
    func models(_ thread: String) async throws -> T3Pick { try await fake.models(thread) }
    func projects() async throws -> [T3Project] { try await fake.projects() }
    func selfTest() async -> T3Health { await fake.selfTest() }
}

/// The config the engine tests run: Alpha with a pilot repo that may auto-merge and one that may not, Gamma, and Lane with its
/// own rules and a merge-on-green repo.
func flowConfig(decider: Bool = false) -> DispatcherConfig {
    var c = DispatcherConfig()
    c.mode = .live
    c.owner = "Pat"
    c.businesses = [
        "Alpha": DispatcherBusinessConfig(titlePrefix: "[Alpha]", wip: 3, autoMerge: ["acme/pilot"]),
        "Gamma": DispatcherBusinessConfig(titlePrefix: "[Gamma]", wip: 2, autoMerge: ["gamma/text"]),
        "Lane": DispatcherBusinessConfig(titlePrefix: "[Lane]", wip: 2, autoMerge: ["org2/deals"]),
    ]
    let claude = DispatcherPick(provider: "claudeAgent", model: "opus-x"), codex = DispatcherPick(provider: "codex", model: "gpt-x")
    let judge = decider ? DispatcherPick(provider: "claudeAgent", model: "opus-x", authority: "technical") : nil
    c.repos["acme/pilot"] = DispatcherRepoConfig(t3Project: "pilot", baseBranch: "main", level: .a, autoMerge: true, localPath: "~/dev/pilot",
                                                 builder: claude, verifier: codex, decider: judge, business: "Alpha")
    c.repos["acme/other"] = DispatcherRepoConfig(t3Project: "other", baseBranch: "main", level: .b, localPath: "~/dev/other",
                                                 builder: claude, verifier: codex, decider: judge, business: "Alpha")
    c.repos["gamma/text"] = DispatcherRepoConfig(t3Project: "text", baseBranch: "main", level: .a, autoMerge: true, localPath: "~/dev/text",
                                                 builder: codex, verifier: claude, business: "Gamma")
    var deals = DispatcherRepoConfig(t3Project: "deals", baseBranch: "main", level: .b, mergeOnGreen: true, localPath: "~/dev/deals",
                                     builder: claude, verifier: codex, business: "Lane")
    deals.mergeGate = "gate"
    deals.requireCi = false
    deals.repoRules = "Lane rules: this repo is the deals app and has nothing to do with the Alpha repos. Use the sandbox account only."
    deals.verifierRules = "you are the CI gate: run the whole test suite yourself and FAIL on any red test."
    c.repos["org2/deals"] = deals
    c.maxBlocked = 3; c.maxCiFixes = 3; c.maxPhaseMinutes = 120; c.ciWaitMinutes = 60; c.maxErrors = 3
    c.waitCheckMinutes = 30; c.staleWaitBusinessDays = 3; c.groomPerTick = 1; c.maxDecisions = 3; c.maxSendBacks = 2
    c.maxReverifies = 3; c.maxDiffLines = 400
    c.protectedPaths = [#"(^|/)(auth|security|iam)(/|\.)"#, #"^\.github/"#, #"(^|/)(migrations?|db/migrate)/"#]
    c.testPaths = [#"(^|/)tests?/"#, #"\.(test|spec)\.[cm]?[jt]sx?$"#]
    return c
}

/// One engine on fakes, with what the Node tests read off their world.
struct FlowWorld {
    let clock: FixedClock
    let board: FakeBoard
    let t3: GateT3
    let gh = FakeGitHub()
    let access = FakeAccess()
    let store = FakeStateStore()
    let sink = EventSink()
    var engine: DispatcherEngine

    init(_ cards: [BoardCard], config: DispatcherConfig = flowConfig(), start: Date = flowStart) throws {
        clock = FixedClock(start)
        board = FakeBoard(clock: clock, cards: cards)
        t3 = GateT3(store: store)
        let sink = sink
        engine = try DispatcherEngine(board: board, t3: t3, gh: gh, access: access, config: config, state: store,
                                      prompts: DispatcherPromptBook(), clock: clock, log: { sink.add($0) })
    }

    mutating func tick() async { await engine.tick() }

    /// The thread ends its turn with this reply, a minute later.
    func reply(_ thread: String, _ text: String) {
        clock.advance(1)
        t3.fake.replies[thread] = text
        t3.fake.statuses[thread] = .finished(at: clock.now)
    }

    /// The owner comments on the card, a minute later.
    func ownerSays(_ id: String, _ text: String) {
        clock.advance(1)
        board.notes[id, default: []].append(CardComment(date: clock.now, text: text))
    }

    func list(_ id: String) -> ListKind? { board.cards.first { $0.id == id }?.list }
    func desc(_ id: String) -> String { board.cards.first { $0.id == id }?.desc ?? "" }
    func comments(_ id: String) -> [String] { board.notes[id]?.map(\.text) ?? [] }
    func record(_ id: String) -> DispatcherCardRecord? { engine.state.cards[id] }
    var merges: [String] { gh.calls.filter { $0.hasPrefix("merge ") } }

    /// Messages sent to threads, oldest first.
    var sends: [(thread: String, text: String)] {
        t3.fake.calls.compactMap { line in
            guard line.hasPrefix("send "), let bar = line.range(of: " | ") else { return nil }
            return (String(line[line.index(line.startIndex, offsetBy: 5)..<bar.lowerBound]), String(line[bar.upperBound...]))
        }
    }
    var answers: [String] { t3.fake.calls.filter { $0.hasPrefix("answer ") } }
}

func pilot(_ id: String, _ title: String = "[Alpha] Pilot — X", list: ListKind = .ready, extra: String = "") -> BoardCard {
    BoardCard(id: id, list: list, title: title, desc: "Type: build\nRepo: acme/pilot · Path: src\n## Goal\nx" + extra)
}

func todoCard(_ id: String, extra: String = "") -> BoardCard {
    BoardCard(id: id, list: .toDo, title: "[Alpha] Pilot U9", desc: "Type: build\nRepo: acme/pilot · Path: src\nDepends on: U5 Qz7kLm2P merged\n## Open questions\n- [NEEDS CLARIFICATION: team list — default: Admin creates them — owner: Pat]\n- [NEEDS CLARIFICATION: U9 worker — none assigned — owner: Pat]\n" + extra)
}

@Suite struct DispatcherFlowTests {
    // MARK: Builder start

    @Test("N flow.test.mjs PR from another repo is never reviewed or merged")
    func otherRepoPR() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "RESULT: PR https://github.com/acme/other/pull/9"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.verifier == nil)
        #expect(w.comments("c1").last?.hasPrefix("Dispatcher | Pat ask: Builder reported https://github.com/acme/other/pull/9, which is not in acme/pilot.") == true)
    }

    @Test("N flow.test.mjs PR against a non-base branch is never reviewed or merged")
    func otherBasePR() async throws {
        var w = try FlowWorld([pilot("c1")])
        w.gh.info.baseRef = "release"
        await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.resume?.baseWatch == pilotPR)
    }

    @Test("N flow.test.mjs failed start goes to the owner and is not retried every tick")
    func failedStart() async throws {
        var w = try FlowWorld([pilot("c1")])
        w.t3.failStart = true
        await w.tick(); await w.tick(); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.phase == .asking)
        #expect(w.sink.acts.filter { $0.contains("start builder") }.count == 1)
        #expect(w.comments("c1").last?.contains("Could not start the builder") == true)
    }

    @Test("N flow.test.mjs WIP limit and scope: only pilot cards, at most wip.alpha at once")
    func wipLimit() async throws {
        let other = BoardCard(id: "x", list: .ready, title: "[Alpha] other", desc: "Repo: acme/other")
        var w = try FlowWorld([pilot("a"), pilot("b"), pilot("c"), pilot("d"), other])
        await w.tick()
        #expect(["a", "b", "c", "d", "x"].map { w.list($0) } == [.building, .building, .building, .ready, .ready])
    }

    @Test("N flow.test.mjs dry run writes nothing")
    func dryRun() async throws {
        var config = flowConfig(); config.dryRun = true
        var w = try FlowWorld([pilot("c1")], config: config)
        await w.tick()
        #expect(w.list("c1") == .ready)
        #expect(w.engine.state.cards.isEmpty)
        #expect(w.sink.events.contains { $0.act == "start builder c1 on acme/pilot" && $0.dry == true })
        #expect(w.t3.starts.isEmpty)
        #expect(w.board.calls.allSatisfy { $0 == "openCards" })
    }

    @Test("N flow.test.mjs existing PR goes into the builder prompt")
    func existingPR() async throws {
        var w = try FlowWorld([pilot("e1", extra: "\nExisting PR: https://github.com/acme/pilot/pull/34")])
        await w.tick()
        #expect(w.t3.starts.first?.prompt.contains("already has an open PR: https://github.com/acme/pilot/pull/34") == true)
    }

    @Test("N flow.test.mjs starting card restarts only on an exact 'retry'")
    func retryStart() async throws {
        var w = try FlowWorld([pilot("c1")])
        w.t3.failStart = true; await w.tick()
        w.ownerSays("c1", "ok go")
        await w.tick()
        #expect(w.record("c1")?.phase == .asking)
        w.t3.failStart = false
        w.ownerSays("c1", "retry")
        await w.tick()
        #expect(w.record("c1") == nil || w.record("c1")?.phase == .building)
        #expect(w.list("c1") == .building)
    }

    // MARK: Building

    @Test("N flow.test.mjs question -> Needs the owner -> answer resumes builder")
    func questionResumes() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "RESULT: QUESTION: Which bank first?"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        w.clock.advance(5); w.ownerSays("c1", "Start with the north bank")
        await w.tick()
        #expect(w.list("c1") == .building)
        #expect(w.sends.last?.text.contains("Start with the north bank") == true)
    }

    @Test("N flow.test.mjs T3 pending question is answered on the request id")
    func pendingAnswered() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick()
        w.t3.fake.statuses["T1"] = .waiting
        w.t3.fake.pendingList["T1"] = [T3Pending(id: "R1", thread: "T1", text: "Which env?")]
        await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.comments("c1").last?.contains("Which env?") == true)
        w.ownerSays("c1", "dev")
        await w.tick()
        #expect(w.answers.last == "answer T1 | R1 | dev")
    }

    @Test("N flow.test.mjs access block goes straight to the owner; flaky blocks retry until the cap")
    func accessAndFlakyBlocks() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "RESULT: BLOCKED access: no npm token"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.board.calls.contains("label c1 | blocked:access"))
        var w2 = try FlowWorld([pilot("c2")])
        await w2.tick()
        for _ in 0..<3 { w2.reply("T1", "RESULT: BLOCKED ci-flaky: timeout"); await w2.tick() }
        #expect(w2.list("c2") == .needsYou)
        #expect(w2.comments("c2").suffix(2).joined().contains("Stopped after 3 blocks"))
        #expect(w2.sends.filter { $0.text.contains("Your last run stopped (ci-flaky: timeout)") }.count == 2)
    }

    @Test("N flow.test.mjs a builder stuck running reaches Needs the owner after 3x maxPhaseMinutes")
    func stuckBuilder() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.clock.advance(3 * 120 + 1); await w.tick()
        #expect(w.list("c1") == .needsYou)
    }

    @Test("N flow.test.mjs one answer is consumed once")
    func answerOnce() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "RESULT: QUESTION: which?"); await w.tick()
        w.ownerSays("c1", "A")
        await w.tick(); w.reply("T1", "RESULT: QUESTION: and then?"); await w.tick()
        await w.tick()
        #expect(w.record("c1")?.phase == .asking, "old answer must not be reused for the new question")
    }

    @Test("N flow.test.mjs first-turn T3 error is resent once without counting as a block")
    func firstTurnError() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.t3.fake.statuses["T1"] = .failed(""); await w.tick()
        #expect(w.record("c1")?.blocked == 0)
        #expect(w.list("c1") == .building)
        #expect(w.sends.last?.text.contains("launch: the first turn failed to start") == true)
        w.t3.fake.statuses["T1"] = .failed(""); await w.tick()
        #expect(w.record("c1")?.blocked == 1, "second error on the same thread counts")
    }

    @Test("N flow.test.mjs builder CARD NOTE is posted on the card by the dispatcher")
    func cardNote() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "work\nCARD NOTE:\nReadback: PRs #607 and #584 cleared.\nRESULT: PR \(pilotPR)"); await w.tick()
        #expect(w.comments("c1").contains("Builder | Readback: PRs #607 and #584 cleared."))
    }

    @Test func aReplyWithoutResultIsNudgedOnceThenBlocked() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "I think I am done."); await w.tick()
        #expect(w.sends.last?.text.hasPrefix("Your reply did not end with a RESULT line.") == true)
        #expect(w.list("c1") == .building)
        w.reply("T1", "Still done."); await w.tick()
        #expect(w.board.calls.contains("label c1 | blocked:no-result"))
        #expect(w.sends.last?.text.contains("no-result: builder ended twice without a RESULT line") == true)
    }

    // MARK: CI wait

    @Test("N flow.test.mjs red CI sends builder back, capped")
    func redCI() async throws {
        var w = try FlowWorld([pilot("c1")])
        w.gh.requiredChecks = [PRCheck(bucket: "fail")]
        await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        await w.tick()
        #expect(w.list("c1") == .building)
        #expect(w.sends.last?.text.contains("CI is red") == true)
        #expect(w.comments("c1").last == "Dispatcher | Required CI red on aaaaaaa; sent back to builder (fix 1/3).")
    }

    @Test func greenCIStartsTheVerifierOnTheOtherProvider() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        #expect(w.list("c1") == .verifying)
        #expect(w.record("c1")?.phase == .ci)
        await w.tick()
        #expect(w.record("c1")?.phase == .verifying)
        #expect(w.record("c1")?.verifier == "T2")
        #expect(w.record("c1")?.verifiedHead == "aaaaaaa111")
        let v = try #require(w.t3.starts.last)
        #expect(v.title == "DSP c1 verify")
        #expect(v.pick.provider == "codex")
        #expect(v.prompt.contains("PR: \(pilotPR) at head aaaaaaa111"))
        #expect(w.comments("c1").last == "Dispatcher | Required CI green on aaaaaaa. Verifier started: T3 thread T2 (gpt-x).")
    }

    @Test func ciThatNeverTurnsGreenGoesToTheOwnerAfterTheWait() async throws {
        var w = try FlowWorld([pilot("c1")])
        w.gh.requiredChecks = [PRCheck(bucket: "pending")]
        await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        await w.tick()
        #expect(w.record("c1")?.phase == .ci)
        w.clock.advance(61); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.resume?.to == .ci)
        #expect(w.comments("c1").last?.contains("No green required CI on \(pilotPR) after 60 min (state: pending).") == true)
    }

    // MARK: Waits

    @Test("N flow.test.mjs dependency on something unreachable goes to Backlog, never Needs the owner")
    func unreachableDependency() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: upstream pins glob"); await w.tick()
        #expect(w.list("c1") == .backlog)
        #expect(w.record("c1")?.phase == .stopped)
        #expect(w.comments("c1").last?.contains("outside the dispatcher's reach") == true)
    }

    @Test("N flow.test.mjs dependency on another PR parks the card in Ready and resumes it when that PR merges")
    func parkedOnPR() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: PR #250 not merged yet"); await w.tick()
        #expect(w.list("c1") == .ready)
        #expect(w.record("c1")?.phase == .waiting)
        #expect(w.record("c1")?.wait?.pr == "https://github.com/acme/pilot/pull/250")
        await w.tick()
        #expect(w.t3.starts.count == 1, "a parked card is not restarted from Ready")
        w.gh.reviewState = PRReviews(state: "MERGED", headSha: "bbbbbbb222")
        w.clock.advance(31); await w.tick()
        #expect(w.list("c1") == .building)
        #expect(w.record("c1")?.phase == .building)
        #expect(w.sends.last?.text.contains("dependency is met") == true)
    }

    @Test("N flow.test.mjs waiting on someone else's review resumes on their approval of the current head")
    func waitsOnApproval() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: PR #612 needs approval by reviewer1 on the current head"); await w.tick()
        #expect(w.record("c1")?.wait?.by == "reviewer1")
        w.gh.reviewState = PRReviews(state: "OPEN", headSha: "bbbbbbb222", reviews: [PRReview(author: "reviewer1", state: "APPROVED", commit: "old")])
        w.clock.advance(31); await w.tick()
        #expect(w.record("c1")?.phase == .waiting, "approval of an old head does not count")
        w.gh.reviewState.reviews.append(PRReview(author: "reviewer1", state: "APPROVED", commit: "bbbbbbb222"))
        w.clock.advance(31); await w.tick()
        #expect(w.record("c1")?.phase == .building)
    }

    @Test("N flow.test.mjs a wait reaches the owner only after 3 business days, once, and goes back to waiting on his reply")
    func staleWait() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED dependency: PR #250 not merged yet"); await w.tick()
        w.clock.advance(60 * 24 * 2); await w.tick()
        #expect(w.list("c1") == .ready)
        w.clock.advance(60 * 24 * 2); await w.tick() // Wednesday + 4 days = Sunday: 2 business days
        #expect(w.list("c1") == .ready)
        w.clock.advance(60 * 24 * 1); await w.tick() // Monday: 3 business days
        #expect(w.list("c1") == .needsYou)
        #expect(w.comments("c1").last?.contains("Nudge them") == true)
        w.ownerSays("c1", "keep waiting")
        await w.tick()
        #expect(w.list("c1") == .ready)
        #expect(w.record("c1")?.phase == .waiting)
        #expect(w.record("c1")?.wait?.nudged == false)
    }

    // MARK: Groom

    @Test("N flow.test.mjs groomer decides open questions, records them on the card, waits for deps, then moves to Ready")
    func groomerDecides() async throws {
        let dep = BoardCard(id: "Qz7kLm2P", list: .verifying, title: "dependency")
        var w = try FlowWorld([todoCard("g1"), dep], config: flowConfig(decider: true))
        await w.tick()
        let g = try #require(w.engine.state.groom["g1"])
        #expect(g.phase == "deciding")
        #expect(!w.desc("g1").contains("worker — none assigned"), "worker question resolved in code")
        w.reply(try #require(g.thread), "notes\nDECISIONS:\nQ1: Admin creates teams in Pilot")
        await w.tick()
        #expect(w.desc("g1").contains("- Decided (decider, 2026-12-02): team list: Admin creates teams in Pilot"))
        #expect(!w.desc("g1").contains("NEEDS CLARIFICATION"))
        #expect(w.list("g1") == .toDo, "dependency not Done yet")
        #expect(w.comments("g1").contains { $0.hasPrefix("Decider | Readiness: decided 1 open question(s)") })
        w.board.cards[1].list = .done
        await w.tick()
        #expect(w.list("g1") == .building, "moved to Ready and started in the same tick")
        #expect(w.comments("g1").contains { $0.contains("Ready: no open questions, dependencies Done (Qz7kLm2P)") })
    }

    @Test("N flow.test.mjs groomer escalation goes to Needs the owner and the owner's answer is recorded")
    func groomerEscalates() async throws {
        let dep = BoardCard(id: "Qz7kLm2P", list: .done, title: "dependency")
        var w = try FlowWorld([todoCard("g2"), dep], config: flowConfig(decider: true))
        await w.tick()
        w.reply(try #require(w.engine.state.groom["g2"]?.thread), "DECISIONS:\nQ1: ESCALATE customer-facing")
        await w.tick()
        #expect(w.list("g2") == .needsYou)
        w.ownerSays("g2", "Leads create teams")
        await w.tick()
        #expect(w.desc("g2").contains("- Decided (Pat, 2026-12-02): team list: Leads create teams"))
        #expect(w.list("g2") == .toDo)
        await w.tick()
        #expect(w.list("g2") == .building)
    }

    @Test("N flow.test.mjs missing access keeps the card in To Do and lists it on one digest card")
    func accessDigest() async throws {
        let card = pilot("c1", list: .toDo, extra: "\nNeeds access: aws profile `model-hml`, Keychain `router-hml`")
        var w = try FlowWorld([card])
        w.access.missing = [.keychain("router-hml", account: nil)]
        await w.tick()
        #expect(w.list("c1") == .toDo)
        let digest = try #require(w.board.cards.first { $0.title == "Dispatcher: access needed" })
        #expect(digest.list == .needsYou)
        #expect(w.comments(digest.id).last?.contains("Keychain router-hml") == true)
        #expect(w.comments(digest.id).last?.contains("aws profile") == false)
        await w.tick()
        #expect(w.comments(digest.id).count == 1, "at most one digest a day")
        w.access.missing = []
        await w.tick()
        #expect(w.list("c1") != .toDo)
        #expect(w.list(digest.id) == .done)
    }

    @Test("N flow.test.mjs an AC that needs an owner signature becomes a readiness question for the decider")
    func signatureQuestion() async throws {
        let card = pilot("c1", list: .toDo, extra: "\n## Acceptance criteria\n- AC3: Pat posts the signed AC3 confirmation on the card")
        var w = try FlowWorld([card], config: flowConfig(decider: true))
        await w.tick()
        #expect(w.list("c1") == .toDo)
        let g = try #require(w.engine.state.groom["c1"])
        #expect(g.phase == "deciding")
        w.reply(try #require(g.thread), "DECISIONS:\nQ1: AC3 is met when the PR body shows terraform plan output with no destroy")
        await w.tick()
        #expect(w.desc("c1").contains("Decided (decider, 2026-12-02): "))
        #expect(w.desc("c1").contains("terraform plan output"))
        #expect(!w.desc("c1").contains("\n- AC3:"))
        await w.tick()
        #expect(w.list("c1") != .toDo)
    }

    // MARK: Config

    @Test("N flow.test.mjs a non-pilot Alpha repo can never auto-merge, even if configured to")
    func nonPilotNeverAutoMerges() {
        let policy = flowConfig().autoMergePolicy, levelA = DispatcherRepoRules(level: .a, autoMerge: true)
        #expect(!DispatcherCore.autoMergeAllowed("acme/other", levelA, policy: policy))
        #expect(DispatcherCore.autoMergeAllowed("Acme/Pilot".lowercased(), levelA, policy: policy))
        #expect(DispatcherCore.autoMergeAllowed("gamma/text", levelA, policy: policy))
    }

    @Test("N flow.test.mjs full config: only Pilot and Gamma can auto-merge; Alpha repos never")
    func fullConfig() throws {
        let config = flowConfig()
        _ = try FlowWorld([], config: config)
        for (repo, rc) in config.repos where repo.hasPrefix("acme/") && repo != "acme/pilot" {
            #expect(!DispatcherCore.autoMergeAllowed(repo, rc.rules, policy: config.autoMergePolicy), "\(repo)")
        }
        let gamma = try #require(config.repos["gamma/text"])
        #expect(DispatcherCore.autoMergeAllowed("gamma/text", gamma.rules, policy: config.autoMergePolicy))
        #expect(gamma.builder?.provider != gamma.verifier?.provider)
    }

    // MARK: Engine rules of this card

    @Test("T16 record saved before builder starts")
    func recordSavedBeforeStart() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick()
        let saved = try #require(w.t3.savedAtStart.first ?? nil)
        let state = try DispatcherState.decoder().decode(DispatcherState.self, from: saved)
        let record = try #require(state.cards["c1"])
        #expect(record.phase == .starting)
        #expect(record.builder == nil)
        #expect(w.record("c1")?.builder == "T1")

        var same = flowConfig()
        same.repos["acme/pilot"]?.verifier = DispatcherPick(provider: "claudeAgent", model: "opus-y")
        #expect(throws: DispatcherEngineError.config("acme/pilot: builder and verifier must use different providers (both claudeAgent)")) {
            _ = try FlowWorld([pilot("c1")], config: same)
        }
    }

    @Test func eventsUseTheNodeKeys() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick()
        let lines = w.sink.events.map(\.jsonLine)
        #expect(lines.contains(#"{"t":"2026-12-02T12:00:00.000Z","card":"c1","to":"starting"}"#))
        #expect(lines.contains(#"{"t":"2026-12-02T12:00:00.000Z","card":"c1","from":"starting","to":"building"}"#))
        #expect(lines.contains(#"{"t":"2026-12-02T12:00:00.000Z","act":"move c1 -> Building","dry":false}"#))
    }

    @Test func offModeDoesNothing() async throws {
        var config = flowConfig(); config.mode = .off
        var w = try FlowWorld([pilot("c1")], config: config)
        await w.tick()
        #expect(w.board.calls.isEmpty)
        #expect(w.t3.starts.isEmpty)
    }
}

// MARK: - CF-379: verify, send-back, decider, ask, override, merge and provider switch

/// Builder reports the PR, CI is green and the verifier starts: three ticks after the first.
private func toVerifying(_ w: inout FlowWorld) async {
    await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick()
}

/// CI stays red through three fix rounds; the next tick finds the cap.
private func toRedCI(_ w: inout FlowWorld) async {
    await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
    w.gh.requiredChecks = [PRCheck(bucket: "fail")]
    for _ in 0..<3 { await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick() }
    await w.tick()
}

private func nonAuto() -> DispatcherConfig {
    var c = flowConfig()
    c.repos["acme/pilot"]?.level = .c; c.repos["acme/pilot"]?.autoMerge = false
    return c
}

extension DispatcherFlowTests {
    // MARK: Verify and merge

    @Test("N flow.test.mjs happy path: Ready -> Building -> Verifying -> merged -> Done")
    func happyPath() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick()
        #expect(w.list("c1") == .building)
        #expect(w.record("c1")?.builder == "T1")
        w.reply("T1", "done\nRESULT: PR \(pilotPR)")
        await w.tick()
        #expect(w.list("c1") == .verifying)
        #expect(w.record("c1")?.phase == .ci)
        await w.tick()
        #expect(w.record("c1")?.phase == .verifying)
        #expect(w.record("c1")?.verifier == "T2")
        w.reply("T2", "all good\nVERDICT: PASS")
        await w.tick()
        #expect(w.merges == ["merge \(pilotPR) | aaaaaaa111 | squash"])
        #expect(w.list("c1") == .done)
        #expect(w.record("c1")?.phase == .done)
    }

    @Test("N flow.test.mjs verifier FAIL sends findings back; third FAIL goes to Needs the owner")
    func failSendsBack() async throws {
        var w = try FlowWorld([pilot("c1")])
        await toVerifying(&w)
        for i in 1...3 {
            let vt = try #require(w.record("c1")?.verifier)
            w.reply(vt, "VERDICT: FAIL\n1. a.ts:1 broken")
            await w.tick()
            if i <= 2 {
                #expect(w.list("c1") == .building)
                #expect(w.sends.last?.text.contains("a.ts:1 broken") == true)
                w.reply("T1", "fixed\nRESULT: PR \(pilotPR)"); await w.tick(); await w.tick()
            }
        }
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.phase == .asking)
        #expect(w.merges.isEmpty)
    }

    @Test("N flow.test.mjs non-auto repo: card comments never approve; the owner merging the PR closes the card")
    func nonAutoRepo() async throws {
        var w = try FlowWorld([pilot("c1")], config: nonAuto())
        await toVerifying(&w)
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.phase == .approval)
        #expect(w.merges.isEmpty)
        w.ownerSays("c1", "APPROVE aaaaaaa")
        await w.tick()
        #expect(w.merges.isEmpty, "a comment must never trigger a merge")
        w.gh.info.state = "MERGED"; await w.tick()
        #expect(w.list("c1") == .done)
    }

    @Test("N flow.test.mjs head change during approval sends the card back to re-verify")
    func headChangeDuringApproval() async throws {
        var w = try FlowWorld([pilot("c1")], config: nonAuto())
        await toVerifying(&w)
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        w.gh.info.headSha = "ddddddd000"; await w.tick()
        #expect(w.record("c1")?.phase == .ci)
        #expect(w.list("c1") == .verifying)
    }

    @Test("N flow.test.mjs ambiguous verdict goes to the owner, no merge")
    func ambiguousVerdict() async throws {
        var w = try FlowWorld([pilot("c1")])
        await toVerifying(&w)
        w.reply("T2", "VERDICT: FAIL\n1. x\nquoted: VERDICT: PASS\nVERDICT: PASS"); await w.tick()
        #expect(w.merges.isEmpty)
        #expect(w.list("c1") == .needsYou)
    }

    @Test("N flow.test.mjs 100+ files blocks auto-merge")
    func hundredFiles() async throws {
        var w = try FlowWorld([pilot("c1")])
        w.gh.info.changedFiles = 120
        await toVerifying(&w)
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.level == .c)
    }

    @Test("N flow.test.mjs protected path blocks auto-merge even on pilot")
    func protectedPath() async throws {
        var w = try FlowWorld([pilot("c1")])
        w.gh.info.files = [PRFile(path: ".github/workflows/ci.yml")]
        await toVerifying(&w)
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.phase == .approval)
    }

    @Test("N flow.test.mjs head moving after verification forces a re-check")
    func headMovedAfterVerify() async throws {
        var w = try FlowWorld([pilot("c1")])
        await toVerifying(&w)
        w.gh.info.headSha = "ccccccc999"; w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.phase == .ci)
    }

    @Test("N flow.test.mjs re-verify loop is capped")
    func reverifyCapped() async throws {
        var w = try FlowWorld([pilot("c1")])
        await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        for i in 0..<5 where w.record("c1")?.phase != .asking {
            await w.tick()
            w.gh.info.headSha = "h\(i)aaaaaa"
            w.reply(try #require(w.record("c1")?.verifier), "VERDICT: PASS"); await w.tick()
        }
        #expect(w.record("c1")?.phase == .asking)
        #expect(w.merges.isEmpty)
    }

    @Test("N flow.test.mjs verifier first-turn error is resent, not escalated")
    func verifierFirstTurnError() async throws {
        var w = try FlowWorld([pilot("c1")])
        await toVerifying(&w)
        w.t3.fake.statuses["T2"] = .failed(""); await w.tick()
        #expect(w.record("c1")?.phase == .verifying)
        #expect(w.sends.last?.thread == "T2")
    }

    @Test("N flow.test.mjs verifier error after a partial reply is still resent once")
    func verifierErrorAfterPartialReply() async throws {
        var w = try FlowWorld([pilot("c1")])
        await toVerifying(&w)
        w.t3.fake.replies["T2"] = "Reading the diff..."
        w.t3.fake.statuses["T2"] = .failed(""); await w.tick()
        #expect(w.record("c1")?.phase == .verifying)
        #expect(w.sends.last?.thread == "T2")
    }

    // MARK: Decider

    @Test("N flow.test.mjs decider answers a builder question; decision goes to the builder and is logged on the card")
    func deciderAnswers() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: QUESTION: keep the lock or drop it?"); await w.tick()
        #expect(w.record("c1")?.phase == .deciding)
        #expect(w.list("c1") == .building)
        let dt = try #require(w.record("c1")?.decision?.thread)
        w.reply(dt, "Reasoning...\nDECISION: Drop the lock; list it as a follow-up."); await w.tick()
        #expect(w.record("c1")?.phase == .building)
        #expect(w.sends.last?.text.contains("Drop the lock") == true)
        #expect(w.sends.last?.thread == "T1")
        #expect(w.comments("c1").contains { $0.hasPrefix("Decider | ") })
        #expect(w.list("c1") != .needsYou)
    }

    @Test("N flow.test.mjs decider escalation goes to Needs the owner with its reason")
    func deciderEscalates() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED decision: prod flag?"); await w.tick()
        w.reply(try #require(w.record("c1")?.decision?.thread), "ESCALATE: needs a prod deploy; options A/B"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.comments("c1").last?.contains("Decider escalated: needs a prod deploy") == true)
    }

    @Test("N flow.test.mjs access blocks skip the decider")
    func accessSkipsDecider() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: BLOCKED access: no token"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.decisions == nil)
    }

    @Test("N flow.test.mjs decider is capped per card")
    func deciderCapped() async throws {
        var config = flowConfig(decider: true); config.maxDecisions = 1
        var w = try FlowWorld([pilot("c1")], config: config)
        await w.tick(); w.reply("T1", "RESULT: QUESTION: a?"); await w.tick()
        w.reply(try #require(w.record("c1")?.decision?.thread), "DECISION: do A"); await w.tick()
        w.reply("T1", "RESULT: QUESTION: b?"); await w.tick()
        #expect(w.list("c1") == .needsYou)
    }

    @Test("N flow.test.mjs send-back cap gets one decider round, then the owner; never a merge")
    func sendBackCap() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await toVerifying(&w)
        for i in 0..<3 {
            w.reply(try #require(w.record("c1")?.verifier), "VERDICT: FAIL\n1. x"); await w.tick()
            if i < 2 { w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick() }
        }
        #expect(w.record("c1")?.phase == .deciding)
        w.reply(try #require(w.record("c1")?.decision?.thread), "DECISION: fix finding 1 only"); await w.tick()
        #expect(w.record("c1")?.phase == .building)
        #expect(w.record("c1")?.sendBacks == 1)
        w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick()
        w.reply(try #require(w.record("c1")?.verifier), "VERDICT: FAIL\n1. x"); await w.tick()
        w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick()
        w.reply(try #require(w.record("c1")?.verifier), "VERDICT: FAIL\n1. x"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.merges.isEmpty)
    }

    @Test("N flow.test.mjs the owner can override a decider decision")
    func ownerOverridesDecider() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await w.tick(); w.reply("T1", "RESULT: QUESTION: a?"); await w.tick()
        w.reply(try #require(w.record("c1")?.decision?.thread), "DECISION: do A"); await w.tick()
        w.ownerSays("c1", "override: do B instead")
        await w.tick()
        #expect(w.sends.last?.text.contains("do B instead") == true)
    }

    @Test("N flow.test.mjs verifier and decider prompts carry the owner's decisions from card comments")
    func promptsCarryDecisions() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        w.board.notes["c1"] = [CardComment(date: flowStart.addingTimeInterval(-3600), text: "Drop both. No lease code."),
                               CardComment(date: flowStart.addingTimeInterval(-3540), text: "Desk Bot | noise")]
        await toVerifying(&w)
        let verifier = try #require(w.t3.starts.last)
        #expect(verifier.title == "DSP c1 verify")
        #expect(verifier.prompt.contains("Drop both. No lease code."))
        #expect(!verifier.prompt.contains("Desk Bot"))
        w.reply(try #require(w.record("c1")?.verifier), "VERDICT: FAIL\n1. x"); await w.tick()
        w.reply("T1", "RESULT: QUESTION: keep lease?"); await w.tick()
        let decider = try #require(w.t3.starts.last)
        #expect(decider.title == "DSP c1 decide")
        #expect(decider.prompt.contains("Drop both. No lease code."))
    }

    @Test("N flow.test.mjs override during verifying abandons the verifier and goes to the builder, once")
    func overrideDuringVerifying() async throws {
        var w = try FlowWorld([pilot("c1")])
        await toVerifying(&w)
        #expect(w.record("c1")?.phase == .verifying)
        w.ownerSays("c1", "override: remove the lease code")
        await w.tick()
        #expect(w.record("c1")?.phase == .building)
        #expect(w.list("c1") == .building)
        #expect(w.sends.last?.text.contains("remove the lease code") == true)
        #expect(w.sends.last?.thread == "T1")
        #expect(w.t3.fake.calls.contains("settle T2"))
        let n = w.sends.count
        await w.tick()
        #expect(w.sends.count == n, "same override not resent")
    }

    // MARK: CI that stays red

    @Test("N flow.test.mjs CI red after 3 fix rounds goes to the decider, not the owner")
    func redCIGoesToDecider() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await toRedCI(&w)
        #expect(w.record("c1")?.phase == .deciding)
        #expect(w.list("c1") != .needsYou)
    }

    @Test("N flow.test.mjs decider DISCARD moves the card to Discarded")
    func deciderDiscard() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await toRedCI(&w)
        w.reply(try #require(w.record("c1")?.decision?.thread), "DECISION: DISCARD: the card asks for a check GitHub cannot run"); await w.tick()
        #expect(w.list("c1") == .discarded)
        #expect(w.record("c1")?.phase == .stopped)
    }

    @Test("N flow.test.mjs decider RESCOPE sends the card to To Do with an open question so it is not rebuilt unchanged")
    func deciderRescope() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await toRedCI(&w)
        w.reply(try #require(w.record("c1")?.decision?.thread), "DECISION: RESCOPE: only the parser, drop the exporter"); await w.tick()
        #expect(w.list("c1") == .toDo)
        #expect(w.record("c1") == nil)
        #expect(JSRegex("NEEDS CLARIFICATION: CI stayed red .*only the parser").test(w.desc("c1")))
    }

    @Test("N flow.test.mjs decider RERUN reruns failed jobs; red again parks the card in Backlog")
    func deciderRerun() async throws {
        var w = try FlowWorld([pilot("c1")], config: flowConfig(decider: true))
        await toRedCI(&w)
        w.reply(try #require(w.record("c1")?.decision?.thread), "DECISION: RERUN: timeout on the runner"); await w.tick()
        #expect(w.gh.calls.filter { $0.hasPrefix("rerunFailed ") } == ["rerunFailed \(pilotPR)"])
        #expect(w.record("c1")?.phase == .ci)
        await w.tick()
        #expect(w.list("c1") == .backlog)
    }

    // MARK: Rules of this card

    @Test("PASS counts only for its head")
    func passCountsOnlyForItsHead() async throws {
        var w = try FlowWorld([pilot("c1")])
        await toVerifying(&w)
        #expect(w.record("c1")?.verifiedHead == "aaaaaaa111")
        // A push lands while the verifier reads commit A: its PASS is for A, not for the new head B.
        w.gh.info.headSha = "bbbbbbb222"
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.phase == .ci)
        await w.tick()
        #expect(w.record("c1")?.verifiedHead == "bbbbbbb222")
        let second = try #require(w.record("c1")?.verifier)
        #expect(second != "T2")
        #expect(w.t3.starts.last?.prompt.contains("at head bbbbbbb222") == true)
        w.reply(second, "VERDICT: PASS"); await w.tick()
        #expect(w.merges == ["merge \(pilotPR) | bbbbbbb222 | squash"], "merged only at the head its own PASS covered")
        #expect(w.list("c1") == .done)
    }

    @Test func aPassOnAnOldHeadNeverMergesOnGreenEither() async throws {
        var w = try FlowWorld([BoardCard(id: "l1", list: .ready, title: "[Lane] deals — X", desc: "Type: build\nRepo: org2/deals · Path: src\n## Goal\nx")])
        w.gh.allChecks = [PRCheck(name: "gate", bucket: "pass")]
        await w.tick(); w.reply("T1", "RESULT: PR https://github.com/org2/deals/pull/3"); await w.tick(); await w.tick()
        w.gh.info.headSha = "eeeeeee555"
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.merges.isEmpty)
        await w.tick()
        w.reply(try #require(w.record("l1")?.verifier), "VERDICT: PASS"); await w.tick()
        #expect(w.merges == ["merge https://github.com/org2/deals/pull/3 | eeeeeee555 | merge"])
    }

    @Test func aPRIntoAFeatureBranchMergesOnceReviewedAndGreen() async throws {
        var w = try FlowWorld([pilot("c1", extra: "\nBase: feature/x")], config: nonAuto())
        w.gh.info.baseRef = "feature/x"
        await toVerifying(&w)
        w.reply("T2", "VERDICT: PASS"); await w.tick()
        #expect(w.merges == ["merge \(pilotPR) | aaaaaaa111 | merge"])
        #expect(w.comments("c1").contains("Dispatcher | Verifier PASS. Merged \(pilotPR) into feature/x at aaaaaaa (merge commit)."))
    }

    // MARK: Provider switch

    private func fallbackConfig() -> DispatcherConfig {
        var c = flowConfig()
        c.fallback = DispatcherFallbackConfig(waitMinutes: 15, builder: [T3Pick(provider: "antigravity", model: "ag-x")],
                                              verifier: [T3Pick(provider: "antigravity", model: "ag-x")])
        return c
    }

    @Test func aBuilderOutOfUsageGoesOnInTheSameThreadOnAnotherProvider() async throws {
        var w = try FlowWorld([pilot("c1")], config: fallbackConfig())
        await w.tick()
        w.t3.fake.out("T1", 120, at: w.clock.now)
        await w.tick()
        #expect(w.t3.fake.selections["T1"]?.provider == "antigravity")
        #expect(w.sink.acts.contains("switch c1 claudeAgent -> antigravity"))
        #expect(w.sends.last?.thread == "T1")
        #expect(w.sends.last?.text.contains("claudeAgent ran out of usage, so you take over") == true)
        #expect(w.comments("c1").last == "Dispatcher | The builder's provider ran out (claudeAgent). It goes on in the same thread on antigravity (ag-x).")
        #expect(w.record("c1")?.authors == ["claudeAgent", "antigravity"])
        #expect(w.engine.state.depleted["claudeAgent"] == w.clock.now.addingTimeInterval(120 * 60))
        #expect(w.record("c1")?.phase == .building)
    }

    @Test func aBuilderWhoseResetIsSoonWaitsOnItsProvider() async throws {
        var w = try FlowWorld([pilot("c1")], config: fallbackConfig())
        await w.tick()
        w.t3.fake.out("T1", 10, at: w.clock.now)
        await w.tick()
        #expect(!w.t3.fake.calls.contains { $0.hasPrefix("switchModel ") })
        #expect(w.comments("c1").last?.contains("That is soon, so it waits.") == true)
    }

    @Test func aReviewerOutOfUsageRestartsTheReviewOnAProviderThatDidNotWriteTheCode() async throws {
        var w = try FlowWorld([pilot("c1")], config: fallbackConfig())
        await toVerifying(&w)
        #expect(w.t3.starts.last?.pick.provider == "codex")
        w.t3.fake.out("T2", 120, at: w.clock.now)
        await w.tick()
        #expect(w.record("c1")?.phase == .ci)
        #expect(w.t3.fake.calls.contains("settle T2"))
        #expect(w.comments("c1").last == "Dispatcher | The reviewer's provider ran out (codex). A new review starts on antigravity (ag-x).")
        await w.tick()
        #expect(w.record("c1")?.phase == .verifying)
        #expect(w.t3.starts.last?.pick.provider == "antigravity")
    }
}
