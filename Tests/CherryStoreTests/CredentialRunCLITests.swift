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

    @Test("CF-309 CHERRY_FLOW_SOCKET leva a run ao socket dado, sem Keychain") func source() {
        let owner = URL(fileURLWithPath: "/Users/someone")
        let own = credentialRunSource(env: ["HOME": "/tmp/caller"], ownerHome: owner)
        #expect(own == CredentialRunSource(socket: "/Users/someone/Library/Application Support/Cherry Flow/agent.sock",
                                           index: credentialIndexURL(home: owner), keychain: true))
        let given = credentialRunSource(env: ["HOME": "/tmp/caller", "CHERRY_FLOW_SOCKET": "/tmp/caller/agent.sock"], ownerHome: owner)
        #expect(given == CredentialRunSource(socket: "/tmp/caller/agent.sock", index: credentialIndexURL(home: URL(fileURLWithPath: "/tmp/caller")), keychain: false, accountIndex: credentialIndexURL(home: owner)))
        #expect(credentialRunSource(env: ["CHERRY_FLOW_SOCKET": ""], ownerHome: owner).keychain)
        #expect(own.accountIndex == nil && given.accountIndex == credentialIndexURL(home: owner))
    }

    @Test("CF-309 F1 com CHERRY_FLOW_SOCKET os nomes do índice da conta saem do ambiente") func accountNamesLeave() throws {
        let owner = FileManager.default.temporaryDirectory.appendingPathComponent("cf309-owner-\(UUID().uuidString)")
        let caller = FileManager.default.temporaryDirectory.appendingPathComponent("cf309-caller-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: owner); try? FileManager.default.removeItem(at: caller) }
        try CredentialIndex(url: credentialIndexURL(home: owner)).save(project: "Orchard", names: ["API_TESTE"])
        // The caller's index leaves API_TESTE out; the account's index still takes it out of the environment.
        try CredentialIndex(url: credentialIndexURL(home: caller)).save(project: "Orchard", names: ["OUTRA"])
        let source = credentialRunSource(env: ["HOME": caller.path, "CHERRY_FLOW_SOCKET": "/tmp/none.sock"], ownerHome: owner)
        let base = ["PATH": "/usr/bin:/bin", "API_TESTE": value, "CHERRY_FLOW_SOCKET": "/tmp/none.sock"]
        let clean = try #require(credentialRunEnv(base, source: source))
        #expect(clean["API_TESTE"] == nil && clean["PATH"] == "/usr/bin:/bin")

        // Through the run: a card that asks for nothing never sees the inherited value.
        let seen = Calls(), spawner = FakeSpawner()
        let noAccess: AgentCall = { method, target, _ in
            seen.add("\(method) \(target)")
            if target == "/1/cards/CF-2" { return (200, Data(#"{"id":"CF-2","name":"[Orchard] Rename"}"#.utf8)) }
            return (200, Data(#"[{"id":"l2","name":"Doing","cards":[{"id":"CF-2","name":"[Orchard] Rename","desc":"Needs access: none"}]}]"#.utf8))
        }
        let code = runCredentialCommand(["run", "--card", "CF-2", "--", "true"], call: noAccess, vault: MemoryCredentialVault(),
                                        index: CredentialIndex(url: source.index), baseEnv: clean, spawner: spawner, stdout: { _ in }, stderr: { _ in })
        #expect(code == 7)
        #expect(spawner.calls.first?.env["API_TESTE"] == nil)

        // An account index that cannot be read runs nothing.
        try Data("not json".utf8).write(to: credentialIndexURL(home: owner))
        #expect(credentialRunEnv(base, source: source) == nil)
        // Without a caller socket the run's own index does the scrubbing, as before.
        #expect(credentialRunEnv(base, source: credentialRunSource(env: [:], ownerHome: owner)) == base)
    }
}
