import Foundation
import Testing
@testable import CherryCore

@Suite(.timeLimit(.minutes(1))) struct AntigravityDriverTests {
    @Test func initializesBeforeCreatingAndPrompting() async throws {
        #expect(agentDriver(for: .antigravity) is AntigravityDriver)
        let agy = try FakeAgy("marker")
        let driver = agy.driver()
        let events = try await agy.start(driver)
        let result = await collect(events) { if case .question = $0 { true } else { false } }
        #expect(result == [
            .sessionID("sample-session"), .text("Pick a shape.\nQUES"),
            .text("TION: Circle or square?\n\n"), .turnEnded(isError: false, text: "Pick a shape.\nQUESTION: Circle or square?\n\n"),
            .question(id: "agy-marker-3", text: "Circle or square?", options: []),
        ])
        let calls = try agy.calls()
        #expect(calls.compactMap { $0["method"] as? String } == ["initialize", "session/new", "session/prompt"])
        let create = try #require(calls.dropFirst().first?["params"] as? [String: Any])
        #expect(create["cwd"] as? String == agy.cwd.path)
        let prompt = try #require(calls.dropFirst(2).first?["params"] as? [String: Any])
        #expect(prompt["sessionId"] as? String == "sample-session")
        #expect((prompt["prompt"] as? [[String: String]])?.contains { $0["text"]?.contains("QUESTION:") == true } == true)

        try await driver.answer(requestId: "agy-marker-3", text: "Circle")
        let allCalls = try await agy.calls(count: 4)
        let answer = try #require(allCalls.last?["params"] as? [String: Any])
        #expect(answer["sessionId"] as? String == "sample-session")
        #expect((answer["prompt"] as? [[String: String]])?.contains { $0["text"] == "Circle" } == true)
    }

    @Test("a read-only helper is not told to ask and its marker is plain text")
    func helperNeverAsks() async throws {
        let agy = try FakeAgy("marker")
        let driver = agy.driver()
        defer { withExtendedLifetime(driver) {} }
        let events = try await driver.start(prompt: "Pick a shape", cwd: agy.cwd, model: "", effort: .low, access: .readOnly)
        let result = await collect(events, until: isTurnEnd)
        #expect(result.last == .turnEnded(isError: false, text: "Pick a shape.\nQUESTION: Circle or square?\n\n"))
        let prompt = try #require(agy.calls().last { $0["method"] as? String == "session/prompt" }?["params"] as? [String: Any])
        #expect((prompt["prompt"] as? [[String: String]])?.contains { $0["text"]?.contains("QUESTION:") == true } == false)
        // A pending question would refuse this.
        try await driver.send("Continue")
    }

    @Test func streamsToolUpdatesAndIgnoresMarkersBeforeTheFinalLine() async throws {
        let agy = try FakeAgy("tools")
        let driver = agy.driver()
        defer { withExtendedLifetime(driver) {} }
        let result = await collect(try await agy.start(driver)) { _ in false }
        let message = "QUESTION: This is an example.\nEnd of example."
        #expect(result == [
            .sessionID("sample-session"), .tool(name: "Read sample", summary: "pending"),
            .tool(name: "Read sample", summary: "completed"), .text(message), .turnEnded(isError: false, text: message),
        ])
    }

    @Test func appliesAdvertisedModelAndEffortBeforePrompting() async throws {
        let agy = try FakeAgy("config")
        let driver = agy.driver()
        defer { withExtendedLifetime(driver) {} }
        let events = try await driver.start(prompt: "Pick a shape", cwd: agy.cwd, model: "example-model", effort: .high, access: .full)
        let result = await collect(events, until: isTurnEnd)
        #expect(result.last == .turnEnded(isError: false, text: ""))
        let calls = try agy.calls()
        #expect(calls.compactMap { $0["method"] as? String } == [
            "initialize", "session/new", "session/set_config_option", "session/set_config_option", "session/prompt",
        ])
        let settings = calls.compactMap { $0["params"] as? [String: String] }
        #expect(settings.contains(["sessionId": "sample-session", "configId": "model", "value": "example-model"]))
        #expect(settings.contains(["sessionId": "sample-session", "configId": "thought_level", "value": "high"]))
    }

    @Test("S3 permissions respect agent access", arguments: [AgentAccess.full, .readOnly])
    func permission(access: AgentAccess) async throws {
        let agy = try FakeAgy("permission")
        let driver = agy.driver()
        defer { withExtendedLifetime(driver) {} }
        let result = await collect(try await agy.start(driver, access: access), until: isTurnEnd)
        #expect(result.contains { if case .tool(name: "Run a sample tool", summary: _) = $0 { true } else { false } })
        let calls = try agy.calls()
        let reply = try #require(calls.last)
        let outcome = (reply["result"] as? [String: [String: String]])?["outcome"]
        #expect(reply["id"] as? String == "permission-1")
        #expect(outcome == ["outcome": "selected", "optionId": access == .full ? "permit" : "deny"])
    }

    @Test func answersNativeQuestionOnOriginalRequest() async throws {
        let agy = try FakeAgy("native")
        let driver = agy.driver()
        let events = try await agy.start(driver)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .sessionID("sample-session"))
        #expect(await iterator.next() == .question(id: "701", text: "Circle or square?", options: ["Circle", "Square"]))
        try await driver.answer(requestId: "701", text: "Square")
        #expect(await iterator.next() == .turnEnded(isError: false, text: ""))
        let reply = try #require(agy.calls().last)
        #expect(reply["id"] as? Int == 701)
        #expect(reply["result"] as? [String: String] == ["answer": "Square"])
    }

    @Test("S3 cancel first, then SIGINT only if the prompt stays active", arguments: [false, true])
    func interrupt(cooperative: Bool) async throws {
        let agy = try FakeAgy(cooperative ? "cancel" : "interrupt")
        let driver = agy.driver()
        let events = try await agy.start(driver)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .sessionID("sample-session"))
        #expect(await iterator.next() == .text("Working"))
        await driver.interrupt()
        #expect(await iterator.next() == .turnEnded(isError: false, text: "Working"))
        if cooperative { try await Task.sleep(for: .milliseconds(150)) }
        let wire = try await agy.wire(waitForSignal: !cooperative)
        #expect(wire.contains("\"method\":\"session/cancel\""))
        #expect(wire.contains("sigint") == !cooperative)
        #expect(try agy.calls().last?["params"] as? [String: String] == ["sessionId": "sample-session"])
    }

    @Test("S4 quota error queries usage with the key removed")
    func quota() async throws {
        let agy = try FakeAgy("quota")
        let json = try String(contentsOf: fixtures.appendingPathComponent("usage-1.6.4.json"), encoding: .utf8)
        let resets = try #require(ISO8601DateFormatter().date(from: "2026-12-24T16:00:00Z"))
        let parsed = try #require(agyQuota(usageJSON: json))
        #expect(parsed.windows.map(\.remainingFraction) == [0.25, 0])
        #expect(parsed.resetsAt == resets)

        let driver = agy.driver()
        defer { withExtendedLifetime(driver) {} }
        let result = await collect(try await agy.start(driver), until: isTurnEnd)
        #expect(result.contains(.quota(resetsAt: resets)))
        #expect(result.contains { if case .turnEnded(isError: true, text: _) = $0 { true } else { false } })
        #expect(try String(contentsOf: agy.cwd.appendingPathComponent("acp-env"), encoding: .utf8) == "\n")
        #expect(try String(contentsOf: agy.cwd.appendingPathComponent("usage-env"), encoding: .utf8) == "\n")
    }

    @Test("S4 Gemini provider settings stop the CLI from starting")
    func rejectsGeminiSettings() async throws {
        let agy = try FakeAgy("quota")
        let settings = agy.cwd.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"modelProvider":"gemini"}"#.utf8).write(to: settings)
        let result = await collect(try await agy.start(agy.driver())) { _ in false }
        #expect(result.count == 1)
        #expect(result.contains { if case .error(let message) = $0 { message.contains("Gemini") } else { false } })
        #expect(!FileManager.default.fileExists(atPath: agy.cwd.appendingPathComponent("acp-env").path))
    }

    @Test(arguments: [false, true])
    func resumesWithLoadOrNewSessionAndRecap(load: Bool) async throws {
        let agy = try FakeAgy(load ? "load" : "fallback")
        let driver = agy.driver(recentMessages: ["User: Pick a shape", "Agent: Circle"])
        let events = try await driver.resume(sessionID: "old-session", cwd: agy.cwd, model: "", effort: .low, access: .full)
        let result = await collect(events) { if case .sessionID = $0 { true } else { false } }
        #expect(result.last == .sessionID(load ? "old-session" : "sample-session"))
        try await driver.send("Continue")
        let calls = try await agy.calls(count: 3)
        #expect(calls.compactMap { $0["method"] as? String } == ["initialize", load ? "session/load" : "session/new", "session/prompt"])
        let prompt = (calls.last?["params"] as? [String: Any])?["prompt"] as? [[String: String]]
        #expect(prompt?.contains { $0["text"]?.contains("Agent: Circle") == true } == !load)
    }
}

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/agy-acp")

private func isTurnEnd(_ event: AgentEvent) -> Bool {
    if case .turnEnded = event { true } else { false }
}

private func collect(_ stream: AsyncStream<AgentEvent>, until done: (AgentEvent) -> Bool) async -> [AgentEvent] {
    var events: [AgentEvent] = []
    for await event in stream {
        events.append(event)
        if done(event) { break }
    }
    return events
}

private final class FakeAgy {
    let cwd: URL
    let scenario: String

    init(_ scenario: String) throws {
        self.scenario = scenario
        cwd = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: cwd) }

    func driver(recentMessages: [String] = []) -> AntigravityDriver {
        AntigravityDriver(
            executable: fixtures.appendingPathComponent("fake-agy.sh").path,
            environment: ["HOME": cwd.path, "PATH": "/bin:/usr/bin", "SCENARIO": scenario, "GEMINI_API_KEY": "invented"],
            interruptTimeout: .milliseconds(80), recentMessages: recentMessages
        )
    }

    func start(_ driver: AntigravityDriver, access: AgentAccess = .full) async throws -> AsyncStream<AgentEvent> {
        try await driver.start(prompt: "Pick a shape", cwd: cwd, model: "", effort: .low, access: access)
    }

    func calls() throws -> [[String: Any]] {
        let wire = try String(contentsOf: cwd.appendingPathComponent("wire"), encoding: .utf8)
        return try wire.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    func calls(count: Int) async throws -> [[String: Any]] {
        for _ in 0..<100 {
            if let calls = try? calls(), calls.count >= count { return calls }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try calls()
    }

    func wire(waitForSignal: Bool) async throws -> String {
        let url = cwd.appendingPathComponent("wire")
        for _ in 0..<100 {
            let wire = try String(contentsOf: url, encoding: .utf8)
            if !waitForSignal || wire.contains("sigint") { return wire }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
}
