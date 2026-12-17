import Foundation
import Testing
@testable import CherryCore

/// Replays the exchanges in Fixtures/t3/<name>.jsonl and keeps every request frame the client sent.
/// A line is either `{"get": path, "status": n, "body": {…}}` or `{"rpc": tag, "frames": [frame, …]}`.
/// Repeated lines for one path or tag answer in order; the last one keeps answering.
final class ReplayT3: T3Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var gets: [String: [T3HTTPReply]] = [:]
    private var rpcs: [String: [[Data]]] = [:]
    private var frames: [Data] = []
    private var paths: [String] = []

    init(_ fixture: String) throws {
        guard !fixture.isEmpty else { return }
        let url = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/t3/\(fixture).jsonl")
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") where !line.isEmpty {
            let row = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            if let path = row["get"] as? String {
                let body = try JSONSerialization.data(withJSONObject: row["body"] ?? [:])
                gets[path, default: []].append(T3HTTPReply(status: row["status"] as? Int ?? 200, body: body))
            } else if let tag = row["rpc"] as? String {
                let out = try (row["frames"] as? [Any] ?? []).map { try JSONSerialization.data(withJSONObject: $0) }
                rpcs[tag, default: []].append(out)
            }
        }
    }

    func get(_ path: String) async throws -> T3HTTPReply {
        try lock.withLock {
            let key = path.removingPercentEncoding ?? path
            paths.append(key)
            guard var list = gets[key], let first = list.first else { throw T3Error.unreachable("no fixture for GET \(key)") }
            if list.count > 1 { list.removeFirst(); gets[key] = list }
            return first
        }
    }

    func rpc(_ request: Data) async throws -> [Data] {
        try lock.withLock {
            frames.append(request)
            let tag = (try? JSONSerialization.jsonObject(with: request) as? [String: Any])?["tag"] as? String ?? ""
            guard var list = rpcs[tag], let first = list.first else { throw T3Error.unreachable("no fixture for \(tag)") }
            if list.count > 1 { list.removeFirst(); rpcs[tag] = list }
            return first
        }
    }

    /// Every request frame sent, decoded.
    var sent: [[String: Any]] {
        lock.withLock { frames.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    }
    /// The payloads of the commands sent through `orchestration.dispatchCommand`.
    var commands: [[String: Any]] {
        sent.filter { $0["tag"] as? String == "orchestration.dispatchCommand" }.compactMap { $0["payload"] as? [String: Any] }
    }
}

/// A transport where every call fails, as when T3 has quit.
struct DeadT3: T3Transport {
    func get(_ path: String) async throws -> T3HTTPReply { throw T3Error.unreachable("connection refused") }
    func rpc(_ request: Data) async throws -> [Data] { throw T3Error.unreachable("connection refused") }
}

private func tid(_ s: String) -> String { "thread:project:proj-shop:0000-\(s)" }
private func client(_ t: any T3Transport, version: String? = "0.1.7") -> T3Client {
    T3Client(transport: t, serverVersion: version)
}

@Suite struct T3ClientTests {
    @Test("T1 start returns the full thread id") func startReturnsFullID() async throws {
        let t3 = try ReplayT3("start")
        let c = client(t3)
        let pick = T3Pick(provider: "claudeAgent", model: "claude-opus-5-5", effort: "high")
        let first = try await c.start(T3Start(project: "proj-shop", title: "CF-1 checkout", prompt: "Build the checkout page", pick: pick, worktree: "main"))
        #expect(first == "thread:project:proj-shop:5f0c2a1e-1111-4a2b-9c3d-000000000001")
        // T3 answering with only the UUID still gives the caller the full id.
        let second = try await c.start(T3Start(project: "/tmp/docs-site/", title: "CF-2 docs", prompt: "Fix the docs", pick: T3Pick(provider: "codex", model: "gpt-5.5", effort: "medium")))
        #expect(second == "thread:project:proj-docs:5f0c2a1e-2222-4a2b-9c3d-000000000002")

        let launches = t3.sent.filter { $0["tag"] as? String == "orchestration.launchThread" }
        #expect(launches.count == 2)
        let p = try #require(launches.first?["payload"] as? [String: Any])
        #expect(launches.first?["_tag"] as? String == "Request")
        #expect(p["projectId"] as? String == "proj-shop" && p["title"] as? String == "CF-1 checkout")
        #expect((p["commandId"] as? String)?.isEmpty == false)
        #expect((p["workspaceStrategy"] as? [String: String]) == ["type": "worktree", "baseRef": "main"])
        #expect((p["initialMessage"] as? [String: Any])?["text"] as? String == "Build the checkout page")
        let sel = try #require(p["modelSelection"] as? [String: Any])
        #expect(sel["instanceId"] as? String == "claudeAgent" && sel["model"] as? String == "claude-opus-5-5")
        #expect((sel["options"] as? [[String: String]]) == [["id": "effort", "value": "high"]])
        let p2 = try #require(launches.last?["payload"] as? [String: Any])
        #expect(p2["projectId"] as? String == "proj-docs")
        #expect((p2["workspaceStrategy"] as? [String: String]) == ["type": "root"])
        #expect(((p2["modelSelection"] as? [String: Any])?["options"] as? [[String: String]]) == [["id": "reasoningEffort", "value": "medium"]])
    }

    @Test("T2 send dispatches one message") func sendDispatchesOne() async throws {
        let text = "Fix the failing test.\n\nKeep the API — and the “quotes”."
        let t3 = try ReplayT3("threads")
        try await client(t3).send(tid("idle"), text)
        #expect(t3.sent.count == 1)
        let cmd = try #require(t3.commands.first)
        #expect(cmd["type"] as? String == "message.dispatch")
        #expect(cmd["threadId"] as? String == tid("idle"))
        #expect(cmd["text"] as? String == text)
        #expect((cmd["dispatchMode"] as? [String: String]) == ["type": "start_immediately"])
        #expect((cmd["messageId"] as? String)?.isEmpty == false && (cmd["commandId"] as? String)?.isEmpty == false)

        // A running thread gets the message after its current run, never lost.
        let busy = try ReplayT3("threads")
        try await client(busy).send(tid("running"), "Next step")
        #expect(busy.sent.count == 1)
        #expect((busy.commands.first?["dispatchMode"] as? [String: String]) == ["type": "queue_after_active"])
    }

    static let states: [String: T3Status] = [
        "running": .working, "queued": .working,
        "idle": .finished(at: ago(10)), "asked-you": .finished(at: ago(10)), "plan-ready": .finished(at: ago(10)),
        "waiting": .waiting, "error": .failed("Build tool crashed"), "error-with-limit": .limit,
    ]

    @Test("T3 status maps every T3 state", arguments: ["running", "queued", "idle", "asked-you", "plan-ready", "waiting", "error", "error-with-limit"])
    func statusMaps(_ state: String) async throws {
        let st = try await client(try ReplayT3("threads")).status(tid(state))
        #expect(st == Self.states[state])
    }

    @Test("T4 answers permission and user-input requests by kind") func answersByKind() async throws {
        let t3 = try ReplayT3("requests")
        let c = client(t3)
        let thread = "thread:project:proj-shop:0000-asking"
        let open = try await c.pending(thread)
        #expect(open == [T3Pending(id: "req-perm", thread: thread, text: "Run rm -rf build"),
                         T3Pending(id: "req-ask", thread: thread, text: "Which base branch?")])

        try await c.answer(thread, request: "req-perm", text: "decline")
        try await c.answer(thread, request: "req-ask", text: "develop")
        try await c.answer(thread, request: "req-ask", text: "release/2")
        let cmds = t3.commands
        #expect(cmds.count == 3)
        #expect(cmds.allSatisfy { $0["type"] as? String == "runtime-request.respond" && $0["threadId"] as? String == thread })
        #expect(cmds[0]["requestId"] as? String == "req-perm" && cmds[0]["decision"] as? String == "decline" && cmds[0]["answers"] == nil)
        #expect(cmds[1]["requestId"] as? String == "req-ask" && (cmds[1]["answers"] as? [String: String]) == ["q1": "develop"] && cmds[1]["decision"] == nil)
        #expect((cmds[2]["answers"] as? [String: String]) == ["q1": "release/2"])

        // An approval only takes one of its own decisions; a request that is not open is refused.
        await #expect(throws: T3Error.self) { try await c.answer(thread, request: "req-perm", text: "maybe later") }
        await #expect(throws: T3Error.self) { try await c.answer(thread, request: "req-old", text: "main") }
        #expect(t3.commands.count == 3)
    }

    @Test("T5 stop interrupts and settle never throws") func stopAndSettle() async throws {
        let t3 = try ReplayT3("threads")
        try await client(t3).stop(tid("running"))
        let cmd = try #require(t3.commands.first)
        #expect(t3.commands.count == 1)
        #expect(cmd["type"] as? String == "run.interrupt" && cmd["runId"] as? String == "run-running" && cmd["holdQueue"] as? Bool == true)

        // Nothing running: nothing to interrupt.
        let idle = try ReplayT3("threads")
        try await client(idle).stop(tid("idle"))
        #expect(idle.commands.isEmpty)

        // Settle cancels what is queued, then settles the thread.
        let q = try ReplayT3("threads")
        try await client(q).settle(tid("queued"))
        #expect(q.commands.map { $0["type"] as? String } == ["queued-run.cancel", "thread.settle"])
        #expect(q.commands.first?["runId"] as? String == "run-q2")

        await #expect(throws: Never.self) { try await client(DeadT3()).settle(tid("running")) }
        await #expect(throws: Never.self) { try await client(try ReplayT3("rejected")).settle(tid("idle")) }
    }

    @Test("T12 stop carries the caller's reason; status(thread:) tells whether queued runs are held (CF-373)") func stopReasonAndDetail() async throws {
        let t3 = try ReplayT3("threads")
        try await client(t3).stop(tid("running"), reason: "Cherry Flow: card marked delivered")
        let cmd = try #require(t3.commands.first)
        #expect(t3.commands.count == 1)
        #expect(cmd["type"] as? String == "run.interrupt" && cmd["reason"] as? String == "Cherry Flow: card marked delivered" && cmd["holdQueue"] as? Bool == true)
        let c = client(try ReplayT3("threads"))
        #expect(try await c.status(thread: tid("running")) == T3ThreadStatus(state: "running"))
        #expect(try await c.status(thread: tid("queued")) == T3ThreadStatus(state: "idle", queued: 1, queueHeld: false))
        #expect(try await c.status(thread: tid("idle")) == T3ThreadStatus(state: "idle"))
        #expect(try await c.status(thread: tid("waiting")).state == "waiting")
        #expect(try await c.status(thread: tid("error")).state == "error")
    }

    @Test("T6 limits, model switch and last assistant reply") func limitsSwitchRead() async throws {
        let t3 = try ReplayT3("threads")
        let c = client(t3)
        #expect(try await c.limits() == [T3Limit(thread: tid("limited"), resetAt: isoDate("2026-12-08T15:00:00.000Z"))])

        try await c.switchModel(tid("idle"), to: T3Pick(provider: "claudeAgent", model: "claude-sonnet-5-5", effort: "low"))
        try await c.switchModel(tid("idle"), to: T3Pick(provider: "codex", model: "gpt-5.5"))
        let cmds = t3.commands
        #expect(cmds.map { $0["type"] as? String } == ["thread.model-selection.set", "provider.switch"])
        let sel = try #require(cmds.first?["modelSelection"] as? [String: Any])
        #expect(sel["instanceId"] as? String == "claudeAgent" && sel["model"] as? String == "claude-sonnet-5-5")
        #expect((sel["options"] as? [[String: String]]) == [["id": "effort", "value": "low"]])
        #expect((cmds.last?["modelSelection"] as? [String: String]) == ["instanceId": "codex", "model": "gpt-5.5"])

        #expect(try await c.read(tid("idle")) == "Done.")
        #expect(try await c.read(tid("asked-you")) == "Should I merge it?")
        #expect(try await c.read(tid("user-last")) == "")
    }

    @Test("T7 models and projects") func modelsAndProjects() async throws {
        let c = client(try ReplayT3("threads"))
        #expect(try await c.models(tid("codex")) == T3Pick(provider: "codex", model: "gpt-5.5", effort: "high"))
        #expect(try await c.models(tid("sonnet")) == T3Pick(provider: "claudeAgent", model: "claude-sonnet-5-5"))
        #expect(try await c.availableModels() == ["claudeAgent": ["claude-opus-5-5", "claude-sonnet-5-5"], "codex": ["gpt-5.5"]])
        #expect(try await c.projects() == [T3Project(id: "proj-shop", title: "Storefront", path: "/tmp/storefront"),
                                           T3Project(id: "proj-docs", title: "Docs site", path: "/tmp/docs-site")])
    }

    @Test("T8 self-test accepts the tested major.minor and a known shell", arguments: [
        ("0.1.7", T3Health.ok("0.1.7")), ("0.1.12", .ok("0.1.12")), ("0.1.9-beta", .ok("0.1.9-beta")), ("0.1.3+nightly", .ok("0.1.3+nightly")),
        ("0.2.0", .unsupported("0.2.0")), ("1.0.0", .unsupported("1.0.0")), ("", .unsupported("")), ("beta", .unsupported("beta")), ("1", .unsupported("1")),
    ])
    func selfTest(_ version: String, _ want: T3Health) async throws {
        #expect(T3Client.testedVersions == ["0.1.7"])
        #expect(await client(try ReplayT3("threads"), version: version).selfTest() == want)
    }

    @Test("T8 self-test refuses an unexpected shell or no version") func selfTestShell() async throws {
        #expect(await client(try ReplayT3("unexpected-shell")).selfTest() == .unsupported("0.1.7"))
        #expect(await client(try ReplayT3("threads"), version: nil).selfTest() == .unsupported(""))
        guard case .unreachable = await client(DeadT3()).selfTest() else { Issue.record("a dead T3 is unreachable"); return }
    }

    @Test("T9 rejected token and runtime port") func rejectedTokenAndPort() async throws {
        let message = "T3 rejected Cherry Flow's token. Connect T3 again in Settings."
        let c = client(try ReplayT3("rejected"))
        await #expect(throws: T3Error.tokenRejected) { try await c.projects() }
        await #expect(throws: T3Error.tokenRejected) { try await c.read(tid("idle")) }
        await #expect(throws: T3Error.tokenRejected) { try await c.send(tid("idle"), "hi") }
        #expect(T3Error.tokenRejected.message == message)
        #expect((T3Error.tokenRejected as any Error).localizedDescription == message)
        #expect(await c.selfTest() == .unreachable(message))
        #expect(t3HTTPStatusError(401) == .tokenRejected && t3HTTPStatusError(403) == .tokenRejected && t3HTTPStatusError(200) == nil)
        withCoreText({ key, table in table == "AppMessages" && key == message ? "TRADUZIDO" : key }) {
            #expect(T3Error.tokenRejected.message == "TRADUZIDO")
        }

        // The key is translated to pt-BR in the app's catalog.
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/AppMessages.xcstrings")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entry = (root["strings"] as? [String: Any])?[message] as? [String: Any]
        let unit = ((entry?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: String]
        #expect(unit?["state"] == "translated" && unit?["value"]?.isEmpty == false)

        // The port comes from server-runtime.json; a wildcard or missing host means this Mac.
        for host in [#""0.0.0.0""#, #""::""#, #""""#, "null"] {
            let base = try t3BaseURL(runtimeJSON: json(#"{"version":1,"host":\#(host),"port":4123,"serverVersion":"0.1.7"}"#))
            #expect(base.absoluteString == "http://127.0.0.1:4123")
        }
        #expect(t3ServerVersion(runtimeJSON: json(#"{"host":"127.0.0.1","port":4123,"serverVersion":"0.1.7"}"#)) == "0.1.7")
        #expect(t3ServerVersion(runtimeJSON: json(#"{"port":4123}"#)) == nil)

        let transport = T3HTTPTransport(base: try t3BaseURL(runtimeJSON: json(#"{"host":"0.0.0.0","port":4123}"#)), token: "TOK")
        let ws = transport.socketRequest
        #expect(ws.url?.absoluteString == "ws://127.0.0.1:4123/ws?orchestrationProtocol=2")
        #expect(ws.value(forHTTPHeaderField: "Authorization") == "Bearer TOK")
        #expect(ws.value(forHTTPHeaderField: "x-t3-orchestration-protocol") == "2")
        #expect(transport.request("/api/orchestration/shell").url?.absoluteString == "http://127.0.0.1:4123/api/orchestration/shell")
    }
}
