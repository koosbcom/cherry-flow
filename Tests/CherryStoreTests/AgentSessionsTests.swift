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

    private var sendFails = false

    func failSends() { sendFails = true }
    func allowSends() { sendFails = false }

    func send(_ text: String) async throws {
        guard sendFails else { return sent.append(text) }
        // The agent still talks while the message fails to go out.
        stream.continuation.yield(.text("Half a row."))
        try await Task.sleep(for: .milliseconds(50))
        throw SessionDriverFakeError.sendFailed
    }
    func answer(requestId: String, text: String) { answers[requestId] = text }

    func interrupt() {
        interrupts += 1
        readAtInterrupt = !abandoned.withLock { $0 }
        stream.continuation.finish()
    }

    func emit(_ event: AgentEvent) { stream.continuation.yield(event) }
    func finish() { stream.continuation.finish() }
}

private enum SessionDriverFakeError: Error { case sendFailed }

/// Fails the next `count` session writes, then lets them through.
private final class WriteFault: Sendable {
    private let left: Mutex<Int>

    init(failing count: Int) { left = Mutex(count) }

    func check() throws {
        let fails = left.withLock { value in
            defer { value = max(0, value - 1) }
            return value > 0
        }
        if fails { throw StoreError.sqlite("database or disk is full") }
    }
}

private final class LogLines: Sendable {
    private let stored = Mutex<[String]>([])

    var lines: [String] { stored.withLock { $0 } }

    func append(_ line: String) { stored.withLock { $0.append(line) } }
}

/// Makes SQLite refuse session updates, the way a full disk does, until `healWrites` drops the trigger.
private func failWrites(_ path: String, on target: String = "UPDATE ON agent_sessions", when condition: String = "1") throws -> DB {
    let db = try DB(path: path)
    try db.exec("""
        CREATE TRIGGER garden_disk_full BEFORE \(target) WHEN \(condition)
        BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END;
        """)
    return db
}

private func healWrites(_ db: DB) throws { try db.exec("DROP TRIGGER garden_disk_full") }

@Suite struct AgentSessionsTests {
    private let claude = SessionDriverFake()
    private let codex = SessionDriverFake()
    private let antigravity = SessionDriverFake()
    private let clock = SessionClock()

    private func sessions(path: String = ":memory:", log: LogLines? = nil) throws -> AgentSessions {
        let drivers = [AgentProvider.claudeAgent: claude, .codex: codex, .antigravity: antigravity]
        return try AgentSessions(
            databasePath: path, driver: { drivers[$0] ?? SessionDriverFake() }, now: clock.now, sleepUntil: clock.sleep,
            log: { log?.append($0) }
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

    /// Moves the fake clock a minute at a time, so a retry scheduled after the check still comes due.
    private func advanceUntil(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while try await !condition(), ContinuousClock.now < deadline {
            clock.advance(1)
            try await Task.sleep(for: .milliseconds(5))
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

    @Test("CF-645 a message sent again with its delivery ID is delivered once, also after a restart")
    func deliveryOnce() async throws {
        try await withDatabase { path in
            let first = try sessions(path: path)
            let id = try await start(first)
            let other = try await start(first)
            try await first.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            // The reply was lost: the dispatcher sends again with the same ID, and nothing more reaches the agent.
            try await first.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(await claude.sent == ["Use the sunny bed."])
            let users = try await first.events(id, since: 0).filter { $0.type == "user" }
            #expect(users.filter { $0.json.contains(#""delivery":"op-CF-9-1""#) }.count == 1)

            // A restarted CherryAgent reads the ID from the saved event.
            let restarted = try sessions(path: path)
            let userTexts = { (session: String) in
                try await restarted.events(session, since: 0).filter { $0.type == "user" }.compactMap(\.text)
            }
            let before = try await userTexts(id)
            try await restarted.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(try await userTexts(id) == before)
            #expect(await claude.sent == ["Use the sunny bed."])
            // Another ID, no ID, or another session with the same ID are sent as today.
            try await restarted.send(id, text: "Water the beds.", delivery: "op-CF-9-2")
            try await restarted.send(id, text: "Water the beds.")
            try await restarted.send(other, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(try await userTexts(id) == before + ["Water the beds.", "Water the beds."])
            #expect(try await userTexts(other).last == "Use the sunny bed.")
        }
    }

    @Test("CF-645 F7 a send the provider refused keeps its delivery ID retryable, and the retry delivers once")
    func refusedDeliveryRetries() async throws {
        try await withDatabase { path in
            let supervisor = try sessions(path: path)
            let id = try await start(supervisor)
            await claude.failSends()
            await #expect(throws: SessionDriverFakeError.self) {
                try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            }
            #expect(await claude.sent.isEmpty)
            await claude.allowSends()
            try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(await claude.sent == ["Use the sunny bed."], "the retry is delivered")
            // Accepted now, so the same ID again, here or after a restart, sends nothing.
            try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            try await sessions(path: path).send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(await claude.sent == ["Use the sunny bed."])
            let users = try await supervisor.events(id, since: 0).filter { $0.type == "user" && $0.json.contains(#""delivery":"op-CF-9-1""#) }
            #expect(users.filter { !$0.json.contains("deliveryPending") }.count == 1, "only the accepted send counts as delivered")
        }
    }

    @Test("CF-645 F7 a refused send stays retryable when the database fails during the refusal, and after a restart")
    func refusedDeliveryWithFailingDatabase() async throws {
        try await withDatabase { path in
            let supervisor = try sessions(path: path)
            let id = try await start(supervisor)
            await claude.emit(.sessionID("garden-provider-id"))
            await claude.emit(.turnEnded(isError: false, text: "The garden is ready."))
            try await eventually { try await supervisor.status(id).state == "idle" }
            await claude.failSends()
            // No write to the saved events may run while the refusal is handled, the way a full disk refuses them.
            let disk = try failWrites(path, on: "UPDATE ON agent_events")
            await #expect(throws: SessionDriverFakeError.self) {
                try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            }
            try healWrites(disk)
            await claude.allowSends()
            try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(await claude.sent == ["Use the sunny bed."], "the retry after the database recovered is delivered")
            try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(await claude.sent == ["Use the sunny bed."], "and only once")

            await claude.failSends()
            await #expect(throws: SessionDriverFakeError.self) {
                try await supervisor.send(id, text: "Water the herbs.", delivery: "op-CF-9-2")
            }
            await claude.allowSends()
            let restarted = try sessions(path: path)
            try await restarted.send(id, text: "Water the herbs.", delivery: "op-CF-9-2")
            try await restarted.send(id, text: "Water the herbs.", delivery: "op-CF-9-2")
            #expect(await claude.sent == ["Use the sunny bed.", "Water the herbs."], "a refusal before a restart is retried once after it")
        }
    }

    @Test("CF-645 F7 a send the provider accepted is not sent again when the database cannot record the acceptance")
    func acceptedDeliveryWithFailingDatabase() async throws {
        try await withDatabase { path in
            let supervisor = try sessions(path: path)
            let id = try await start(supervisor)
            let disk = try failWrites(path, on: "UPDATE ON agent_events")
            try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            try healWrites(disk)
            try await supervisor.send(id, text: "Use the sunny bed.", delivery: "op-CF-9-1")
            #expect(await claude.sent == ["Use the sunny bed."])
        }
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

    @Test("AC1 a turn end that failed to save is saved once when the database is back")
    func heldTurnEnd() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            let disk = try failWrites(path)
            await claude.emit(.turnEnded(isError: false, text: "The beds are ready."))
            try await eventually { !log.lines.isEmpty }
            #expect(try await supervisor.status(id).state == "running")
            try healWrites(disk)
            try await advanceUntil { try await supervisor.status(id).state == "idle" }
            clock.advance(5)
            try await Task.sleep(for: .milliseconds(20))
            let replies = try await supervisor.events(id, since: 0).filter { $0.type == "turnEnded" }
            #expect(replies.map(\.text) == ["The beds are ready."])
            #expect(try await supervisor.last(id, assistantOnly: true)?.text == "The beds are ready.")
            #expect(try await supervisor.status(id).lastReplyAt != nil)
        }
    }

    @Test("AC2 an error that failed to save sets the session to error once the database is back")
    func heldError() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            let disk = try failWrites(path)
            await claude.emit(.error("The hose burst."))
            try await eventually { !log.lines.isEmpty }
            try healWrites(disk)
            try await advanceUntil { try await supervisor.status(id).state == "error" }
            #expect(try await supervisor.status(id).lastError == "agent driver failed")
            #expect(try await supervisor.events(id, since: 0).filter { $0.type == "error" }.count == 1)
        }
    }

    @Test("AC2 a stream end that failed to save sets the session to error once the database is back")
    func heldStreamEnd() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            let disk = try failWrites(path)
            await claude.finish()
            try await eventually { !log.lines.isEmpty }
            #expect(try await supervisor.status(id).state == "running")
            try healWrites(disk)
            try await advanceUntil { try await supervisor.status(id).state == "error" }
            #expect(try await supervisor.status(id).lastError == "agent event stream ended")
        }
    }

    @Test("AC3 events held during a failure are saved in their order, once each")
    func heldOrder() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            let disk = try failWrites(path)
            await claude.emit(.text("Digging the first bed."))
            await claude.emit(.tool(name: "shovel", summary: "dig"))
            await claude.emit(.text("Digging the second bed."))
            await claude.emit(.turnEnded(isError: false, text: "Both beds dug."))
            try await eventually { log.lines.count >= 4 }
            // Retries while the disk is still full fail and keep the events.
            clock.advance(10)
            try await Task.sleep(for: .milliseconds(20))
            #expect(try await supervisor.events(id, since: 0).map(\.type) == ["user"])
            try healWrites(disk)
            try await advanceUntil { try await supervisor.status(id).state == "idle" }
            await claude.emit(.text("Resting."))
            try await eventually { try await supervisor.last(id)?.text == "Resting." }
            clock.advance(5)
            try await Task.sleep(for: .milliseconds(20))
            let events = try await supervisor.events(id, since: 0)
            #expect(events.map(\.type) == ["user", "text", "tool", "text", "turnEnded", "text"])
            #expect(events.map(\.text) == ["Plan the garden.", "Digging the first bed.", "dig", "Digging the second bed.",
                                           "Both beds dug.", "Resting."])
        }
    }

    @Test("AC4 a held event does not change a session stopped, settled, switched or reconnected after it",
          arguments: SessionLaterCommand.allCases)
    func heldEventLosesToCommand(_ command: SessionLaterCommand) async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            await claude.emit(.sessionID("garden-provider-id"))
            try await eventually { try await supervisor.last(id)?.type == "sessionID" }
            // Only writes that set an error fail, so the later command itself is saved.
            let disk = try failWrites(path, when: "NEW.state = 'error'")
            if command == .reconnect {
                await claude.finish()
            } else {
                await claude.emit(.error("The hose burst."))
            }
            try await eventually { !log.lines.isEmpty }
            switch command {
            case .stop: try await supervisor.stop(id)
            case .settle: try await supervisor.settle(id)
            case .switchProvider: try await supervisor.switchProvider(id, provider: .codex, model: "next-model", effort: .high)
            case .reconnect: try await supervisor.send(id, text: "Water the beds.")
            }
            let before = try await supervisor.status(id)
            try healWrites(disk)
            clock.advance(5)
            try await Task.sleep(for: .milliseconds(50))
            let after = try await supervisor.status(id)
            #expect(after == before)
            #expect(after.state == (command == .switchProvider || command == .reconnect ? "running" : "idle"))
            #expect(try await supervisor.events(id, since: 0).allSatisfy { $0.type != "error" })
            if command == .reconnect { #expect(await claude.resumed == ["garden-provider-id"]) }
        }
    }

    @Test("AC5 a long quiet session with no failed write stays running")
    func quietSession() async throws {
        let log = LogLines()
        let supervisor = try sessions(log: log)
        let id = try await start(supervisor)
        clock.advance(6 * 60)
        try await Task.sleep(for: .milliseconds(20))
        #expect(try await supervisor.status(id).state == "running")
        #expect(await claude.interrupts == 0)
        #expect(log.lines.isEmpty)
        await claude.emit(.text("Still weeding."))
        try await eventually { try await supervisor.last(id)?.text == "Still weeding." }
        #expect(try await supervisor.status(id).state == "running")
    }

    @Test("AC6 the log names the session and the SQLite error, then the recovery, without the conversation")
    func heldLog() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            let disk = try failWrites(path)
            await claude.emit(.text("Secret seed mix."))
            try await eventually { !log.lines.isEmpty }
            let failure = try #require(log.lines.first)
            #expect(failure.contains(id))
            #expect(failure.contains("database or disk is full"))
            try healWrites(disk)
            try await advanceUntil { log.lines.count >= 2 }
            let recovery = try #require(log.lines.last)
            #expect(recovery.contains(id))
            #expect(recovery.contains("saved"))
            #expect(log.lines.allSatisfy { !$0.contains("Secret seed mix.") && !$0.contains("Plan the garden.") })
        }
    }

    @Test("F1 a message on the same connection waits for held writes instead of dropping them")
    func sendKeepsHeldWrites() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            let disk = try failWrites(path, on: "INSERT ON agent_events", when: "NEW.type = 'turnEnded'")
            await claude.emit(.turnEnded(isError: false, text: "The beds are ready."))
            try await eventually { !log.lines.isEmpty }
            await #expect(throws: StoreError.self) { try await supervisor.send(id, text: "Now the roses.") }
            #expect(await claude.sent.isEmpty)
            try healWrites(disk)
            try await advanceUntil { try await supervisor.status(id).state == "idle" }
            #expect(try await supervisor.events(id, since: 0).filter { $0.type == "turnEnded" }.map(\.text) == ["The beds are ready."])
            try await supervisor.send(id, text: "Now the roses.")
            #expect(await claude.sent == ["Now the roses."])
            #expect(try await supervisor.events(id, since: 0).map(\.type) == ["user", "turnEnded", "user"])
        }
    }

    @Test("F1 an answer on the same connection waits for held writes instead of dropping them")
    func answerKeepsHeldWrites() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            await claude.emit(.question(id: "choice", text: "Plant thyme?", options: ["Yes", "No"]))
            try await eventually { try await supervisor.status(id).state == "waiting" }
            let disk = try failWrites(path, on: "INSERT ON agent_events", when: "NEW.type = 'text'")
            await claude.emit(.text("Checking the soil."))
            try await eventually { !log.lines.isEmpty }
            await #expect(throws: StoreError.self) { try await supervisor.answer(id, requestId: "choice", text: "Yes") }
            #expect(await claude.answers.isEmpty)
            try healWrites(disk)
            try await advanceUntil { try await supervisor.last(id)?.text == "Checking the soil." }
            try await supervisor.answer(id, requestId: "choice", text: "Yes")
            #expect(await claude.answers == ["choice": "Yes"])
            #expect(try await supervisor.events(id, since: 0).map(\.type) == ["user", "question", "text", "answer"])
        }
    }

    @Test("F2 a helper's message answers a question that was held until the message came")
    func sendAnswersHeldQuestion() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            let disk = try failWrites(path)
            await claude.emit(.question(id: "choice", text: "Which bed?", options: []))
            try await eventually { !log.lines.isEmpty }
            try healWrites(disk)
            try await supervisor.send(id, text: "The sunny one.")
            #expect(await claude.answers == ["choice": "The sunny one."])
            #expect(await claude.sent.isEmpty)
            #expect(try await supervisor.status(id).state == "running")
        }
    }

    @Test("F3 a quota resume keeps the provider id saved from held writes even when a later one still fails")
    func quotaResumeKeepsHeldProviderID() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            // The quota deadline comes before the first save retry, so the resume is what saves the held writes.
            await claude.emit(.quota(resetsAt: sessionNoon + 0.5))
            try await eventually { try await supervisor.limits().count == 1 }
            var disk = try failWrites(path, on: "INSERT ON agent_events", when: "NEW.type IN ('sessionID', 'text')")
            await claude.emit(.sessionID("garden-provider-id"))
            await claude.emit(.text("Waiting for the limit."))
            try await eventually { log.lines.count >= 2 }
            try healWrites(disk)
            disk = try failWrites(path, on: "INSERT ON agent_events", when: "NEW.type = 'text'")
            clock.advance(0.75 / 60)
            try await eventually { await claude.sent == ["Continue where you stopped."] }
            #expect(await claude.resumed == ["garden-provider-id"])
            #expect(await claude.prompts.count == 1)
            #expect(try await supervisor.status(id).state == "running")
            try healWrites(disk)
        }
    }
    @Test("F2 F5 a helper's message is routed by the state after the last save attempt", arguments: [2, 3])
    func sendRoutesAfterLastAttempt(failing count: Int) async throws {
        let log = LogLines()
        let supervisor = try sessions(log: log)
        let id = try await start(supervisor)
        let fault = WriteFault(failing: count)
        await supervisor.injectWriteFault { try fault.check() }
        await claude.emit(.question(id: "choice", text: "Which bed?", options: []))
        try await eventually { !log.lines.isEmpty }
        var refused = 0
        while true {
            do {
                try await supervisor.send(id, text: "The sunny one.")
                break
            } catch is StoreError {
                refused += 1
                try #require(refused < 5)
            }
            #expect(await claude.answers.isEmpty)
            #expect(await claude.sent.isEmpty)
        }
        #expect(await claude.answers == ["choice": "The sunny one."])
        #expect(await claude.sent.isEmpty)
        #expect(try await supervisor.pending(id).isEmpty)
        #expect(try await supervisor.events(id, since: 0).map(\.type) == ["user", "question", "user"])
    }

    @Test("F1 a failed send on the same connection keeps what the agent said meanwhile")
    func failedSendKeepsHeldWrites() async throws {
        try await withDatabase { path in
            let log = LogLines()
            let supervisor = try sessions(path: path, log: log)
            let id = try await start(supervisor)
            await claude.failSends()
            let disk = try failWrites(path, on: "INSERT ON agent_events", when: "NEW.type = 'text'")
            await #expect(throws: SessionDriverFakeError.self) { try await supervisor.send(id, text: "Now the roses.") }
            #expect(log.lines.contains { $0.contains("could not save text") })
            #expect(try await supervisor.status(id).lastError == "agent send failed")
            try healWrites(disk)
            try await advanceUntil { try await supervisor.last(id)?.text == "Half a row." }
            #expect(try await supervisor.events(id, since: 0).map(\.type) == ["user", "user", "text"])
        }
    }
}

enum SessionLaterCommand: CaseIterable, Sendable { case stop, settle, switchProvider, reconnect }
