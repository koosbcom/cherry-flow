import Foundation
import Testing
@testable import CherryCore

#if os(macOS) || os(Linux)
@Suite(.timeLimit(.minutes(1)))
struct ClaudeDriverTests {
    private let sessionID = "11111111-1111-4111-8111-111111111111"
    private let quotaText = "You've hit your limit"

    @Test func streamsAndRemembersSessionWithAnEnvironmentWithoutKeys() async throws {
        let cli = try FakeClaude("turn-doc")
        defer { cli.cleanUp() }
        let driver = cli.driver()
        let stream = try await driver.start(prompt: "Confira.", cwd: cli.root, model: "sonnet", effort: .high, access: .full)
        var events = stream.makeAsyncIterator()
        #expect(await events.next() == .sessionID(sessionID))
        #expect(await events.next() == .text("Vou conferir."))
        guard case .tool("Read", let summary) = await events.next() else {
            Issue.record("Expected the Read tool event")
            return
        }
        #expect(summary.contains("README.md"))
        #expect(await events.next() == .text("Encontrei o arquivo."))
        #expect(await events.next() == .turnEnded(isError: false, text: "Encontrei o arquivo."))

        let environment = try cli.contents("environment")
        #expect(!environment.contains("ANTHROPIC_API_KEY="))
        #expect(!environment.contains("ANTHROPIC_AUTH_TOKEN="))
        #expect(environment.contains("CLAUDE_CODE_RETRY_WATCHDOG=1"))
        #expect(try cli.contents("cwd") == "task-root")
        let arguments = try cli.contents("arguments")
        #expect(arguments.contains("-p\n--output-format\nstream-json\n--verbose\n"))
        #expect(arguments.contains("--model\nsonnet\n"))
        #expect(arguments.contains("--effort\nhigh\n"))
        #expect(arguments.contains("--permission-mode\nbypassPermissions\n"))
        #expect(arguments.contains("--disallowedTools\nAskUserQuestion\n"))
        #expect(arguments.contains("QUESTION:"))

        try await driver.send("Continue.")
        #expect(await events.next() == .sessionID(sessionID))
        #expect(try cli.contents("arguments").contains("--resume\n\(sessionID)\n"))
        #expect(try cli.contents("arguments").contains("Continue."))
        #expect(await events.next() == .text("Vou conferir."))
        #expect(await events.next() == .tool(name: "Read", summary: "README.md"))
        #expect(await events.next() == .text("Encontrei o arquivo."))
        #expect(await events.next() == .turnEnded(isError: false, text: "Encontrei o arquivo."))
    }

    @Test("S4 rejects a paid credential and signals the child")
    func refusesAPIKeySource() async throws {
        let cli = try FakeClaude("api-key-doc", waitForInterrupt: true)
        defer { cli.cleanUp() }
        let driver = cli.driver()
        let stream = try await driver.start(prompt: "Start.", cwd: cli.root, model: "", effort: .low, access: .full)
        var events = stream.makeAsyncIterator()
        guard case .error = await events.next() else {
            Issue.record("Expected a subscription error")
            return
        }
        #expect(await events.next() == nil)
        #expect(try cli.contents("signal") == "SIGINT")
    }

    @Test("S4 preserves the reset date and the error flag", arguments: [true, false])
    func reportsQuota(hasReset: Bool) async throws {
        let cli = try FakeClaude(hasReset ? "quota-doc" : "quota-no-reset-doc")
        defer { cli.cleanUp() }
        let driver = cli.driver()
        let stream = try await driver.start(prompt: "Start.", cwd: cli.root, model: "", effort: .low, access: .full)
        var events = stream.makeAsyncIterator()
        let date = hasReset ? Date(timeIntervalSince1970: 1_798_128_000) : nil
        #expect(await events.next() == .sessionID(sessionID))
        #expect(await events.next() == .quota(resetsAt: date))
        #expect(await events.next() == .turnEnded(isError: true, text: quotaText))
    }

    @Test("S3 asks a question and resumes the session with its answer")
    func answersOnNextTurn() async throws {
        let cli = try FakeClaude("question-doc")
        defer { cli.cleanUp() }
        let driver = cli.driver()
        let stream = try await driver.start(prompt: "Start.", cwd: cli.root, model: "", effort: .low, access: .full)
        var events = stream.makeAsyncIterator()
        #expect(await events.next() == .sessionID(sessionID))
        #expect(await events.next() == .text("Preciso de uma resposta."))
        guard case .question(let id, "Qual branch?", []) = await events.next() else {
            Issue.record("Expected the branch question")
            return
        }
        #expect(try cli.contents("arguments").contains("QUESTION:"))
        await #expect(throws: (any Error).self) { try await driver.answer(requestId: "other", text: "ignored") }
        try await driver.answer(requestId: id, text: "feature/exemplo")
        #expect(await events.next() == .turnEnded(isError: false, text: "Preciso de uma resposta."))
        #expect(await events.next() == .sessionID(sessionID))
        #expect(try cli.contents("arguments").contains("--resume\n\(sessionID)\n"))
        #expect(try cli.contents("arguments").contains("feature/exemplo"))
    }

    @Test("a read-only helper ends its turn whole, with no question that nobody can answer")
    func helperNeverAsks() async throws {
        let cli = try FakeClaude("question-doc")
        defer { cli.cleanUp() }
        let driver = cli.driver()
        let whole = "Preciso de uma resposta.\nQUESTION: Qual branch?"
        var events = try await driver.start(prompt: "Start.", cwd: cli.root, model: "", effort: .low, access: .readOnly).makeAsyncIterator()
        #expect(await events.next() == .sessionID(sessionID))
        #expect(await events.next() == .text(whole))
        #expect(await events.next() == .turnEnded(isError: false, text: whole))
        let arguments = try cli.contents("arguments")
        #expect(!arguments.contains("QUESTION:"))
        #expect(arguments.contains("--permission-mode\ndontAsk\n"))
        #expect(arguments.contains("--tools\n\(chatBuiltInTools.joined(separator: ","))\n"))
        #expect(arguments.contains("--allowedTools\n\(chatAllowedTools.joined(separator: ","))\n"))
        #expect(arguments.contains("--disallowedTools\n\((chatDisallowedTools + ["AskUserQuestion"]).joined(separator: ","))\n"))
    }

    @Test func answersAPersistedQuestionAfterReconnecting() async throws {
        let cli = try FakeClaude("turn-doc")
        defer { cli.cleanUp() }
        let driver = cli.driver()
        let stream = try await driver.resume(sessionID: sessionID, cwd: cli.root, model: "", effort: .low, access: .readOnly)
        try await driver.answer(requestId: "persisted-question", text: "Use main.")
        var events = stream.makeAsyncIterator()
        #expect(await events.next() == .sessionID(sessionID))
        #expect(await events.next() == .text("Vou conferir."))
        #expect(await events.next() == .tool(name: "Read", summary: "README.md"))
        #expect(await events.next() == .text("Encontrei o arquivo."))
        #expect(await events.next() == .turnEnded(isError: false, text: "Encontrei o arquivo."))
        let arguments = try cli.contents("arguments")
        #expect(arguments.contains("--resume\n\(sessionID)\n"))
        #expect(arguments.contains("Use main."))
        await #expect(throws: (any Error).self) {
            try await driver.answer(requestId: "persisted-question", text: "duplicate")
        }
    }

    @Test("S3 interrupt sends SIGINT")
    func interrupts() async throws {
        let cli = try FakeClaude("turn-doc", waitForInterrupt: true)
        defer { cli.cleanUp() }
        let driver = cli.driver()
        let stream = try await driver.resume(sessionID: sessionID, cwd: cli.root, model: "", effort: .low, access: .full)
        try await driver.send("Continue.")
        var events = stream.makeAsyncIterator()
        #expect(await events.next() == .sessionID(sessionID))
        await driver.interrupt()
        #expect(await events.next() == .text("Vou conferir."))
        _ = await events.next()
        _ = await events.next()
        _ = await events.next()
        #expect(try cli.contents("signal") == "SIGINT")
        #expect(try cli.contents("arguments").contains("--resume\n\(sessionID)\n"))
    }

    @Test(arguments: ["version", "helper", "cwd", "api-key-login"])
    func refusesBeforeLaunchingTurn(reason: String) async throws {
        let cli = try FakeClaude(
            "turn-doc", version: reason == "version" ? "2.1.347" : "2.1.348",
            authMethod: reason == "api-key-login" ? "api_key" : "claude.ai"
        )
        defer { cli.cleanUp() }
        var cwd = cli.root
        if reason == "helper" {
            let settings = cli.root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: false)
            try Data(#"{"apiKeyHelper":"invented-helper"}"#.utf8).write(to: settings.appendingPathComponent("settings.json"))
        } else if reason == "cwd" {
            cwd = cwd.appendingPathComponent("missing")
        }
        let driver = cli.driver()
        await #expect(throws: (any Error).self) {
            try await driver.start(prompt: "Start.", cwd: cwd, model: "", effort: .low, access: .full)
        }
        #expect(!FileManager.default.fileExists(atPath: cli.root.appendingPathComponent("arguments").path))
    }

    private struct FakeClaude {
        let root: URL

        init(
            _ fixture: String, waitForInterrupt: Bool = false, version: String = "2.1.348", authMethod: String = "claude.ai"
        ) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let git = ProcessRunner().run(["git", "init", "-q"], in: root)
            try #require(git.status == 0)
            let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/claude-stream/\(fixture).jsonl")
            try FileManager.default.copyItem(at: source, to: root.appendingPathComponent("events.jsonl"))
            let script = """
            #!/bin/sh
            if [ "$1" = --version ]; then
                printf '%s\\n' '\(version) (Claude Code)'
                exit 0
            fi
            if [ "$1" = auth ]; then
                # What Claude Code 2.1.358 answers when a host says it manages the provider: the subscription login is ignored.
                if [ -n "${CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST:-}" ]; then
                    printf '%s\\n' '{"loggedIn":false,"authMethod":"none"}'
                    exit 0
                fi
                printf '%s\\n' '{"loggedIn":true,"authMethod":"\(authMethod)"}'
                exit 0
            fi
            trap 'printf SIGINT > "$HOME/signal"; exit 130' INT
            printf '%s\\n' "$@" > "$HOME/arguments"
            /usr/bin/env > "$HOME/environment"
            if [ . -ef "$HOME" ]; then printf task-root > "$HOME/cwd"; fi
            /bin/cat "$HOME/events.jsonl"
            if [ "\(waitForInterrupt)" = true ]; then
                tick=0; while [ "$tick" -lt 60 ]; do /bin/sleep 1; tick=$((tick + 1)); done
                exit 99
            fi
            """
            let executable = root.appendingPathComponent("claude")
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func driver() -> any AgentDriver {
            ClaudeDriver(executable: root.appendingPathComponent("claude").path, environment: [
                "HOME": root.path,
                "ANTHROPIC_API_KEY": "sk-inventada",
                "ANTHROPIC_AUTH_TOKEN": "inventado",
            ])
        }

        func contents(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
#endif
