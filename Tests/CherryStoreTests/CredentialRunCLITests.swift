import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-305: `cherry-flow run` reads the card through CherryAgent and hands the command to the spawner. Every sample is invented.

/// Records what it was asked to run and returns 7; runs nothing.
private final class FakeSpawner: MaskedSpawner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(args: [String], env: [String: String], secrets: [String])] = []
    var calls: [(args: [String], env: [String: String], secrets: [String])] { lock.withLock { _calls } }
    func spawn(_ args: [String], env: [String: String], secrets: [String], stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void) -> Int32 {
        lock.withLock { _calls.append((args, env, secrets)) }
        stdout(Data("ran\n".utf8))
        return 7
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var _seen: [String] = []
    var seen: [String] { lock.withLock { _seen } }
    func add(_ s: String) { lock.withLock { _seen.append(s) } }
}

@Suite struct CredentialRunCLITests {
    private let value = "cli-s3cr3t-55"

    private func index() throws -> CredentialIndex {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf305-cli-\(UUID().uuidString)")
        let index = CredentialIndex(url: credentialIndexURL(home: dir))
        try index.save(project: "Orchard", names: ["API_TESTE", "OUTRA"])
        return index
    }

    /// CherryAgent's answers for one card, CF-1, in `list`.
    private func agent(list: String = "Doing", seen: Calls) -> AgentCall {
        { method, target, _ in
            seen.add("\(method) \(target)")
            switch target {
            case "/1/cards/CF-1":
                return (200, Data(#"{"id":"CF-1","name":"[Orchard] Pick apples","closed":false,"shortLink":"CF-1","list":{"id":"l2","name":"\#(list)"}}"#.utf8))
            case "/1/boards/cherryflow/lists":
                return (200, Data(#"[{"id":"l2","name":"\#(list)","cards":[{"id":"CF-1","name":"[Orchard] Pick apples","desc":"Repo: acme/orchard\nNeeds access: API_TESTE"}]}]"#.utf8))
            default:
                return (404, Data(#"{"error":"No card."}"#.utf8))
            }
        }
    }

    private func vault() throws -> MemoryCredentialVault {
        let v = MemoryCredentialVault()
        try v.save(project: "Orchard", name: "API_TESTE", value: value)
        try v.save(project: "Orchard", name: "OUTRA", value: "other-77")
        return v
    }

    @Test("T9 CLI determinística") func deterministic() throws {
        let seen = Calls(), spawner = FakeSpawner()
        var out = Data(), err = Data()
        let code = runCredentialCommand(["run", "--card", "CF-1", "--", "true"], call: agent(seen: seen), vault: try vault(), index: try index(),
                                        baseEnv: ["PATH": "/usr/bin:/bin", "OUTRA": "stale", "API_TESTE": "velho"], spawner: spawner,
                                        stdout: { out.append($0) }, stderr: { err.append($0) })
        #expect(code == 7)
        #expect(seen.seen == ["GET /1/cards/CF-1", "GET /1/boards/cherryflow/lists"])
        #expect(spawner.calls.count == 1)
        #expect(spawner.calls.first?.args == ["true"])
        #expect(spawner.calls.first?.env == ["PATH": "/usr/bin:/bin", "API_TESTE": value])
        #expect(spawner.calls.first?.secrets == [value])
        #expect(String(decoding: out, as: UTF8.self) == "ran\n" && err.isEmpty)
    }

    @Test("T9 sem -- devolve 2") func wrongUse() throws {
        let seen = Calls(), spawner = FakeSpawner()
        var err = Data()
        for args in [["run", "--card", "CF-1", "true"], ["run", "--card", "CF-1", "--"], ["run", "--", "true"], ["run", "--card", "--", "true"]] {
            let code = runCredentialCommand(args, call: agent(seen: seen), vault: try vault(), index: try index(), baseEnv: [:], spawner: spawner,
                                            stdout: { _ in }, stderr: { err.append($0) })
            #expect(code == 2, "\(args)")
        }
        #expect(spawner.calls.isEmpty && seen.seen.isEmpty)
        let usage = String(decoding: err, as: UTF8.self)
        #expect(usage.contains("usage: cherry-flow run --card CF-ID -- COMMAND"))
        #expect(usage.contains("nothing stops the command from sending a value to any host"))
    }

    @Test("T8 fora de Doing pela CLI") func notDoing() throws {
        let seen = Calls(), spawner = FakeSpawner()
        var err = Data()
        let code = runCredentialCommand(["run", "--card", "CF-1", "--", "true"], call: agent(list: "To Do", seen: seen), vault: try vault(), index: try index(),
                                        baseEnv: [:], spawner: spawner, stdout: { _ in }, stderr: { err.append($0) })
        #expect(code == 3 && spawner.calls.isEmpty)
        #expect(String(decoding: err, as: UTF8.self) == "Credentials go only to a card in Doing; this one is in To Do. Nothing ran.\n")
    }

    @Test("no CherryAgent, nothing runs") func agentDown() throws {
        let spawner = FakeSpawner()
        let code = runCredentialCommand(["run", "--card", "CF-1", "--", "true"], call: { _, _, _ in nil }, vault: try vault(), index: try index(),
                                        baseEnv: [:], spawner: spawner, stdout: { _ in }, stderr: { _ in })
        #expect(code == 1 && spawner.calls.isEmpty)
    }

    @Test("an unknown card runs nothing") func unknownCard() throws {
        let seen = Calls(), spawner = FakeSpawner()
        var err = Data()
        let code = runCredentialCommand(["run", "--card", "CF-9", "--", "true"], call: agent(seen: seen), vault: try vault(), index: try index(),
                                        baseEnv: [:], spawner: spawner, stdout: { _ in }, stderr: { err.append($0) })
        #expect(code == 1 && spawner.calls.isEmpty)
        #expect(String(decoding: err, as: UTF8.self) == "No card.\n")
    }
}
