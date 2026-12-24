import Foundation
import Synchronization
import Testing
@testable import CherryCore
@testable import CherryStore

@Suite struct NativeAgentsEndToEndTests {
    @Test("S3 CLI conversations reach the transcript, answer questions, and stop", arguments: AgentProvider.allCases)
    func conversation(provider: AgentProvider) async throws {
        let fixture = try NativeEndToEndFixture(mode: "question")
        defer { fixture.close() }
        let id = try fixture.start(provider)
        try await fixture.until("question from \(provider)") {
            try !fixture.pending(id).isEmpty
        }
        let request = try #require(fixture.pending(id).first)
        let question = provider == .claudeAgent ? "Qual branch?" : "Circle or square?"
        let reply = provider == .claudeAgent ? "Preciso de uma resposta." : "Working"
        #expect(request.questions.map(\.question) == [question])
        #expect(try fixture.events(id).contains { $0.type == "text" && ($0.text?.contains(reply) ?? false) })
        let slept = fixture.clock.now.addingTimeInterval(31 * 60)
        let activity: [NativeSessionActivity] = try fixture.get("/agent/sessions")
        let card = TrelloCard(id: "garden", shortLink: "garden", name: "Plant thyme", lastActivity: fixture.clock.now)
        let state = CardState(shortLink: card.shortLink, phase: .building, builder: id)
        #expect(stuckReason(card, state, list: .building, t3: nativeActivity(activity), known: [], now: slept) == "No activity for 31 min")

        let _: [String: Bool] = try fixture.command(["answer", "--thread", id, "--request", request.requestId, "--text", "Circle"])
        try await fixture.until("answer reached \(provider)") {
            fixture.log(provider.binary, provider == .claudeAgent ? "args" : "wire").contains("Circle")
        }
        #expect(try fixture.pending(id).isEmpty)
        let transcript = try fixture.events(id)
        #expect(transcript.contains { $0.text == "Circle" })
        let _: [String: Bool] = try fixture.command(["stop", "--thread", id])
        try await fixture.until("interrupt reached \(provider)") {
            switch provider {
            case .claudeAgent: fixture.log("claude", "signals").contains("SIGINT")
            case .codex: fixture.log("codex", "wire").contains("turn/interrupt")
            case .antigravity: fixture.log("agy", "wire").contains("session/cancel")
            }
        }
        if provider == .claudeAgent {
            #expect(fixture.log("claude", "args").contains("arg: --resume\narg: 11111111-1111-4111-8111-111111111111\n"))
        }
        #expect(try fixture.status(id).state == "idle")
    }

    @Test("S4 subscription quota pauses every builder and resumes after the injected clock advances")
    func quota() async throws {
        let fixture = try NativeEndToEndFixture(mode: "quota")
        defer { fixture.close() }
        let ids = try AgentProvider.allCases.map { try fixture.start($0) }
        let deadlineStrings = ["2026-12-24T16:00:00Z", "2024-11-07T02:40:00Z", "2026-12-24T16:00:00Z"]
        let deadlines = try deadlineStrings.map { try #require(ISO8601DateFormatter().date(from: $0)) }
        try await fixture.until("quota reported by all three CLIs") {
            let limits: [AgentSessionLimit] = try fixture.command(["limits"])
            return limits.count == ids.count
        }
        let limits: [AgentSessionLimit] = try fixture.command(["limits"])
        for (id, deadline) in zip(ids, deadlines) {
            let limit = try #require(limits.first { $0.id == id })
            #expect(ISO8601DateFormatter().date(from: limit.resetAt) == deadline)
            #expect(try fixture.events(id).contains { $0.type == "quota" })
        }
        let chain = AgentProvider.allCases.map { ModelPick(provider: $0.rawValue, model: "default") }
        let depleted = await fixture.sessions.depletedUntil
        #expect(quotaWait(chain: chain, depletedUntil: depleted, now: fixture.clock.now) == deadlines.min())

        try fixture.setMode("logged-in")
        fixture.clock.advance(to: try #require(deadlines.max()).addingTimeInterval(1))
        try await fixture.until("all sessions resumed on their original IDs") {
            try ids.allSatisfy { id in
                let events = try fixture.events(id)
                return try fixture.status(id).state == "idle" &&
                    events.contains { $0.type == "text" && (($0.text == "Working") || ($0.text?.contains("Vou conferir.") ?? false)) }
            }
        }
        let after: [AgentSessionLimit] = try fixture.command(["limits"])
        #expect(after.isEmpty)
        for provider in AgentProvider.allCases {
            let environment = fixture.log(provider.binary, "env")
            #expect(environment.contains("FAKE_MODE=quota"))
            for key in NativeEndToEndFixture.apiVariables {
                #expect(!environment.split(separator: "\n").contains { $0.hasPrefix(key + "=") })
            }
        }
    }

    @Test("S5 a native builder gets a correction without running node and Done ends the T3 requirement")
    func mixedEngines() async throws {
        let fixture = try NativeEndToEndFixture(mode: "logged-in")
        defer { fixture.close() }
        let id = try fixture.start(.claudeAgent)
        let legacy = TrelloCard(id: "old", shortLink: "old", name: "Old card", lastActivity: fixture.clock.now)
        let modern = TrelloCard(id: "new", shortLink: "new", name: "New card", lastActivity: fixture.clock.now)
        let dispatcher = DispatcherData(cards: [
            legacy.id: CardState(shortLink: legacy.shortLink, phase: .building, builder: "t3-existing"),
            modern.id: CardState(shortLink: modern.shortLink, phase: .building, builder: id),
        ])
        #expect(t3Needed(dispatcher: dispatcher, lists: [TrelloList(name: "Building", cards: [legacy, modern])]))
        try await fixture.until("first turn ended") { try fixture.status(id).state == "idle" }
        let node = RejectUnexpectedNode()
        let client = SocketNativeThreadClient(store: .cherry(socket: fixture.socket))
        let action = try await threadAction(.send("Plant another row."), thread: id, native: client,
                                            runner: node,
                                            t3: T3ThreadCommand(node: "node", t3ctl: fixture.scripts.appendingPathComponent("t3ctl").path))
        #expect(action == .done)
        try await fixture.until("correction arrived at the Claude CLI") {
            fixture.log("claude", "args").contains("Plant another row.")
        }
        #expect(node.calls.withLock { $0 } == 0)
        #expect(!t3Needed(dispatcher: dispatcher, lists: [
            TrelloList(name: "Done", cards: [legacy]), TrelloList(name: "Building", cards: [modern]),
        ]))
    }
}

private final class RejectUnexpectedNode: CommandRunner {
    let calls = Mutex(0)
    func run(_ args: [String], in dir: URL) -> CommandResult {
        calls.withLock { $0 += 1 }
        return CommandResult(status: 1, out: "", err: "A native correction must not invoke node")
    }
}

private final class NativeEndToEndClock: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(to date: Date) { value.withLock { $0 = date } }
    func wait(until date: Date) async throws {
        while now < date { try await Task.sleep(for: .milliseconds(10)) }
    }
}

private final class NativeEndToEndFixture: Sendable {
    static let apiVariables = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "CODEX_API_KEY", "GEMINI_API_KEY"]
    let clock = NativeEndToEndClock()
    let folder: URL
    let scripts: URL
    let sessions: AgentSessions
    let socket: String
    private let cli: URL
    private let server: AgentServer
    private let stopped = Mutex(false)
    private let done = DispatchSemaphore(value: 0)

    init(mode: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let products = Bundle.allBundles.filter { $0.bundleURL.pathExtension == "xctest" }.map { $0.bundleURL.deletingLastPathComponent() } +
            [URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent(), root.appendingPathComponent(".build/debug")]
        cli = try #require(products.map { $0.appendingPathComponent("cherry-flow") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) })
        // UNIX socket addresses have a small fixed limit, independent of the system temp path.
        let directory = URL(fileURLWithPath: "/tmp/cf-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var started = false
        defer { if !started { try? FileManager.default.removeItem(at: directory) } }
        folder = directory
        socket = directory.appendingPathComponent("a.sock").path
        scripts = root.appendingPathComponent("Tests/Fixtures/fake-clis")
        let binaries = scripts
        var env = [
            "HOME": folder.path, "PATH": "/usr/bin:/bin", "FAKE_CLIS": scripts.path, "FAKE_LOG": folder.path,
            "FAKE_FIXTURES": root.appendingPathComponent("Tests/CherryCoreTests/Fixtures").path, "FAKE_MODE": mode,
        ]
        if mode == "quota" {
            for key in Self.apiVariables { env[key] = "invented-test-value" }
        }
        let environment = env
        sessions = try AgentSessions(databasePath: folder.appendingPathComponent("sessions.db").path, driver: { provider in
            let executable = binaries.appendingPathComponent(provider.binary).path
            switch provider {
            case .claudeAgent: return ClaudeDriver(executable: executable, environment: environment)
            case .codex: return CodexDriver(executable: executable, environment: environment)
            case .antigravity: return AntigravityDriver(executable: executable, environment: environment)
            }
        }, now: { [clock] in clock.now }, sleepUntil: { [clock] in try await clock.wait(until: $0) })
        let router = Router(store: try Store(path: ":memory:"), dispatcher: { nil }, sessions: sessions)
        server = try AgentServer(socket: socket, router: router)
        try Data("Plant thyme.".utf8).write(to: folder.appendingPathComponent("prompt"))
        Thread { [self] in
            while !stopped.withLock({ $0 }) { server.serveOne(waitingAtMost: 20) }
            done.signal()
        }.start()
        started = true
    }

    func close() {
        stopped.withLock { $0 = true }
        done.wait()
        server.close()
        try? FileManager.default.removeItem(at: folder)
    }

    func setMode(_ mode: String) throws {
        try Data((mode + "\n").utf8).write(to: folder.appendingPathComponent("mode"), options: .atomic)
    }

    func log(_ binary: String, _ suffix: String) -> String {
        (try? String(contentsOf: folder.appendingPathComponent("\(binary).\(suffix)"), encoding: .utf8)) ?? ""
    }

    func start(_ provider: AgentProvider) throws -> String {
        let started: [String: String] = try command(["new", "--prompt-file", folder.appendingPathComponent("prompt").path,
                                                     "--cwd", folder.path, "--provider", provider.rawValue,
                                                     "--card", "garden", "--role", "builder"])
        let id = try #require(started["thread"])
        try #require(id.hasPrefix("cf-"))
        return id
    }

    func status(_ id: String) throws -> AgentSessionStatus { try command(["status", "--thread", id]) }

    func pending(_ id: String) throws -> [AgentPendingRequest] { try command(["pending", "--thread", id]) }

    func events(_ id: String) throws -> [AgentSessionEvent] { try get("/agent/sessions/\(id)/events") }

    func get<T: Decodable>(_ target: String) throws -> T {
        let reply = try #require(agentRequest(socket: socket, method: "GET", target: target, body: nil))
        try #require(reply.status == 200)
        return try JSONDecoder().decode(T.self, from: reply.data)
    }

    func command<T: Decodable>(_ args: [String]) throws -> T {
        let result = ProcessRunner(environment: ["CHERRY_FLOW_SOCKET": socket, "HOME": folder.path, "PATH": "/usr/bin:/bin"])
            .run([cli.path, "agent"] + args, in: folder)
        try #require(result.status == 0, Comment(rawValue: result.out + result.err))
        return try JSONDecoder().decode(T.self, from: Data(result.out.utf8))
    }

    func until(_ description: String, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try condition(), Comment(rawValue: description))
    }
}
