import Foundation
import Testing
@testable import CherryCore

@Suite(.timeLimit(.minutes(1))) struct CodexDriverTests {
    @Test func handshakeStartsThreadAndStreamsTheTurn() async throws {
        #expect(agentDriver(for: .codex) is CodexDriver)
        let fake = try FakeCodex("stream")
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        #expect(await events.next() == .sessionID("sample-thread"))
        #expect(await events.next() == .text("Working"))
        #expect(await events.next() == .turnEnded(isError: false, text: "Working"))
        let calls = try fake.calls()
        #expect(calls.compactMap { $0["method"] as? String } == [
            "initialize", "initialized", "account/read", "thread/start", "turn/start",
        ])
        #expect(calls[1]["id"] == nil)
        let thread = try #require(calls[3]["params"] as? [String: Any])
        #expect(thread["cwd"] as? String == fake.cwd.path)
        #expect(thread["model"] == nil)
        #expect(thread["approvalPolicy"] as? String == "never")
        #expect(thread["sandbox"] as? String == "workspace-write")
        #expect((thread["config"] as? [String: Bool])?["features.default_mode_request_user_input"] == true)
    }

    @Test("S3 native question answers use the original wire ID", arguments: [false, true])
    func answerNativeRequest(multiple: Bool) async throws {
        let fake = try FakeCodex(multiple ? "native-multiple" : "native")
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        #expect(await events.next() == .sessionID("sample-thread"))
        guard case .question(let id, let text, let options) = await events.next() else {
            Issue.record("Expected a native question")
            return
        }
        #expect(text == "Circle or square?")
        #expect(options == ["Circle", "Square"])
        try await driver.answer(requestId: id, text: "Square")
        if multiple {
            guard case .question(let secondID, let secondText, _) = await events.next() else {
                Issue.record("Expected the second question")
                return
            }
            #expect(secondText == "Which color?")
            try await driver.answer(requestId: secondID, text: "Blue")
        }
        #expect(await events.next() == .turnEnded(isError: false, text: ""))
        let reply = try #require(fake.calls().last)
        if multiple {
            #expect(reply["id"] as? Int == 701)
        } else {
            #expect(reply["id"] as? String == "ask-1")
        }
        let result = try #require(reply["result"] as? [String: [String: [String: [String]]]])
        #expect(result["answers"]?["shape"]?["answers"] == ["Square"])
        #expect(result["answers"]?["color"]?["answers"] == (multiple ? ["Blue"] : nil))
    }

    @Test("S3 older Codex asks on the final line and gets an answer in a new turn")
    func answerMarker() async throws {
        let fake = try FakeCodex("marker")
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        _ = await events.next()
        #expect(await events.next() == .text("Pick a shape.\nQUES"))
        #expect(await events.next() == .text("TION: Circle or square?\n\n"))
        #expect(await events.next() == .turnEnded(isError: false, text: "Pick a shape.\nQUESTION: Circle or square?\n\n"))
        guard case .question(let id, let question, _) = await events.next() else {
            Issue.record("Expected the final-line question")
            return
        }
        #expect(question == "Circle or square?")
        try await driver.answer(requestId: id, text: "Circle")
        #expect(await events.next() == .text("Working"))
        #expect(await events.next() == .turnEnded(isError: false, text: "Working"))
        let calls = try fake.calls()
        let thread = try #require(calls[3]["params"] as? [String: Any])
        #expect((thread["developerInstructions"] as? String)?.contains("QUESTION: <question>") == true)
        let answer = try #require(calls.last?["params"] as? [String: Any])
        #expect(calls.last?["method"] as? String == "turn/start")
        #expect(answer["threadId"] as? String == "sample-thread")
        #expect((answer["input"] as? [[String: Any]])?.first?["text"] as? String == "Circle")
    }

    @Test("a read-only helper is not told to ask and its marker is plain text")
    func helperNeverAsks() async throws {
        let fake = try FakeCodex("marker")
        let driver = fake.driver()
        var events = try await fake.start(driver, access: .readOnly).makeAsyncIterator()
        for _ in 0..<3 { _ = await events.next() }
        #expect(await events.next() == .turnEnded(isError: false, text: "Pick a shape.\nQUESTION: Circle or square?\n\n"))
        let thread = try #require(fake.calls()[3]["params"] as? [String: Any])
        #expect(thread["developerInstructions"] == nil && thread["config"] == nil)
        // A pending question would refuse this.
        try await driver.send("Continue")
        #expect(await events.next() == .text("Working"))
    }

    @Test(arguments: ["marker-middle", "marker-earlier-item"])
    func ignoresMarkersOutsideTheFinalAssistantLine(scenario: String) async throws {
        let fake = try FakeCodex(scenario)
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        for _ in 0..<5 { _ = await events.next() }
        try await driver.send("Continue")
        #expect(await events.next() == .text("Working"))
    }

    @Test("a new message in the same turn starts on its own line, so a reviewer's first F line is read")
    func separatesMessagesOfOneTurn() async throws {
        let fake = try FakeCodex("two-messages")
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        #expect(await events.next() == .sessionID("sample-thread"))
        #expect(await events.next() == .text("Checks done."))
        #expect(await events.next() == .text("\n\nF1: "))
        #expect(await events.next() == .text("FIXED"))
        #expect(await events.next() == .turnEnded(isError: false, text: "Checks done.\n\nF1: FIXED"))
    }

    @Test("S3 interrupts the running turn and falls back to SIGINT on timeout", arguments: [false, true])
    func interruptsActiveTurn(signal: Bool) async throws {
        let fake = try FakeCodex(signal ? "signal" : "interrupt")
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        _ = await events.next()
        #expect(await events.next() == .text("Working"))
        await driver.interrupt()
        #expect(await events.next() == .turnEnded(isError: false, text: "Working"))
        let calls = try fake.calls()
        let interrupt = try #require(calls.first { $0["method"] as? String == "turn/interrupt" })
        #expect(interrupt["params"] as? [String: String] == ["threadId": "sample-thread", "turnId": "sample-turn"])
        #expect(calls.contains { $0["signal"] as? String == "SIGINT" } == signal)
    }

    @Test("S4 removes API keys and rejects API-key login before any thread")
    func rejectsAPIKeyLogin() async throws {
        let fake = try FakeCodex("api-key")
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        guard case .error(let message) = await events.next() else {
            Issue.record("Expected an authentication error")
            return
        }
        #expect(message.contains("API key"))
        #expect(await events.next() == nil)
        #expect(try fake.calls().compactMap { $0["method"] as? String } == ["initialize", "initialized", "account/read"])
        let recorded = try Data(contentsOf: fake.cwd.appendingPathComponent("environment.json"))
        #expect(try JSONDecoder().decode([String: Bool].self, from: recorded) == ["OPENAI_API_KEY": false, "CODEX_API_KEY": false])
    }

    @Test("S4 reads the subscription reset time when available", arguments: ["quota", "quota-no-date", "quota-no-reply"])
    func reportsQuota(scenario: String) async throws {
        let fake = try FakeCodex(scenario)
        let driver = fake.driver()
        var events = try await fake.start(driver).makeAsyncIterator()
        _ = await events.next()
        let reset = scenario == "quota" ? Date(timeIntervalSince1970: 1_730_947_200) : nil
        #expect(await events.next() == .quota(resetsAt: reset))
        #expect(await events.next() == .turnEnded(isError: true, text: "Usage limit reached"))
        #expect(try fake.calls().last?["method"] as? String == "account/rateLimits/read")
    }

    @Test(arguments: [AgentAccess.full, .readOnly])
    func reportsAndAnswersPermissionRequests(access: AgentAccess) async throws {
        let fake = try FakeCodex("permission")
        let driver = fake.driver()
        var events = try await fake.start(driver, access: access).makeAsyncIterator()
        _ = await events.next()
        guard case .tool = await events.next() else {
            Issue.record("Expected an approval tool event")
            return
        }
        #expect(await events.next() == .turnEnded(isError: false, text: ""))
        let calls = try fake.calls()
        let thread = try #require(calls[3]["params"] as? [String: Any])
        #expect(thread["sandbox"] as? String == (access == .full ? "workspace-write" : "read-only"))
        let response = try #require(calls.last?["result"] as? [String: Any])
        let granted = try #require(response["permissions"] as? [String: Any])
        #expect(granted.isEmpty == (access == .readOnly))
        if access == .full {
            #expect(granted["network"] == nil)
            let write = try #require((granted["fileSystem"] as? [String: [String]])?["write"])
            #expect(write.count == 1)
            let path = try #require(write.first)
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().resolvingSymlinksInPath()
            #expect(parent.path == fake.cwd.resolvingSymlinksInPath().path)
        }
    }

    @Test func resumesSavedThreadAndWaitsForTheNextMessage() async throws {
        let fake = try FakeCodex("stream")
        let driver = fake.driver()
        let stream = try await driver.resume(sessionID: "sample-thread", cwd: fake.cwd, model: "example-model", effort: .high, access: .readOnly)
        var events = stream.makeAsyncIterator()
        #expect(await events.next() == .sessionID("sample-thread"))
        let calls = try fake.calls()
        #expect(calls.compactMap { $0["method"] as? String } == ["initialize", "initialized", "account/read", "thread/resume"])
        let resume = try #require(calls.last?["params"] as? [String: Any])
        #expect(resume["threadId"] as? String == "sample-thread")
        #expect(resume["model"] as? String == "example-model")
        try await driver.send("Continue")
        #expect(await events.next() == .text("Working"))
        let nextTurn = try #require(fake.calls().last?["params"] as? [String: Any])
        #expect(nextTurn["effort"] as? String == "high")
    }
}

private final class FakeCodex {
    let cwd: URL
    let scenario: String

    init(_ scenario: String) throws {
        self.scenario = scenario
        cwd = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: cwd) }

    func driver() -> CodexDriver {
        let executable = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/codex-app-server/fake-codex.sh")
        return CodexDriver(
            executable: executable.path,
            environment: [
                "PATH": "/usr/bin:/bin:/usr/local/bin", "CODEX_TEST_SCENARIO": scenario,
                "OPENAI_API_KEY": "invented-openai", "CODEX_API_KEY": "invented-codex",
            ],
            requestTimeout: .milliseconds(250)
        )
    }

    func start(_ driver: CodexDriver, access: AgentAccess = .full) async throws -> AsyncStream<AgentEvent> {
        try await driver.start(prompt: "Pick a shape", cwd: cwd, model: "default", effort: .medium, access: access)
    }

    func calls() throws -> [[String: Any]] {
        let path = cwd.appendingPathComponent("calls.jsonl")
        return try String(contentsOf: path, encoding: .utf8).split(whereSeparator: \.isNewline).map { line in
            try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }
}
