import Foundation
import Synchronization
import Testing
@testable import CherryCore

@Suite struct ThreadRouteTests {
    private let t3 = T3ThreadCommand(node: "/tools/node", t3ctl: "/tools/t3ctl")
    private let legacy = "9f1c-legacy"

    @Test("S5 only cf- ids use CherryAgent") func engine() {
        #expect(threadEngine("cf-x") == .native)
        #expect(threadEngine("9f1c…") == .t3)
        #expect(threadEngine("CF-x") == .t3)
    }

    @Test("S5 send-back sends the same text through either engine") func sendBack() async throws {
        let native = FakeNativeThreadClient(), runner = FakeRunner()
        let prompt = "Please fix the tests.\nObrigado!"
        _ = try await threadAction(.send(prompt), thread: "cf-abc", native: native, runner: runner, t3: nil)
        #expect(await native.calls == [.send("cf-abc", prompt)])
        #expect(runner.calls.isEmpty)

        _ = try await threadAction(.send(prompt), thread: legacy, native: native, runner: runner, t3: t3)
        let args = try #require(runner.calls.first)
        #expect(Array(args.dropLast()) == ["/tools/node", "/tools/t3ctl", "send", "--thread", legacy, "--prompt-file"])
        #expect(runner.prompt == prompt)
        let promptFile = try #require(args.last)
        #expect(!FileManager.default.fileExists(atPath: promptFile))
        #expect(await native.calls == [.send("cf-abc", prompt)])
    }

    @Test("S5 delivery stops the builder and confirms its state") func delivered() async throws {
        let native = FakeNativeThreadClient(), runner = FakeRunner(output: #"{"state":"idle"}"#)
        let stopped = try await stopAndConfirmThread("cf-abc", native: native, runner: runner, t3: nil, attempts: 1)
        #expect(stopped)
        #expect(await native.calls == [.stop("cf-abc"), .status("cf-abc")])
        #expect(runner.calls.isEmpty)

        let legacyStopped = try await stopAndConfirmThread(legacy, native: native, runner: runner, t3: t3, attempts: 1)
        #expect(legacyStopped)
        #expect(runner.calls == [
            ["/tools/node", "/tools/t3ctl", "stop", "--thread", legacy, "--reason", "Cherry Flow: card marked delivered"],
            ["/tools/node", "/tools/t3ctl", "status", "--thread", legacy, "--json"]
        ])
        #expect(await native.calls == [.stop("cf-abc"), .status("cf-abc")])
    }

    @Test("Delivery reports the quota error when stop was not confirmed") func quotaError() async {
        let message = "usage limit reached"
        let native = FakeNativeThreadClient(state: .init(state: "error", settled: false, lastError: message))
        let runner = FakeRunner()
        await #expect(throws: ThreadRouteProblem(message: message)) {
            _ = try await stopAndConfirmThread("cf-abc", native: native, runner: runner, t3: nil, attempts: 1)
        }
        #expect(await native.calls == [.stop("cf-abc"), .status("cf-abc")])
        #expect(runner.calls.isEmpty)
    }

    @Test("An already settled native builder is confirmed stopped") func settled() async throws {
        let native = FakeNativeThreadClient(state: .init(state: "idle", settled: true, lastError: nil))
        let stopped = try await stopAndConfirmThread("cf-abc", native: native, runner: FakeRunner(), t3: nil, attempts: 1)
        #expect(stopped)
        #expect(await native.calls == [.stop("cf-abc"), .status("cf-abc")])
    }

    @Test("S5 settle uses the engine of the decision thread") func settle() async throws {
        let native = FakeNativeThreadClient(), runner = FakeRunner()
        _ = try await threadAction(.settle, thread: "cf-abc", native: native, runner: runner, t3: nil)
        #expect(runner.calls.isEmpty)
        _ = try await threadAction(.settle, thread: legacy, native: native, runner: runner, t3: t3)
        #expect(runner.calls == [["/tools/node", "/tools/t3ctl", "settle", "--thread", legacy]])
        #expect(await native.calls == [.settle("cf-abc")])
    }

    @Test("S5 chat reads the builder model through the matching engine") func model() async throws {
        let native = FakeNativeThreadClient()
        let runner = FakeRunner(output: #"note: {"instanceId":"claudeCode","model":"sonnet"}"#)
        let selection = try await threadAction(.model, thread: "cf-abc", native: native, runner: runner, t3: nil)
        #expect(selection == .model(.init(provider: "codex", model: "gpt-example")))
        #expect(runner.calls.isEmpty)

        let t3Selection = try await threadAction(.model, thread: legacy, native: native, runner: runner, t3: t3)
        #expect(t3Selection == .model(.init(provider: "claudeCode", model: "sonnet")))
        #expect(runner.calls == [["/tools/node", "/tools/t3ctl", "model", "--thread", legacy]])
        #expect(await native.calls == [.model("cf-abc")])
    }

    @Test("Socket client uses the session routes and returns CherryAgent's error verbatim") func socketClient() async throws {
        let client = SocketNativeThreadClient { method, target, body in
            let session = "/agent/sessions/cf%2Dabc"
            switch (method, target) {
            case ("POST", session + "/send"):
                let payload = body.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
                #expect(payload == ["text": "Please fix this."])
                return (200, Data())
            case ("POST", session + "/stop"):
                return (200, Data())
            case ("GET", session):
                return (200, Data(#"{"state":"idle","lastError":null,"settled":false,"model":"gpt-example"}"#.utf8))
            case ("GET", session + "?model=1"):
                return (200, Data(#"{"instanceId":"instance","provider":"codex","model":"gpt-example"}"#.utf8))
            case ("POST", session + "/settle"):
                return (409, Data(#"{"error":"session is busy"}"#.utf8))
            default:
                Issue.record("Unexpected session request: \(method) \(target)")
                return nil
            }
        }
        try await client.send("cf-abc", text: "Please fix this.")
        try await client.stop("cf-abc")
        let status = try await client.status("cf-abc")
        #expect(status.state == "idle" && !status.settled && status.lastError == nil)
        let model = try await client.model("cf-abc")
        #expect(model == .init(provider: "codex", model: "gpt-example"))
        await #expect(throws: ThreadRouteProblem(message: "session is busy")) {
            try await client.settle("cf-abc")
        }
    }
}

private actor FakeNativeThreadClient: NativeThreadClient {
    enum Call: Equatable {
        case send(String, String), stop(String), status(String), settle(String), model(String)
    }

    private(set) var calls: [Call] = []
    let state: NativeThreadStatus

    init(state: NativeThreadStatus = .init(state: "idle", settled: false, lastError: nil)) {
        self.state = state
    }

    func send(_ thread: String, text: String) { calls.append(.send(thread, text)) }
    func stop(_ thread: String) { calls.append(.stop(thread)) }
    func status(_ thread: String) -> NativeThreadStatus {
        calls.append(.status(thread))
        return state
    }
    func settle(_ thread: String) { calls.append(.settle(thread)) }
    func model(_ thread: String) -> ThreadModel {
        calls.append(.model(thread))
        return .init(provider: "codex", model: "gpt-example")
    }
}

private final class FakeRunner: CommandRunner {
    private struct Record {
        var calls: [[String]] = []
        var prompt: String?
    }

    private let record = Mutex(Record())
    private let output: String
    var calls: [[String]] { record.withLock { $0.calls } }
    var prompt: String? { record.withLock { $0.prompt } }

    init(output: String = "") { self.output = output }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        record.withLock {
            $0.calls.append(args)
            if args.dropLast().last == "--prompt-file", let path = args.last {
                $0.prompt = try? String(contentsOfFile: path, encoding: .utf8)
            }
        }
        return CommandResult(status: 0, out: output, err: "")
    }
}
