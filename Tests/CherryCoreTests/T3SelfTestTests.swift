import Foundation
import Testing
@testable import CherryCore

// CF-380: T3's self-test says which version runs. On a version nobody tested, the engine starts no new thread and tells the
// owner once, not on every tick; running cards go on being read.

/// Collects the engine's notifications.
final class NoteSink: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var notes: [String] { lock.withLock { list } }
    func add(_ s: String) { lock.withLock { list.append(s) } }
}

extension FlowWorld {
    /// The same world, with an engine that sends its notifications to `notes`.
    mutating func notifying(_ notes: NoteSink, config: DispatcherConfig = flowConfig(decider: true)) throws {
        let sink = sink
        engine = try DispatcherEngine(board: board, t3: t3, gh: gh, access: access, config: config, state: store, prompts: DispatcherPromptBook(),
                                      clock: clock, log: { sink.add($0) }, notify: { notes.add($0) })
    }
}

@Suite struct T3SelfTestTests {
    @Test("T8 unknown T3 version stops new starts and notifies once")
    func unknownVersion() async throws {
        let notes = NoteSink()
        // A Ready card, a To Do card with an open question for the groomer, and a card whose PR is green and waits for a verifier.
        var w = try FlowWorld([pilot("c1"), todoCard("t1"), pilot("c2", list: .verifying)])
        try w.notifying(notes)
        var ci = DispatcherCardRecord(shortLink: "c2", business: "Alpha", repo: "acme/pilot", startedAt: flowStart)
        ci.phase = .ci; ci.phaseAt = flowStart; ci.builder = "B0"; ci.pr = pilotPR
        w.engine.state.cards["c2"] = ci
        w.t3.fake.health = .unsupported("9.9.9")
        for _ in 0..<3 { await w.tick(); w.clock.advance(2) }
        #expect(w.t3.starts.isEmpty)
        #expect(notes.notes.count == 1)
        #expect(notes.notes.first?.contains("9.9.9") == true)
        #expect(w.sink.events.filter { ($0.warn ?? "").contains("T3 9.9.9") }.count == 1)
        #expect(w.list("c1") == .ready)
        #expect(w.record("c2")?.phase == .ci)
        // A tested version again: starts resume, and a later refusal is told again.
        w.t3.fake.health = .ok("1.0.0")
        await w.tick()
        #expect(!w.t3.starts.isEmpty)
        #expect(w.engine.state.t3Unsupported == nil)
        w.t3.fake.health = .unsupported("9.9.9")
        await w.tick(); await w.tick()
        #expect(notes.notes.count == 2)
    }

    @Test("T8 an unreachable T3 does not count as an unknown version")
    func unreachable() async throws {
        let notes = NoteSink()
        var w = try FlowWorld([pilot("c1")])
        try w.notifying(notes)
        w.t3.fake.health = .unreachable("connection refused")
        await w.tick()
        #expect(notes.notes.isEmpty)
        #expect(w.t3.starts.count == 1)
    }
}
