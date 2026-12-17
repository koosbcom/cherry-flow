import Foundation
import Testing
@testable import CherryCore

// One test per test of the Node dispatcher's providers.test.mjs. The Node tests drive the whole engine; the engine comes in a
// later card, so each test here checks the provider decision that gives the Node test its result. Invented data.

private let G = T3Pick(provider: "antigravity", model: "g")
private let C = T3Pick(provider: "claudeAgent", model: "c")
private let X = T3Pick(provider: "codex", model: "x", effort: "high")
private let fallback = FallbackSettings(waitMinutes: 15, builder: [C, X], verifier: [C, G], decider: [C, X])
/// The repo builds on antigravity, reviews on codex, decides on antigravity.
private let rc = ProviderRoles(builder: G, verifier: X, decider: G)
/// The shape of the live setting: builders claudeAgent then codex, reviewers apart.
private let live = FallbackSettings(waitMinutes: 15,
    builder: [T3Pick(provider: "claudeAgent", model: "model-c"), T3Pick(provider: "codex", model: "model-x", effort: "high")],
    verifier: [T3Pick(provider: "claudeAgent", model: "model-c"), T3Pick(provider: "antigravity", model: "model-g")],
    decider: [T3Pick(provider: "claudeAgent", model: "model-c"), T3Pick(provider: "codex", model: "model-x", effort: "high")])

private struct World {
    let t3 = FakeT3()
    let clock = FixedClock()
    var p: DispatcherProviders
    init(fb: FallbackSettings? = fallback) { p = DispatcherProviders(fallback: fb, t3: t3, clock: clock) }
    func at(_ minutes: Double) -> Date { clock.now.addingTimeInterval(minutes * 60) }
    /// The builder thread T1 ran on antigravity and stopped: its provider is out for `minutes`.
    func out(_ thread: String, _ minutes: Double?, error: String = "You've hit your usage limit") -> T3Status {
        t3.out(thread, minutes, at: clock.now, error: error)
        return t3.statuses[thread]!
    }
    func out(_ minutes: Double?) -> T3Status { out("T1", minutes) }
}

@Suite struct DispatcherProvidersTests {
    @Test("N providers.test.mjs a builder that runs out goes on in the same thread with the next provider") func builderMoves() async throws {
        var w = World(); w.t3.selections["T1"] = G
        var memory: LimitMemory?
        let hit = try #require(await w.p.ranOut("T1", w.out(240), memory: &memory))
        #expect(hit == ProviderHit(until: w.at(240), back: false)); #expect(!w.p.soon(hit.until))
        w.p.mark("antigravity", until: hit.until)
        var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        let next = try await w.p.nextBuilder(&card, rc, current: "antigravity")
        #expect(next == C) // same thread: the providers never start one
        #expect(w.t3.calls == ["limits"])
    }

    @Test("N providers.test.mjs a reset within 15 minutes is waited for, and said once") func shortResetWaits() async {
        let w = World(); var memory: LimitMemory?
        let st = w.out(14)
        let hit = await w.p.ranOut("T1", st, memory: &memory)
        #expect(hit.map { w.p.soon($0.until) } == true)
        w.clock.advance(2)
        #expect(await w.p.ranOut("T1", st, memory: &memory)?.until == hit?.until)
    }

    @Test("N providers.test.mjs new tasks skip a provider that is out, and come back to it after the reset") func newTasksSkip() async {
        var w = World(); var memory: LimitMemory?
        let hit = await w.p.ranOut("T1", w.out(60), memory: &memory)!
        w.p.mark("antigravity", until: hit.until)
        #expect(w.p.depleted["antigravity"]! > w.at(30))
        var w2 = World(); w2.p.depleted = ["antigravity": w2.at(60)]
        #expect(w2.p.pick(.builder, rc) == C)
        var w3 = World(); w3.p.depleted = ["antigravity": w3.at(-60)]
        #expect(w3.p.pick(.builder, rc) == G)
    }

    @Test("N providers.test.mjs nothing starts while every builder provider is out") func allOut() {
        var w = World(); let t = w.at(120)
        w.p.depleted = ["antigravity": t, "claudeAgent": t, "codex": t]
        #expect(w.p.pick(.builder, rc) == nil)
        w.clock.advance(130)
        #expect(w.p.pick(.builder, rc) == G)
    }

    @Test("N providers.test.mjs a reviewer that runs out is replaced by a fresh one from a provider that did not build") func reviewerReplaced() async throws {
        var w = World(); var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        #expect(try await w.p.reviewer(&card, rc) == X)
        var memory: LimitMemory?
        let hit = await w.p.ranOut("T2", w.out("T2", 240), memory: &memory)!
        w.p.mark("codex", until: hit.until)
        #expect(try await w.p.reviewer(&card, rc) == C)
    }

    @Test("N providers.test.mjs nobody reviews code it wrote: after a builder switch both providers are excluded") func nobodyReviewsOwnCode() async throws {
        var w = World(); var card = ProviderCard(builder: "T1", authors: ["antigravity", "claudeAgent"])
        #expect(try await w.p.reviewer(&card, rc) == X)
        w.p.mark("codex", until: w.at(240))
        #expect(try await w.p.reviewer(&card, rc) == nil) // waits for the reset
        var w2 = World(); var card2 = ProviderCard(builder: "T1", authors: ["antigravity"])
        w2.p.mark("antigravity", until: w2.at(240)); w2.p.depleted["claudeAgent"] = w2.at(60)
        let next = try await w2.p.nextBuilder(&card2, rc, current: "antigravity")
        #expect(next?.provider == "codex")
        w2.clock.advance(120); card2.authors = ["antigravity", "codex"]
        #expect(try await w2.p.reviewer(&card2, rc)?.provider == "claudeAgent") // not codex, although it is the repo's reviewer
    }

    @Test("N providers.test.mjs a builder never moves to the last provider that could review it") func keepsAReviewer() async throws {
        var w = World(); var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        w.p.mark("antigravity", until: w.at(240))
        #expect(try await w.p.nextBuilder(&card, rc, current: "antigravity") == C)
        card.authors = ["antigravity", "claudeAgent"]; w.clock.advance(5); w.p.mark("claudeAgent", until: w.at(240))
        #expect(try await w.p.nextBuilder(&card, rc, current: "claudeAgent") == nil)
    }

    @Test("N providers.test.mjs a card from before this change learns its builder from T3") func learnsBuilder() async throws {
        var w = World(); w.t3.selections["T1"] = T3Pick(provider: "claudeAgent", model: "old")
        var card = ProviderCard(builder: "T1", authors: nil)
        w.p.mark("codex", until: w.at(240))
        #expect(try await w.p.reviewer(&card, rc)?.provider == "antigravity") // claudeAgent built it
        #expect(w.t3.calls.contains("models T1")); #expect(card.authors == ["claudeAgent"])
    }

    @Test("N providers.test.mjs a message that did not get through after the switch is sent again, without another switch") func resendAfterSwitch() async throws {
        // The resend itself is the engine's (its card keeps: one switch, one message sent after the retry). Here: a failed message
        // blames nobody, so the next look still picks the same provider and nothing new is out.
        var w = World(); var memory: LimitMemory?
        let st = w.out(240)
        let hit = await w.p.ranOut("T1", st, memory: &memory)!
        w.p.mark("antigravity", until: hit.until)
        var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        #expect(try await w.p.nextBuilder(&card, rc, current: "antigravity") == C)
        #expect(await w.p.ranOut("T1", st, memory: &memory) == hit)
        #expect(try await w.p.nextBuilder(&card, rc, current: "antigravity") == C)
        #expect(w.p.depleted == ["antigravity": hit.until]); #expect(!w.p.isOut("claudeAgent"))
    }

    @Test("N providers.test.mjs a switch that worked although T3 did not say so is not done twice, and does not blame the new provider") func lostSwitch() async throws {
        // After a lost switch T3 runs the thread on claudeAgent. The engine's card keeps: one switch, authors [antigravity, claudeAgent].
        // Here: asked who wrote the code, the providers read the new provider from T3, and nothing marks it as out.
        var w = World(); w.t3.selections["T1"] = C
        w.p.mark("antigravity", until: w.at(240))
        var card = ProviderCard(builder: "T1", authors: nil)
        #expect(try await w.p.authors(&card) == ["claudeAgent"])
        #expect(card.authors == ["claudeAgent"]); #expect(w.t3.calls == ["models T1"])
        #expect(w.p.depleted["claudeAgent"] == nil)
    }

    @Test("N providers.test.mjs a switch that keeps failing ends in waiting, not in a question to the owner") func switchKeepsFailing() async throws {
        // Eight ticks: each one sees the same run-out and gets the same answer, never nil (which would make it a question).
        // The engine's card keeps: the card stays in Building and the "could not" comment is said once.
        var w = World(); var memory: LimitMemory?
        let st = w.out(240)
        var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        var firstUntil: Date?
        for _ in 0..<8 {
            w.clock.advance(2)
            let hit = try #require(await w.p.ranOut("T1", st, memory: &memory))
            if firstUntil == nil { firstUntil = hit.until }
            #expect(hit.until == firstUntil); #expect(!hit.back); #expect(!w.p.soon(hit.until))
            w.p.mark("antigravity", until: hit.until)
            #expect(try await w.p.nextBuilder(&card, rc, current: "antigravity") == C)
        }
        #expect(Set(w.p.depleted.keys) == ["antigravity"])
    }

    @Test("N providers.test.mjs other errors that mention a limit do not mark a provider as out") func otherLimits() async {
        let w = World(); var memory: LimitMemory?
        #expect(await w.p.ranOut("T1", .failed("context window limit exceeded"), memory: &memory) == nil)
        #expect(w.p.depleted.isEmpty)
    }

    @Test("N providers.test.mjs without the T3 list, a clear message is enough, and an unknown reset counts as an hour") func noList() async throws {
        let w = World(); w.t3.limitsBroken = true; var memory: LimitMemory?
        let hit = try #require(await w.p.ranOut("T1", .failed("Quota exceeded for this model"), memory: &memory))
        let left = hit.until.timeIntervalSince(noon)
        #expect(left > 55 * 60 && left < 70 * 60)
        #expect(memory?.thread == "T1")
    }

    @Test("N providers.test.mjs a decider that runs out is restarted elsewhere with the same question and findings") func deciderMoves() async {
        var w = World(); var memory: LimitMemory?
        #expect(w.p.pick(.decider, rc) == G)
        let hit = await w.p.ranOut("T3", w.out("T3", 240), memory: &memory)!
        #expect(!hit.back); w.p.mark("antigravity", until: hit.until)
        #expect(w.p.pick(.decider, rc) == C)
    }

    @Test("N providers.test.mjs a groomer that runs out is restarted elsewhere instead of an hour later") func groomerMoves() async {
        var w = World(); var memory: LimitMemory?
        #expect(w.p.pick(.decider, rc)?.provider == "antigravity")
        let hit = await w.p.ranOut("T1", w.out(240), memory: &memory)!
        w.p.mark("antigravity", until: hit.until)
        #expect(w.p.pick(.decider, rc)?.provider == "claudeAgent")
    }

    @Test("N providers.test.mjs without the setting nothing changes") func noSetting() async throws {
        let w = World(fb: nil); var memory: LimitMemory?
        #expect(!w.p.on)
        #expect(await w.p.ranOut("T1", w.out(240), memory: &memory) == nil)
        var card = ProviderCard(builder: "T1")
        #expect(try await w.p.reviewer(&card, rc) == X); #expect(w.p.depleted.isEmpty)
        #expect(DispatcherCore.isLimit(w.t3.statuses["T1"])) // the engine says T3 resumes it after reset
    }

    @Test("N providers.test.mjs after a short wait the builder goes on where it was, if T3 did not resume it") func shortWaitResumes() async {
        let w = World(); var memory: LimitMemory?
        let st = w.out(10)
        let first = await w.p.ranOut("T1", st, memory: &memory)!
        #expect(w.p.soon(first.until)); #expect(!first.back)
        w.clock.advance(10)
        #expect(await w.p.ranOut("T1", st, memory: &memory)?.back == false) // the reset is now
        w.clock.advance(2)
        #expect(await w.p.ranOut("T1", st, memory: &memory)?.back == true)
    }

    @Test("N providers.test.mjs a reset nobody knows is tried again after an hour when there was nowhere to go") func unknownReset() async throws {
        var w = World(); let late = w.at(480); w.p.depleted = ["claudeAgent": late, "codex": late]
        var memory: LimitMemory?
        let st = w.out(nil)
        let hit = await w.p.ranOut("T1", st, memory: &memory)!
        #expect(hit.until == w.at(60)); #expect(!hit.back)
        w.p.mark("antigravity", until: hit.until)
        var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        #expect(try await w.p.nextBuilder(&card, rc, current: "antigravity") == nil)
        w.clock.advance(30)
        #expect(await w.p.ranOut("T1", st, memory: &memory)?.until == hit.until)
        w.clock.advance(32)
        #expect(await w.p.ranOut("T1", st, memory: &memory)?.back == true)
    }

    @Test("N providers.test.mjs a reviewer that waited for its own provider starts again after the reset") func reviewerWaits() async throws {
        var w = World(); var memory: LimitMemory?
        let hit = await w.p.ranOut("T2", w.out("T2", 10), memory: &memory)!
        #expect(w.p.soon(hit.until)); w.p.mark("codex", until: hit.until)
        w.clock.advance(10)
        var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        #expect(try await w.p.reviewer(&card, rc) == X)
    }

    @Test("N providers.test.mjs a waiting builder moves as soon as another provider is back") func movesWhenBack() async throws {
        var w = World(); w.p.depleted = ["claudeAgent": w.at(30), "codex": w.at(480)]
        var memory: LimitMemory?
        let hit = await w.p.ranOut("T1", w.out(600), memory: &memory)!
        w.p.mark("antigravity", until: hit.until)
        var card = ProviderCard(builder: "T1", authors: ["antigravity"])
        #expect(try await w.p.nextBuilder(&card, rc, current: "antigravity") == nil)
        w.clock.advance(30)
        #expect(try await w.p.nextBuilder(&card, rc, current: "antigravity")?.provider == "claudeAgent")
    }

    @Test("N providers.test.mjs the live setting keeps reviewers apart and names complete choices") func liveSetting() {
        for role in ProviderRole.allCases {
            for c in live[role] { #expect(!c.provider.isEmpty && !c.model.isEmpty, "\(role)"); #expect(DispatcherProviders.providers.contains(c.provider)) }
        }
        #expect(live.builder.map(\.provider) == ["claudeAgent", "codex"])
        #expect(live.waitMinutes == 15)
    }

    @Test("N providers.test.mjs the t3ctl calls") func t3Calls() async throws {
        // The port declares both calls (the adapter's own test comes with the adapter card); the providers read limits through it.
        let limits: (any T3Threads) async throws -> [T3Limit] = { try await $0.limits() }
        let switchTo: (any T3Threads, String, T3Pick) async throws -> Void = { try await $0.switchModel($1, to: $2) }
        _ = (limits, switchTo)
        let w = World(); var memory: LimitMemory?
        _ = await w.p.ranOut("T1", .failed("You've hit your usage limit"), memory: &memory)
        #expect(w.t3.calls == ["limits"])
    }
}

@Suite struct DispatcherFakesTests {
    @Test("the fakes record every call with its arguments, failed ones too") func fakesRecord() async throws {
        let clock = FixedClock(minutesAgo: 30)
        #expect(clock.now == ago(30))
        let board = FakeBoard(clock: clock, cards: [BoardCard(id: "CF-1", shortId: "aB3dE5fG", list: .toDo, title: "[Alpha] X")])
        try await board.move("aB3dE5fG", to: .ready); try await board.comment("CF-1", "hi")
        #expect(try await board.card("aB3dE5fG")?.list == .ready)
        #expect(try await board.comments("aB3dE5fG") == [CardComment(date: ago(30), text: "hi")])
        _ = try await board.createCard(title: "New", desc: "Repo: a/b", list: .toDo)
        #expect(board.calls == ["move aB3dE5fG | Ready", "comment CF-1 | hi", "card aB3dE5fG", "comments aB3dE5fG", "createCard New | Repo: a/b | To Do | -> CF-901"])
        let gh = FakeGitHub(); try await gh.merge("u", head: "abc", method: .merge); _ = try await gh.checks("u", requiredOnly: false)
        #expect(gh.calls == ["merge u | abc | merge", "checks u | all"])
        let access = FakeAccess(); access.missing = [.aws("p")]
        #expect(await access.has(.aws("p")) == false); #expect(await access.has(.keychain("k", account: nil)))
        #expect(access.calls == ["has aws | p", "has keychain | k | nil"])
        let store = FakeStateStore(); try store.save(Data("x".utf8)); #expect(try store.load() == Data("x".utf8))
        let t3 = FakeT3(); t3.failSend = 1; t3.failSwitch = 1
        let id = try await t3.start(T3Start(project: "p", title: "build CF-1", prompt: "go", pick: X, worktree: "main"))
        await #expect(throws: FakeError.self) { try await t3.send(id, "first") }
        await #expect(throws: FakeError.self) { try await t3.switchModel(id, to: C) }
        #expect(t3.calls == ["start p | build CF-1 | go | codex/x/high | main | -> T1", "send T1 | first | failed", "switchModel T1 | claudeAgent/c/nil | failed"])
        #expect(await t3.selfTest() == .ok("0.0.0-test"))
        #expect(DispatcherMode(rawValue: "shadow") == .shadow)
    }

    @Test("concurrent calls are all recorded") func concurrent() async throws {
        let t3 = FakeT3()
        try await withThrowingTaskGroup(of: Void.self) { g in
            for i in 0..<1000 { g.addTask { _ = try await t3.status("T\(i)") } }
            try await g.waitForAll()
        }
        #expect(t3.calls.count == 1000)
    }
}
