import CherryCore
import Foundation
import Testing
@testable import CherryStore

@Suite(.ownThreads) struct AgentSessionCLITests {
    @Test("new accepts --project and starts the driver in --cwd")
    func newSession() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let id = try fixture.start(model: nil, relative: true)
        #expect(id.hasPrefix("cf-"))
        #expect(await fixture.driver.cwd == fixture.cwd)
        #expect(await fixture.driver.prompt == "Plan the garden.")
        let sessions = try fixture.get("/agent/sessions?card=example")
        let rows = try JSONDecoder().decode([AgentSessionSummary].self, from: sessions.data)
        #expect(rows.map(\.id) == [id])
        #expect(rows.first?.role == "builder")
        #expect(rows.first?.status.model == "default")
    }

    @Test("read selects the assistant reply, events honor the cursor, and switching keeps the thread id")
    func readAndSwitch() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let id = try fixture.start()
        let before = try fixture.object(["model", "--thread", id])
        #expect(before as? [String: String] == ["instanceId": "claudeAgent", "provider": "claudeAgent", "model": "garden-model"])

        let message = fixture.folder.appendingPathComponent("message.txt")
        try Data("Use the sunny bed.".utf8).write(to: message)
        _ = try fixture.success(["send", "--thread", id, "--prompt-file", message.path])
        #expect(await fixture.driver.sent == "Use the sunny bed.")

        await fixture.driver.emit(.text("Thyme"))
        await fixture.driver.emit(.turnEnded(isError: false, text: "Thyme is planted."))
        await fixture.driver.emit(.tool(name: "garden", summary: "Checked the beds."))
        try await fixture.until { try await fixture.sessions.last(id)?.type == "tool" }
        let last = try fixture.object(["read", "--thread", id])
        #expect(last["text"] as? String == "Thyme is planted.")

        let status = try fixture.object(["status", "--thread", id])
        #expect(status["state"] as? String == "idle")
        let lastReplyAt = try #require(status["lastReplyAt"] as? String)
        let format = ISO8601DateFormatter()
        format.formatOptions.insert(.withFractionalSeconds)
        #expect(format.date(from: lastReplyAt) == fixture.now)
        let cursor = try #require(last["seq"] as? Int)
        let reply = try fixture.get("/agent/sessions/\(id)/events?since=\(cursor)")
        #expect(reply.status == 200)
        let events = try JSONDecoder().decode([AgentSessionEvent].self, from: reply.data)
        #expect(events.map(\.type) == ["tool"])

        _ = try fixture.success(["switch", "--thread", id, "--provider", "codex", "--model", "other-model", "--effort", "high"])
        #expect(await fixture.replacement.prompt?.contains("Thyme is planted.") == true)
        let after = try fixture.object(["model", "--thread", id])
        #expect(after as? [String: String] == ["instanceId": "codex", "provider": "codex", "model": "other-model"])
        _ = try fixture.success(["settle", "--thread", id])
        #expect(try fixture.object(["status", "--thread", id])["settled"] as? Bool == true)
    }

    @Test("Socket helper keeps its directory during a timeout, then releases it on idle or error")
    func helperLifecycle() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let client = fixture.helperClient
        let request = helperStart(cwd: nil, link: "Example", prompt: "Explain this", card: "example-card")
        let id = try await startHelperSession(request, client: client)
        let cwd = try #require(await fixture.driver.cwd)
        defer { try? FileManager.default.removeItem(at: cwd) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: cwd.path).isEmpty)

        await #expect(throws: HelperSessionError("The helper did not answer in time.")) {
            try await awaitHelperAnswer(client: client, thread: id, timeout: 0.05)
        }
        #expect(FileManager.default.fileExists(atPath: cwd.path))

        await fixture.driver.emit(.turnEnded(isError: false, text: "Read this first."))
        try await fixture.until { try await client.status(id).state == "idle" }
        #expect(try await client.last(id) == "Read this first.")
        #expect(!FileManager.default.fileExists(atPath: cwd.path))

        try await client.send("And then?", to: id)
        #expect(await fixture.driver.sent == "And then?")
        #expect(FileManager.default.fileExists(atPath: cwd.path))
        #expect(try await client.last(id) == nil)
        await fixture.driver.emit(.error("The provider stopped."))
        try await fixture.until { try await client.status(id).state == "error" }
        #expect(!FileManager.default.fileExists(atPath: cwd.path))
    }

    @Test("a helper stuck on its own question gets the app's next message as the answer")
    func helperQuestion() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let client = fixture.helperClient
        let id = try await startHelperSession(helperStart(cwd: fixture.cwd, link: "Example", prompt: "Explain this"), client: client)
        await fixture.driver.emit(.question(id: "choice", text: "Which bed?", options: []))
        await fixture.driver.emit(.turnEnded(isError: false, text: ""))
        try await fixture.until { try await client.status(id).state == "waiting" }
        #expect(try await awaitHelperAnswer(client: client, thread: id, timeout: 5) == "")
        #expect(try await client.talk(id).working == false)

        try await client.send("Use the shape I asked for.", to: id)
        #expect(await fixture.driver.answer == "Use the shape I asked for.")
        #expect(try await client.status(id).state == "running")
        #expect(try await client.last(id) == nil)
        await fixture.driver.emit(.turnEnded(isError: false, text: "In shape."))
        try await fixture.until { try await client.status(id).state == "idle" }
        #expect(try await awaitHelperAnswer(client: client, thread: id, timeout: 5) == "In shape.")
        #expect(try await client.talk(id).turns.last?.answer == "In shape.")
    }

    @Test("S3 status, pending, answer and stop follow the driver")
    func conversation() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let id = try fixture.start()
        let status = try fixture.object(["status", "--thread", id])
        #expect(Set(status.keys) == ["state", "lastError", "queued", "pendingRequests", "settled", "model"])
        #expect(status["lastError"] is NSNull)
        #expect(status["state"] as? String == "running")
        #expect(status["queued"] as? Int == 0)
        #expect(status["settled"] as? Bool == false)
        #expect(status["model"] as? String == "garden-model")

        await fixture.driver.emit(.question(id: "choice", text: "Plant thyme?", options: ["Yes", "No"]))
        try await fixture.until { try await fixture.sessions.status(id).pendingRequests == 1 }
        let pending = try JSONDecoder().decode([AgentPendingRequest].self, from: fixture.success(["pending", "--thread", id]))
        let request = try #require(pending.first)
        #expect(request.requestId == "choice")
        #expect(request.questions.first?.question == "Plant thyme?")
        _ = try fixture.success(["answer", "--thread", id, "--request", request.requestId, "--text=Yes"])
        #expect(await fixture.driver.answer == "Yes")
        #expect(try fixture.object(["status", "--thread", id])["state"] as? String == "running")
        _ = try fixture.success(["stop", "--thread", id])
        #expect(try fixture.object(["status", "--thread", id])["state"] as? String == "idle")
    }

    @Test("a correction resumes the conversation in the replacement task clone")
    func correction() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let id = try fixture.start()
        await fixture.driver.emit(.sessionID("garden-session"))
        await fixture.driver.emit(.turnEnded(isError: false, text: "The garden is ready."))
        try await fixture.until { try await fixture.sessions.status(id).state == "idle" }

        let cwd = fixture.folder.appendingPathComponent("correction clone", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
        try FileManager.default.removeItem(at: fixture.cwd)
        let message = fixture.folder.appendingPathComponent("message.txt")
        try Data("Add more thyme.".utf8).write(to: message)
        _ = try fixture.success(["send", "--thread", id, "--prompt-file", message.path, "--cwd", cwd.path])

        #expect(await fixture.driver.cwd == cwd)
        #expect(await fixture.driver.resumedID == "garden-session")
        #expect(await fixture.driver.sent == "Add more thyme.")
        #expect(try fixture.object(["status", "--thread", id])["lastReplyAt"] == nil)
    }

    @Test("CF-645 send with --delivery passes the ID, and the same ID again sends nothing")
    func delivery() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let id = try fixture.start()
        let message = fixture.folder.appendingPathComponent("message.txt")
        try Data("Use the sunny bed.".utf8).write(to: message)
        _ = try fixture.success(["send", "--thread", id, "--prompt-file", message.path, "--delivery", "op-CF-9-1"])
        #expect(await fixture.driver.sent == "Use the sunny bed.")
        try Data("Something else.".utf8).write(to: message)
        _ = try fixture.success(["send", "--thread", id, "--prompt-file", message.path, "--delivery", "op-CF-9-1"])
        #expect(await fixture.driver.sent == "Use the sunny bed.", "the second send with the ID delivers nothing")
        let users = try await fixture.sessions.events(id, since: 0).filter { $0.type == "user" }
        #expect(users.filter { $0.json.contains(#""delivery":"op-CF-9-1""#) }.count == 1)
    }

    @Test("CF-645 F7 a send the provider refused exits 1, and the same --delivery ID retried delivers once")
    func refusedDelivery() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let id = try fixture.start()
        await fixture.driver.emit(.sessionID("garden-session"))
        await fixture.driver.emit(.turnEnded(isError: false, text: "The garden is ready."))
        try await fixture.until { try await fixture.sessions.status(id).state == "idle" }
        let message = fixture.folder.appendingPathComponent("message.txt")
        try Data("Use the sunny bed.".utf8).write(to: message)
        let args = ["agent", "send", "--thread", id, "--prompt-file", message.path, "--delivery", "op-CF-9-1"]
        await fixture.driver.refuse(true)
        #expect(fixture.run(args).status == 1)
        #expect(await fixture.driver.sends == 0)
        await fixture.driver.refuse(false)
        #expect(fixture.run(args).status == 0)
        #expect(await fixture.driver.sends == 1, "the retry is delivered")
        #expect(fixture.run(args).status == 0)
        #expect(await fixture.driver.sends == 1, "and only once")
    }

    @Test("S4 limits returns an array with the deadline of a paused session")
    func limits() async throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let id = try fixture.start()
        let reset = fixture.now + 30 * 60
        await fixture.driver.emit(.quota(resetsAt: reset))
        try await fixture.until { try await fixture.sessions.limits().count == 1 }
        let limits = try JSONDecoder().decode([AgentSessionLimit].self, from: fixture.success(["limits"]))
        #expect(limits.map(\.id) == [id])
        #expect(limits.first?.provider == "claudeAgent")
        #expect(limits.first.flatMap { ISO8601DateFormatter().date(from: $0.resetAt) } == reset)
        _ = try fixture.success(["stop", "--thread", id])
    }

    @Test("S5 legacy ids get a 404 and the CLI prints a JSON error")
    func legacyID() throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let reply = try fixture.get("/agent/sessions/abc")
        let error = ["error": "session is not from the native agent engine"]
        #expect(reply.status == 404)
        #expect(try JSONDecoder().decode([String: String].self, from: reply.data) == error)
        let result = fixture.run(["agent", "status", "--thread", "thread:project:old"])
        #expect(result.status != 0)
        #expect(try JSONDecoder().decode([String: String].self, from: Data(result.out.utf8)) == error)
    }

    @Test("a session command that never answers is given up on, and the next request is served")
    func silentSession() async throws {
        let sessions = try AgentSessions(databasePath: ":memory:", driver: { _ in SilentDriver() })
        let store = try Store(path: ":memory:")
        let router = Router(store: store, dispatcher: { nil }, sessions: sessions, sessionLimit: 2)
        let body = try JSONSerialization.data(withJSONObject: ["card": "example", "role": "builder", "title": "Garden", "provider": "claudeAgent",
                                                               "model": "garden-model", "cwd": "/tmp", "prompt": "Plan the garden."])
        let began = Date()
        let reply = router.handle(HTTPRequest(method: "POST", path: "/agent/sessions", body: body))
        #expect(reply.status == 504)
        #expect(Date().timeIntervalSince(began) < 20)
        // The usual limit here, so a busy machine cannot fail the request that must work.
        let next = Router(store: store, dispatcher: { nil }, sessions: sessions)
        #expect(next.handle(HTTPRequest(method: "GET", path: "/agent/sessions", query: ["card": "other"])).status == 200)
    }

    @Test("a driver's refusal reaches the caller in its own words, and any other failure stays generic")
    func refusalIsNamed() throws {
        func reply(_ error: any Error) throws -> String {
            let sessions = try AgentSessions(databasePath: ":memory:", driver: { _ in RefusingDriver(error: error) })
            let router = try Router(store: Store(path: ":memory:"), dispatcher: { nil }, sessions: sessions)
            let body = try JSONSerialization.data(withJSONObject: ["provider": "claudeAgent", "cwd": "/tmp", "prompt": "Plan the garden."])
            let reply = router.handle(HTTPRequest(method: "POST", path: "/agent/sessions", body: body))
            #expect(reply.status >= 400)
            return String(decoding: reply.body, as: UTF8.self)
        }
        #expect(try reply(GardenClosed()).contains("The garden is closed."))
        #expect(try reply(CocoaError(.fileNoSuchFile)).contains("The native agent command failed."))
    }

    @Test("the executable lists the agent verb in --help")
    func help() throws {
        let fixture = try SessionCLIFixture()
        defer { fixture.close() }
        let result = fixture.run(["--help"])
        #expect(result.status == 0)
        #expect(result.out.contains("cherry-flow agent new"))
    }
}

private struct GardenClosed: AgentDriverProblem {
    var errorDescription: String? { "The garden is closed." }
}

private struct RefusingDriver: AgentDriver {
    let error: any Error

    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> { throw error }
    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> { throw error }
    func send(_ text: String) async throws { throw error }
    func answer(requestId: String, text: String) async throws { throw error }
    func interrupt() async {}
}

/// Takes a start and never answers it.
private actor SilentDriver: AgentDriver {
    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        try await Task.sleep(for: .seconds(3_600))
        return AsyncStream { $0.finish() }
    }

    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        AsyncStream { $0.finish() }
    }

    func send(_ text: String) {}
    func answer(requestId: String, text: String) {}
    func interrupt() {}
}

private struct RefusedSend: Error {}

private actor SessionCLIDriver: AgentDriver {
    private var events = AsyncStream<AgentEvent>.makeStream()
    private(set) var cwd: URL?
    private(set) var prompt: String?
    private(set) var answer: String?
    private(set) var sent: String?
    private(set) var resumedID: String?

    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) -> AsyncStream<AgentEvent> {
        self.cwd = cwd
        self.prompt = prompt
        return events.stream
    }

    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) -> AsyncStream<AgentEvent> {
        events = AsyncStream.makeStream()
        self.cwd = cwd
        resumedID = sessionID
        return events.stream
    }

    private(set) var sends = 0
    private var refuses = false

    func send(_ text: String) throws {
        if refuses { throw RefusedSend() }
        sent = text
        sends += 1
    }
    func answer(requestId: String, text: String) { answer = text }
    func interrupt() { events.continuation.finish() }
    func emit(_ event: AgentEvent) { events.continuation.yield(event) }
    func refuse(_ value: Bool) { refuses = value }
}

private final class SessionCLIFixture: @unchecked Sendable {
    let folder = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("cf-cli-\(UUID().uuidString.prefix(12))", isDirectory: true)
    let now = Date(timeIntervalSince1970: 1_796_731_200)
    let driver = SessionCLIDriver()
    let replacement = SessionCLIDriver()
    var cwd: URL { folder.appendingPathComponent("working copy", isDirectory: true) }
    let sessions: AgentSessions
    private let server: AgentServer
    private let cli: URL
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var stopped = false
    private var socket: String { folder.appendingPathComponent("a.sock").path }
    var helperClient: SocketAgentSessionClient { .init(socket: socket) }

    init() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var products = Bundle.allBundles.filter { $0.bundleURL.pathExtension == "xctest" }.map { $0.bundleURL.deletingLastPathComponent() }
        products.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
        products.append(package.appendingPathComponent(".build/debug"))
        cli = try #require(products.map { $0.appendingPathComponent("cherry-flow") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) })
        sessions = try AgentSessions(databasePath: ":memory:", driver: { [driver, replacement] in $0 == .codex ? replacement : driver }, now: { [now] in now },
                                     sleepUntil: { _ in try await Task.sleep(for: .seconds(3_600)) })
        let router = Router(store: try Store(path: ":memory:"), dispatcher: { nil }, sessions: sessions)
        server = try AgentServer(socket: folder.appendingPathComponent("a.sock").path, router: router)
        Thread { [self] in
            while !lock.withLock({ stopped }) { server.serveOne(waitingAtMost: 20) }
            done.signal()
        }.start()
    }

    func close() {
        lock.withLock { stopped = true }
        done.wait()
        server.close()
        try? FileManager.default.removeItem(at: folder)
    }

    func start(model: String? = "garden-model", relative: Bool = false) throws -> String {
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
        let prompt = folder.appendingPathComponent("prompt.txt")
        try Data("Plan the garden.".utf8).write(to: prompt)
        var args = ["new", "--prompt-file", prompt.path, "--cwd", relative ? cwd.lastPathComponent : cwd.path, "--provider", "claudeAgent",
                    "--project", "unused-project", "--card", "example", "--role", "builder"]
        if let model { args += ["--model", model] }
        let result = try object(args)
        #expect(Set(result.keys) == ["thread"])
        return try #require(result["thread"] as? String)
    }

    func get(_ target: String) throws -> (status: Int, data: Data) {
        try #require(agentRequest(socket: socket, method: "GET", target: target, body: nil))
    }

    func run(_ args: [String]) -> CommandResult {
        ProcessRunner(environment: ["CHERRY_FLOW_SOCKET": socket]).run([cli.path] + args, in: folder)
    }

    func success(_ args: [String]) throws -> Data {
        let result = run(["agent"] + args)
        try #require(result.status == 0, Comment(rawValue: result.out + result.err))
        return Data(result.out.utf8)
    }

    func object(_ args: [String]) throws -> [String: Any] {
        let data = try success(args)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func until(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while try await !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition())
    }
}
