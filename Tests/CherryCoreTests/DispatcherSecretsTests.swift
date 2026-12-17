import Foundation
import Testing
@testable import CherryCore

// CF-380: no token in any log. The engine masks its secrets (tokens from the environment, the T3 token, Keychain item names)
// with SecretMask in every event and card comment, so errors that quote them reach neither the event log nor stderr.

private let t3Token = "t3tok-7Qp2-invented-91xz"
private let ghToken = "ghp_inventedToken0123456789abcdef"
private let keychainItem = "cherry-invented-item-42"

/// T3 whose every call fails with an error that quotes its token.
private final class LeakyT3: T3Threads, @unchecked Sendable {
    func fail() -> FakeError { FakeError(message: "401 from T3: bearer \(t3Token) rejected") }
    func start(_ s: T3Start) async throws -> String { throw fail() }
    func send(_ thread: String, _ prompt: String) async throws { throw fail() }
    func status(_ thread: String) async throws -> T3Status { throw fail() }
    func read(_ thread: String) async throws -> String { throw fail() }
    func pending(_ thread: String) async throws -> [T3Pending] { throw fail() }
    func answer(_ thread: String, request: String, text: String) async throws { throw fail() }
    func stop(_ thread: String) async throws { throw fail() }
    func stop(_ thread: String, reason: String) async throws { throw fail() }
    func status(thread: String) async throws -> T3ThreadStatus { throw fail() }
    func availableModels() async throws -> [String: [String]] { throw fail() }
    func settle(_ thread: String) async throws { throw fail() }
    func limits() async throws -> [T3Limit] { throw fail() }
    func switchModel(_ thread: String, to pick: T3Pick) async throws { throw fail() }
    func models(_ thread: String) async throws -> T3Pick { throw fail() }
    func projects() async throws -> [T3Project] { throw fail() }
    func selfTest() async -> T3Health { .ok("1.0.0") }
}

/// Runs `work` with file descriptor 2 sent to a file, and returns what was written there.
private func capturingStderr(_ work: () async -> Void) async throws -> String {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("stderr-\(UUID().uuidString).txt")
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let file = try FileHandle(forWritingTo: url)
    fflush(stderr)
    let saved = dup(2)
    dup2(file.fileDescriptor, 2)
    await work()
    fflush(stderr)
    dup2(saved, 2); close(saved)
    try file.close()
    defer { try? FileManager.default.removeItem(at: url) }
    return try String(contentsOf: url, encoding: .utf8)
}

@Suite struct DispatcherSecretsTests {
    @Test("T47 the secrets come from the environment's tokens and the names given")
    func collected() {
        let s = DispatcherEngine.secrets(environment: ["GH_TOKEN": ghToken, "HOME": "/Users/someone", "SHLVL": "1", "OPENAI_API_KEY": "sk-invented-000",
                                                       "SHORT_TOKEN": "ab"], extra: [t3Token, keychainItem, ""])
        #expect(Set(s) == [ghToken, "sk-invented-000", t3Token, keychainItem])
    }

    @Test("T47 no token in any log")
    func noTokenInLogs() async throws {
        let secrets = DispatcherEngine.secrets(environment: ["GITHUB_TOKEN": ghToken, "PATH": "/usr/bin"], extra: [t3Token, keychainItem])
        let clock = FixedClock(flowStart), sink = EventSink(), store = FakeStateStore(), gh = FakeGitHub(), access = FakeAccess()
        gh.prDown = "HTTP 401 Bad credentials (Authorization: token \(ghToken))"
        access.missing = [.keychain(keychainItem, account: nil)]
        let board = FakeBoard(clock: clock, cards: [
            pilot("c1"),
            pilot("b1", list: .building),
            pilot("v1", list: .verifying),
            BoardCard(id: "a1", list: .toDo, title: "[Alpha] Needs a key", desc: "Type: build\nRepo: acme/pilot · Path: src\nNeeds access: keychain `\(keychainItem)`\nDepends on: none\n## Goal\nx"),
        ])
        var building = DispatcherCardRecord(shortLink: "b1", business: "Alpha", repo: "acme/pilot", startedAt: flowStart)
        building.phase = .building; building.builder = "T9"
        var ci = DispatcherCardRecord(shortLink: "v1", business: "Alpha", repo: "acme/pilot", startedAt: flowStart)
        ci.phase = .ci; ci.builder = "T8"; ci.pr = pilotPR
        var state = DispatcherState(); state.cards = ["b1": building, "v1": ci]
        store.data = try DispatcherState.encoder().encode(state)
        var engine = try DispatcherEngine(board: board, t3: LeakyT3(), gh: gh, access: access, config: flowConfig(), state: store,
                                          prompts: DispatcherPromptBook(), clock: clock, log: { e in
                                              sink.add(e)
                                              FileHandle.standardError.write(Data((e.jsonLine + "\n").utf8)) // as the agent logs
                                          }, secrets: secrets)

        let stderrText = try await capturingStderr {
            for _ in 0..<4 { await engine.tick(); clock.advance(1) }
        }
        let lines = sink.events.map(\.jsonLine)
        #expect(sink.events.contains { $0.error != nil }, "the tick was full of errors")
        #expect(lines.contains { $0.contains(secretMarker) }, "the errors quoted the secrets, masked")
        for secret in [t3Token, ghToken, keychainItem] {
            #expect(!lines.contains { $0.contains(secret) }, "event leaks \(secret.prefix(4))…")
            #expect(!stderrText.contains(secret), "stderr leaks \(secret.prefix(4))…")
            #expect(!board.notes.values.joined().contains { $0.text.contains(secret) }, "card comment leaks \(secret.prefix(4))…")
        }
    }
}
