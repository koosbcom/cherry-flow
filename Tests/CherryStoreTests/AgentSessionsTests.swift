import Foundation
import Synchronization
import Testing
import CherryCore
@testable import CherryStore

private let sessionNoon = Date(timeIntervalSince1970: 1_796_731_200)

private final class SessionClock: Sendable {
    private let time = Mutex(sessionNoon)

    func now() -> Date { time.withLock { $0 } }

    func advance(_ minutes: Double) {
        time.withLock { $0 += minutes * 60 }
    }

    func sleep(until deadline: Date) async throws {
        while now() < deadline { try await Task.sleep(for: .milliseconds(2)) }
    }
}

private actor SessionDriverFake: AgentDriver {
    private var stream = AsyncStream<AgentEvent>.makeStream()
    private(set) var prompts: [String] = []
    private(set) var resumed: [String] = []
    private(set) var sent: [String] = []
    private(set) var answers: [String: String] = [:]
    private(set) var interrupts = 0
    /// Whether the events were still being read when the interrupt came; the real drivers close once nobody reads them.
    private(set) var readAtInterrupt = false
    private let abandoned = Mutex(false)

    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) -> AsyncStream<AgentEvent> {
        stream = AsyncStream.makeStream()
        stream.continuation.onTermination = { [weak self] _ in self?.abandoned.withLock { $0 = true } }
        prompts.append(prompt)
        return stream.stream
    }

    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) -> AsyncStream<AgentEvent> {
        stream = AsyncStream.makeStream()
        resumed.append(sessionID)
        return stream.stream
    }

    func send(_ text: String) { sent.append(text) }
    func answer(requestId: String, text: String) { answers[requestId] = text }

    func interrupt() {
        interrupts += 1
        readAtInterrupt = !abandoned.withLock { $0 }
        stream.continuation.finish()
    }

    func emit(_ event: AgentEvent) { stream.continuation.yield(event) }
}

@Suite struct AgentSessionsTests {
    private let claude = SessionDriverFake()
    private let codex = SessionDriverFake()
    private let antigravity = SessionDriverFake()
    private let clock = SessionClock()

    private func sessions(path: String = ":memory:") throws -> AgentSessions {
        let drivers = [AgentProvider.claudeAgent: claude, .codex: codex, .antigravity: antigravity]
        return try AgentSessions(
            databasePath: path, driver: { drivers[$0] ?? SessionDriverFake() }, now: clock.now, sleepUntil: clock.sleep
        )
    }

    private func start(_ sessions: AgentSessions, card: String = "CF-1", provider: AgentProvider = .claudeAgent) async throws -> String {
        try await sessions.start(card: card, role: "builder", title: "Garden task", provider: provider, model: "garden-model",
                                 effort: .medium, cwd: URL(fileURLWithPath: "/tmp"), access: .readOnly, prompt: "Plan the garden.")
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while try await !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await condition())
    }

    private func withDatabase(_ body: (String) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory.appendingPathComponent("cards.sqlite").path)
    }

    @Test("GET sessions without a card lists unsettled sessions with their last event time")
    func activityList() async throws {
        let supervisor = try sessions()
        let settled = try await start(supervisor, card: "garden-a")
        try await supervisor.settle(settled)
        let idle = try await start(supervisor, card: "garden-b")
        clock.advance(2)
        await claude.emit(.text("The seedlings are watered."))
        try await eventually { try await supervisor.last(idle)?.type == "text" }
        let lastEvent = clock.now()
        clock.advance(3)
        try await supervisor.stop(idle)
        let running = try await start(supervisor, card: "garden-c")

        let router = Router(store: try Store(path: ":memory:"), dispatcher: { nil }, sessions: supervisor)
        let reply = router.handle(HTTPRequest(method: "GET", path: "/agent/sessions"))
        #expect(reply.status == 200)
        let rows = try JSONDecoder().decode([NativeSessionActivity].self, from: reply.body)
        #expect(rows.map(\.id) == [idle, running])
        #expect(rows.map(\.state) == ["idle", "running"])
        #expect(rows.map { isoDate($0.lastEventAt) } == [lastEvent, clock.now()])
        try await supervisor.settle(running)
    }

    @Test("S3 starts, waits for an answer and interrupts to stop")
    func conversation() async throws {
        let supervisor = try sessions()
        let id = try await start(supervisor)
        #expect(id.hasPrefix("cf-"))
        #expect(try await supervisor.status(id).state == "running")
        await claude.emit(.question(id: "choice", text: "Plant thyme?", options: ["Yes", "No"]))
        try await eventually { try await supervisor.status(id).state == "waiting" }
        #expect(try await supervisor.status(id).pendingRequests == 1)
        let pending = try await supervisor.pending(id)
        #expect(pending.first?.requestId == "choice")
        #expect(pending.first?.questions.first?.question == "Plant thyme?")
        try await supervisor.answer(id, requestId: "choice", text: "Yes")
        #expect(await claude.answers == ["choice": "Yes"])
        #expect(try await supervisor.status(id).state == "running")
        #expect(try await supervisor.pending(id).isEmpty)
        try await supervisor.send(id, text: "Use the sunny bed.")
        #expect(await claude.sent == ["Use the sunny bed."])
        try await supervisor.stop(id)
        #expect(await claude.interrupts == 1)
        #expect(try await supervisor.status(id).state == "idle")
    }

    @Test("after a restart a helper stuck on its own question takes the next message as a new turn")
    func restoredHelperQuestion() async throws {
        try await withDatabase { path in
            let first = try sessions(path: path)
            let id = try await start(first)
            await claude.emit(.sessionID("garden-provider-id"))
            await claude.emit(.question(id: "choice", text: "Which bed?", options: []))
            try await eventually { try await first.status(id).state == "waiting" }

            let restarted = try sessions(path: path)
            try await restarted.send(id, text: "Use the shape I asked for.")
            #expect(await claude.resumed == ["garden-provider-id"])
            #expect(await claude.sent == ["Use the shape I asked for."])
            #expect(await claude.answers.isEmpty)
            #expect(try await restarted.pending(id).isEmpty)
            #expect(try await restarted.status(id).state == "running")
        }
    }

    @Test("Stop interrupts the agent before it lets go of its events")
    func stopInterruptsFirst() async throws {
        let supervisor = try sessions()
        let id = try await start(supervisor)
        await claude.emit(.text("Digging."))
        try await eventually { try await supervisor.last(id)?.type == "text" }
        try await supervisor.stop(id)
        #expect(await claude.readAtInterrupt)
    }

    @Test("S4 resets at the provider deadline and resumes with the original id")
    func knownQuota() async throws {
        let supervisor = try sessions()
        let id = try await start(supervisor)
        let reset = sessionNoon + 20 * 60
        await claude.emit(.sessionID("garden-provider-id"))
        await claude.emit(.quota(resetsAt: reset))
        await claude.emit(.turnEnded(isError: true, text: "Turn ended."))
        try await eventually { try await supervisor.events(id, since: 0).last?.type == "turnEnded" }
        let status = try await supervisor.status(id)
        #expect(status.state == "error")
        let limit = try #require(await supervisor.limits().first)
        #expect(status.lastError == "usage limit reached, resumes at \(limit.resetAt)")
        #expect(limit.id == id)
        #expect(limit.provider == AgentProvider.claudeAgent.rawValue)
        #expect(await supervisor.depletedUntil[limit.provider] == reset)
        clock.advance(19)
        #expect(await claude.resumed.isEmpty)
        clock.advance(2)
        try await eventually { await claude.sent == ["Continue where you stopped."] }
        #expect(await claude.resumed == ["garden-provider-id"])
        #expect(await claude.prompts.count == 1)
        #expect(try await supervisor.status(id).state == "running")
        #expect(try await supervisor.limits().isEmpty)
    }

    @Test("S4 retries unknown quota after 15, 30, 60 and then 120 minutes")
    func unknownQuota() async throws {
        let supervisor = try sessions()
        let id = try await start(supervisor)
        await claude.emit(.sessionID("garden-provider-id"))
        for (index, minutes) in [15.0, 30, 60, 120, 120].enumerated() {
            await claude.emit(.quota(resetsAt: nil))
            try await eventually { try await supervisor.status(id).state == "error" }
            let limit = try #require(await supervisor.limits().first)
            #expect(ISO8601DateFormatter().date(from: limit.resetAt) == clock.now() + minutes * 60)
            clock.advance(minutes + 1)
            try await eventually { await claude.sent.count == index + 1 }
        }
    }

    @Test("Events survive reopening SQLite and the cursor returns only newer events")
    func persistedEvents() async throws {
        try await withDatabase { path in
            let id: String
            let cursor: Int64
            do {
                _ = try Store(path: path)
                let supervisor = try sessions(path: path)
                id = try await start(supervisor)
                await claude.emit(.text("First leaf."))
                try await eventually { try await supervisor.last(id)?.text == "First leaf." }
                cursor = try #require(await supervisor.last(id)).seq
                await claude.emit(.text("Second leaf."))
                try await eventually { try await supervisor.last(id)?.text == "Second leaf." }
                try await supervisor.stop(id)
            }
            let store = try Store(path: path)
            let reopened = try sessions(path: path)
            #expect(try await reopened.sessions(card: "CF-1").map(\.id) == [id])
            let events = try await reopened.events(id, since: cursor)
            #expect(events.map(\.text) == ["Second leaf."])
            #expect(events.first?.seq == cursor + 1)
            withExtendedLifetime(store) {}
        }
    }

    @Test("Startup sets running sessions with a provider id to work again and marks the rest as errors")
    func recoverRunning() async throws {
        try await withDatabase { path in
            let active: String
            let missing: String
            do {
                let supervisor = try sessions(path: path)
                active = try await start(supervisor)
                missing = try await start(supervisor, provider: .codex)
                await claude.emit(.sessionID("garden-provider-id"))
                try await eventually { try await supervisor.last(active)?.type == "sessionID" }
            }
            let reopened = try sessions(path: path)
            try await reopened.recover()
            #expect(await claude.resumed == ["garden-provider-id"])
            // The turn ended with the old process, so only a new message sets the agent to work again.
            #expect(await claude.sent == ["Continue where you stopped."])
            #expect(await codex.resumed.isEmpty)
            #expect(await codex.sent.isEmpty)
            #expect(try await reopened.status(active).state == "running")
            #expect(try await reopened.status(missing).state == "error")
            #expect(try await reopened.status(missing).lastError == "agent restarted")
        }
    }

    @Test("S4 startup restores a persisted quota deadline and retry backoff")
    func recoverPaused() async throws {
        try await withDatabase { path in
            let id: String
            do {
                let supervisor = try sessions(path: path)
                id = try await start(supervisor)
                await claude.emit(.sessionID("garden-provider-id"))
                await claude.emit(.quota(resetsAt: nil))
                try await eventually { try await supervisor.limits().count == 1 }
            }
            let reopened = try sessions(path: path)
            try await reopened.recover()
            #expect(await reopened.depletedUntil[AgentProvider.claudeAgent.rawValue] == sessionNoon + 15 * 60)
            clock.advance(16)
            try await eventually { await claude.sent == ["Continue where you stopped."] }
            #expect(await claude.resumed == ["garden-provider-id"])
            await claude.emit(.quota(resetsAt: nil))
            try await eventually { try await reopened.limits().count == 1 }
            let limit = try #require(await reopened.limits().first)
            #expect(limit.id == id)
            #expect(ISO8601DateFormatter().date(from: limit.resetAt) == clock.now() + 30 * 60)
        }
    }

    @Test("S4 quota before the first provider id retries with the original prompt in the conversation history")
    func quotaBeforeProviderID() async throws {
        let supervisor = try sessions()
        let id = try await start(supervisor)
        await claude.emit(.quota(resetsAt: nil))
        try await eventually { try await supervisor.status(id).state == "error" }
        clock.advance(16)
        try await eventually { await claude.prompts.count == 2 }
        let prompt = try #require(await claude.prompts.last)
        #expect(prompt.hasPrefix("Continue where you stopped."))
        #expect(prompt.contains("Plan the garden."))
        #expect(try await supervisor.status(id).state == "running")
        #expect(try await supervisor.sessions(card: "CF-1").map(\.id) == [id])
    }

    @Test("Switching provider preserves the Cherry Flow id and includes recent messages")
    func handoff() async throws {
        let supervisor = try sessions()
        let id = try await start(supervisor)
        await claude.emit(.sessionID("old-provider-id"))
        await claude.emit(.text("Thyme is planted."))
        try await eventually { try await supervisor.last(id)?.text == "Thyme is planted." }
        try await supervisor.switchProvider(id, provider: .codex, model: "next-model", effort: .high)
        let prompt = try #require(await codex.prompts.first)
        #expect(prompt.contains("Plan the garden."))
        #expect(prompt.contains("Thyme is planted."))
        #expect(await codex.resumed.isEmpty)
        #expect(await claude.interrupts == 1)
        #expect(try await supervisor.sessions(card: "CF-1").map(\.id) == [id])
        #expect(try await supervisor.status(id).model == "next-model")
    }

    @Test("Cleanup removes only conversations settled at least 30 days ago")
    func retention() async throws {
        let supervisor = try sessions()
        let settled = try await start(supervisor)
        await claude.emit(.text("Old conversation."))
        try await eventually { try await supervisor.last(settled)?.text == "Old conversation." }
        try await supervisor.settle(settled)
        let waiting = try await start(supervisor, provider: .codex)
        await codex.emit(.question(id: "bed", text: "Which bed?", options: []))
        try await eventually { try await supervisor.status(waiting).state == "waiting" }
        let running = try await start(supervisor, provider: .antigravity)
        let paused = try await start(supervisor)
        await claude.emit(.quota(resetsAt: sessionNoon + 60 * 24 * 60 * 60))
        try await eventually { try await supervisor.status(paused).state == "error" }
        clock.advance(29 * 24 * 60)
        try await supervisor.cleanUp()
        #expect(try await supervisor.last(settled)?.text == "Old conversation.")
        clock.advance(24 * 60)
        try await supervisor.cleanUp()
        #expect(try await supervisor.events(settled, since: 0).isEmpty)
        #expect(try await supervisor.status(settled).settled)
        #expect(try await supervisor.last(waiting)?.text == "Which bed?")
        #expect(try await supervisor.last(running)?.text == "Plan the garden.")
        #expect(try await supervisor.last(paused)?.type == "quota")
    }
}
