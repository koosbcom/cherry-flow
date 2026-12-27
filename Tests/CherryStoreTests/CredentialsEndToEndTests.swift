import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-309: secure credentials end to end. A real CherryAgent (Store, Router and AgentServer on a temporary SQLite database
// and Unix socket), the real executor (`runCredentialCommand` with `ProcessMaskedSpawner` and `/bin/sh`), CherryCore's
// credentials screen and the names index, all under a temporary HOME. The vault is in memory, and on macOS S1 and S4 run
// again on the Keychain. Every name, value and card is invented. No network, no account.

private let value = "valor-Teste-4821"
private let newValue = "valor-Novo-9157"
private let otherValue = "outra-Teste-3360"

/// One isolated CherryAgent under a temporary HOME, serving on its own thread until `stop()`.
private final class Hub: @unchecked Sendable {
    let home: URL
    let store: Store
    let index: CredentialIndex
    let server: AgentServer
    var socket: String { home.appendingPathComponent("agent.sock").path }
    private let lock = NSLock()
    private var stopped = false, done = false

    init() throws {
        // Short path under /tmp so the socket path stays well below the 104-byte limit.
        home = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf309-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let indexURL = credentialIndexURL(home: home)
        index = CredentialIndex(url: indexURL)
        store = try Store(path: home.appendingPathComponent("db.sqlite").path, credentialIndex: indexURL)
        let board = #"{"id":"b-cf309","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-doing","name":"Doing","pos":2}],"cards":[]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })
        server = try AgentServer(socket: home.appendingPathComponent("agent.sock").path, router: router)
        Thread { [self] in
            while !self.isStopped { self.server.serveOne(waitingAtMost: 50) }
            self.lock.withLock { self.done = true }
        }.start()
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        lock.withLock { stopped = true }
        while !lock.withLock({ done }) { usleep(10_000) }
        server.close()
        try? FileManager.default.removeItem(at: home)
    }

    /// The CherryAgent call `cherry-flow run` makes, on this hub's socket.
    var call: AgentCall { { [socket] method, target, body in agentRequest(socket: socket, method: method, target: target, body: body) } }

    /// A write through the socket, as the dispatcher sends it.
    func write(_ method: String, _ target: String, form: [String: String] = [:]) -> (status: Int, data: Data)? {
        let body = form.keys.sorted().map { "\($0)=\(form[$0]!.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)" }.joined(separator: "&")
        return agentHTTP(socket: socket, method: method, target: target,
                         headers: ["X-Cherry-Author": "dispatcher", "Content-Type": "application/x-www-form-urlencoded"], body: Data(body.utf8))
    }

    /// Creates a card in To Do and returns its CF id.
    func card(_ title: String, needs: String) throws -> String {
        let made = try JSONSerialization.jsonObject(with: store.createCard(list: "l-todo", name: title, desc: "Repo: acme/teste\nNeeds access: \(needs)\n\n## Goal\nCall the test API.", by: .dispatcher)) as? [String: Any]
        return try #require(made?["id"] as? String)
    }

    /// Moves a card to Doing through the socket; the HTTP status.
    func toDoing(_ id: String) -> Int { write("PUT", "/1/cards/\(id)?idList=l-doing")?.status ?? -1 }

    func waiting() throws -> [CredentialWait] {
        let r = try #require(agentRequest(socket: socket, method: "GET", target: "/agent/credentials/waiting", body: nil))
        #expect(r.status == 200)
        return try #require(credentialWaiting(json: r.data))
    }

    /// Everything the store holds about cards and comments, as text, plus the waiting route and the names index.
    func everything(cards ids: [String]) throws -> String {
        var text = String(decoding: try store.lists(), as: UTF8.self)
        for id in ids { text += String(decoding: try store.comments(id), as: UTF8.self) }
        text += String(decoding: try #require(agentRequest(socket: socket, method: "GET", target: "/agent/credentials/waiting", body: nil)).data, as: UTF8.self)
        if FileManager.default.fileExists(atPath: index.url.path) { text += try String(contentsOf: index.url, encoding: .utf8) }
        return text
    }

    /// `cherry-flow run --card <id> -- <command>` in process, with the real spawner. Exit code, stdout and stderr.
    func run(_ id: String, _ command: [String], vault: any CredentialVault, baseEnv: [String: String]? = nil) -> (code: Int32, out: String, err: String) {
        let out = Collected(), err = Collected()
        let code = runCredentialCommand(["run", "--card", id, "--"] + command, call: call, vault: vault, index: index,
                                        baseEnv: baseEnv ?? ["PATH": "/usr/bin:/bin", "HOME": home.path], spawner: ProcessMaskedSpawner(),
                                        stdout: { out.append($0) }, stderr: { err.append($0) })
        return (code, out.text, err.text)
    }
}

/// Output collected as it arrives.
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.withLock { data.append(d) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

private func screen(_ project: String, _ hub: Hub, vault: any CredentialVault) -> CredentialsScreen {
    var s = CredentialsScreen(project: project, vault: vault, index: hub.index)
    s.load()
    return s
}

/// Adds `name` with `secret` through the screen and checks the screen kept no value.
private func add(_ name: String, _ secret: String, on s: inout CredentialsScreen) {
    s.draftName = name
    s.draftValue = secret
    s.add()
    #expect(s.problem == nil)
    #expect(s.draftValue.isEmpty)
    #expect(!String(describing: s).contains(secret) && !String(reflecting: s).contains(secret))
}

/// The script S2 runs: checks the value it got, then prints it plain, in JSON, on stderr and in a log line.
private let printScript = """
test "$API_TESTE" = '\(value)' || exit 9
printf '%s\\n' "$API_TESTE"
printf '{"token":"%s"}\\n' "$API_TESTE"
printf '%s\\n' "$API_TESTE" >&2
echo "2026-12-16T12:00:00Z INFO calling the API with token=$API_TESTE"
"""

/// Where SwiftPM put `cherry-flow`: next to the test bundle or in `.build/debug`.
private func cherryFlowBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-flow") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-flow is not built; run swift build first")
}

/// Runs `/bin/sh -c script` with exactly `env`, so a link that does not resolve exits 127 as it would for an agent.
private func shell(_ script: String, env: [String: String]) throws -> (code: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    p.environment = env
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    p.standardInput = FileHandle.nullDevice
    try p.run()
    let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
}

private func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

@Suite struct CredentialsEndToEndTests {
    @Test("S1 cadastrar API_TESTE") func register() throws {
        let hub = try Hub(); defer { hub.stop() }
        let vault = MemoryCredentialVault()
        let a = try hub.card("[Teste] Call the test API", needs: "API_TESTE")
        var s = screen("Teste", hub, vault: vault)
        #expect(s.rows.isEmpty)
        add("API_TESTE", value, on: &s)
        #expect(s.rows == ["API_TESTE"])
        #expect(try hub.index.names(project: "Teste") == ["API_TESTE"])
        #expect(vault.lookup(project: "Teste", name: "API_TESTE") == .value(value))
        // The card no longer waits, and nothing the agent or the board shows holds the value.
        #expect(hub.toDoing(a) == 200)
        #expect(try hub.waiting().isEmpty)
        #expect(!(try hub.everything(cards: [a])).contains(value))
        #expect(!(try String(contentsOf: hub.index.url, encoding: .utf8)).contains(value))
    }

    @Test("S2 usar e tentar imprimir") func useAndPrint() throws {
        let hub = try Hub(); defer { hub.stop() }
        let vault = MemoryCredentialVault()
        var s = screen("Teste", hub, vault: vault)
        add("API_TESTE", value, on: &s)
        let a = try hub.card("[Teste] Call the test API", needs: "API_TESTE")
        #expect(hub.toDoing(a) == 200)

        let r = hub.run(a, ["sh", "-c", printScript], vault: vault)
        #expect(r.code == 0, "stderr: \(r.err)")
        #expect(r.out == "••••\n{\"token\":\"••••\"}\n2026-12-16T12:00:00Z INFO calling the API with token=••••\n")
        #expect(r.err == "••••\n")
        #expect(!r.out.contains(value) && !r.err.contains(value))

        // The agent posts what it saw on the card: the store keeps only the masked text.
        let posted = try #require(hub.write("POST", "/1/cards/\(a)/actions/comments", form: ["text": "Run output:\n" + r.out + r.err]))
        #expect(posted.status == 200)
        let comments = String(decoding: try hub.store.comments(a), as: UTF8.self)
        #expect(comments.contains("••••"))
        #expect(!comments.contains(value))
        #expect(!(try hub.everything(cards: [a])).contains(value))
    }

    @Test("S3 card sem acesso") func cardWithoutAccess() throws {
        let hub = try Hub(); defer { hub.stop() }
        let vault = MemoryCredentialVault()
        var s = screen("Teste", hub, vault: vault)
        add("API_TESTE", value, on: &s)
        let b = try hub.card("[Teste] Rename the API client", needs: "none")
        #expect(hub.toDoing(b) == 200)
        // API_TESTE is in the environment the run starts from (this test process's, plus the value), and still never reaches the command.
        var env = ProcessInfo.processInfo.environment
        env["API_TESTE"] = value
        env["PATH"] = "/usr/bin:/bin"
        env["HOME"] = hub.home.path
        let r = hub.run(b, ["sh", "-c", #"test -z "${API_TESTE+x}" && test "$HOME" = "$1""#, "sh", hub.home.path], vault: vault, baseEnv: env)
        #expect(r.code == 0, "stderr: \(r.err)")
        #expect(r.out.isEmpty && r.err.isEmpty)
        #expect(vault.lookups.isEmpty) // a card that asks for nothing never reaches the vault
    }

    @Test("S4 trocar e apagar") func replaceAndDelete() throws {
        let hub = try Hub(); defer { hub.stop() }
        try replaceAndDelete(hub: hub, project: "Teste", vault: MemoryCredentialVault())
    }

    @Test("S5 esperar e continuar") func waitAndGoOn() throws {
        let hub = try Hub(); defer { hub.stop() }
        let vault = MemoryCredentialVault()
        var s = screen("Teste", hub, vault: vault)
        add("API_TESTE", value, on: &s)
        let c = try hub.card("[Teste] Sync the other API", needs: "OUTRA_TESTE")

        #expect(hub.toDoing(c) == 409)
        // The board as the app reads it from CherryAgent.
        let snapshot = buildSnapshot(boardLists: try decodeLists(hub.store.lists()), dispatcher: DispatcherData(cards: [:]), t3: nil, now: Date())
        let task = try #require(snapshot.tasks.first { $0.id == c })
        #expect(task.list == .toDo && task.project == "Teste")
        let waiting = try hub.waiting()
        #expect(waiting == [CredentialWait(card: c, project: "Teste", names: ["OUTRA_TESTE"])])
        let decisions = credentialWaits(tasks: [task], waiting: waiting)
        #expect(decisions.count == 1)
        #expect(decisions.first?.kind == DecisionKind.access)
        #expect(decisions.first?.recommended?.action == DecisionOption.Action.openCredentials(project: "Teste"))
        // A run for the waiting card is refused and runs nothing.
        let refused = hub.run(c, ["true"], vault: vault)
        #expect(refused.code == 3)

        add("OUTRA_TESTE", otherValue, on: &s)
        #expect(s.rows == ["API_TESTE", "OUTRA_TESTE"])
        #expect(try hub.waiting().isEmpty)
        #expect(credentialWaits(tasks: [task], waiting: try hub.waiting()).isEmpty)
        #expect(hub.toDoing(c) == 200)
        let r = hub.run(c, ["sh", "-c", "test \"$OUTRA_TESTE\" = '\(otherValue)' && test -z \"${API_TESTE+x}\""], vault: vault)
        #expect(r.code == 0, "stderr: \(r.err)")
        #expect(!(try hub.everything(cards: [c])).contains(otherValue))
    }

    @Test("Binário real") func realBinary() throws {
        let binary = try cherryFlowBinary()
        let hub = try Hub(); defer { hub.stop() }
        let vault = MemoryCredentialVault()
        var s = screen("Teste", hub, vault: vault)
        add("API_TESTE", value, on: &s)
        let b = try hub.card("[Teste] Rename the API client", needs: "none")
        #expect(hub.toDoing(b) == 200)

        #expect(try installCLILink(bundleBinary: binary, home: hub.home))
        let link = cherryFlowCLIURL(home: hub.home)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == binary.path)
        let env = ["PATH": "/usr/bin:/bin", "HOME": hub.home.path, "CHERRY_FLOW_SOCKET": hub.socket, "API_TESTE": value]

        // Through the link, the real binary reads the card from the temporary CherryAgent.
        let shown = try shell("\(quoted(link.path)) card \(b)", env: env)
        #expect(shown.code == 0, "stderr: \(shown.err)")
        #expect(shown.out.contains(b) && shown.out.contains("Rename the API client"))
        #expect(!shown.out.contains(value))

        // `run` takes no caller socket (CF-305): wrong use, 2, before it reaches any CherryAgent or the Keychain.
        let socketGiven = try shell("\(quoted(link.path)) run --socket \(quoted(hub.socket)) --card \(b) -- true", env: env)
        #expect(socketGiven.code == 2)
        #expect(socketGiven.err.contains("usage: cherry-flow run --card CF-ID -- COMMAND"))
        for code in [shown.code, socketGiven.code] { #expect(code != 127) }
    }

    @Test("Binário real: run pelo CherryAgent temporário") func realBinaryRun() throws {
        let binary = try cherryFlowBinary()
        let hub = try Hub(); defer { hub.stop() }
        let vault = MemoryCredentialVault()
        var s = screen("Teste", hub, vault: vault)
        add("API_TESTE", value, on: &s)
        let b = try hub.card("[Teste] Rename the API client", needs: "none")
        let c = try hub.card("[Teste] Sync the other API", needs: "OUTRA_TESTE")
        #expect(hub.toDoing(b) == 200)
        #expect(hub.toDoing(c) == 409)
        #expect(try installCLILink(bundleBinary: binary, home: hub.home))
        let link = quoted(cherryFlowCLIURL(home: hub.home).path)
        let env = ["PATH": "/usr/bin:/bin", "HOME": hub.home.path, "CHERRY_FLOW_SOCKET": hub.socket, "API_TESTE": value]

        // S3 through the real binary: the card that asks for nothing runs, without API_TESTE.
        let s3 = try shell("\(link) run --card \(b) -- sh -c 'test -z \"${API_TESTE+x}\"'", env: env)
        #expect(s3.code == 0, "stderr: \(s3.err)")

        // S5 through the real binary: the waiting card is refused (3) and runs nothing.
        let s5 = try shell("\(link) run --card \(c) -- sh -c 'echo ran'", env: env)
        #expect(s5.code == 3)
        #expect(s5.out.isEmpty)
        #expect(s5.err == "Credentials go only to a card in Doing; this one is in To Do. Nothing ran.\n")

        // In Doing, a name the vault does not hold gives the wait message. With CHERRY_FLOW_SOCKET set the binary reads no
        // Keychain, so the name in the index alone moves the card and the run still waits.
        try hub.index.save(project: "Teste", names: ["API_TESTE", "OUTRA_TESTE"])
        #expect(hub.toDoing(c) == 200)
        let waits = try shell("\(link) run --card \(c) -- true", env: env)
        #expect(waits.code == 3)
        #expect(waits.err == "Credential OUTRA_TESTE is not saved for project Teste yet. The card waits for access.\n")
        for code in [s3.code, s5.code, waits.code] { #expect(code != 127) }
    }

    #if canImport(Security)
    // AGENTS.md "Credentials Keychain": variant (e) passed, so `swift test` may write, read and delete its own items.
    // A project unique to the run keeps parallel runs off each other's items.
    @Test("S1 cadastrar API_TESTE (Keychain)") func registerKeychain() throws {
        let hub = try Hub(); defer { hub.stop() }
        let vault = KeychainCredentialVault(service: "Cherry Flow credentials test")
        let project = "Teste\(UUID().uuidString.prefix(8))"
        defer { try? vault.delete(project: project, name: "API_TESTE") }
        let a = try hub.card("[\(project)] Call the test API", needs: "API_TESTE")
        #expect(hub.toDoing(a) == 409)
        var s = screen(project, hub, vault: vault)
        add("API_TESTE", value, on: &s)
        #expect(s.rows == ["API_TESTE"])
        #expect(try hub.index.names(project: project) == ["API_TESTE"])
        #expect(vault.lookup(project: project, name: "API_TESTE") == .value(value))
        #expect(hub.toDoing(a) == 200)
        #expect(try hub.waiting().isEmpty)
        let posted = try #require(hub.write("POST", "/1/cards/\(a)/actions/comments", form: ["text": "Saved API_TESTE for \(project)."]))
        #expect(posted.status == 200)
        #expect(!(try hub.everything(cards: [a])).contains(value))
        #expect(!(try String(contentsOf: hub.index.url, encoding: .utf8)).contains(value))
        s.delete(name: "API_TESTE")
        #expect(s.problem == nil)
        #expect(vault.lookup(project: project, name: "API_TESTE") == .notFound)
    }

    @Test("S4 trocar e apagar (Keychain)") func replaceAndDeleteKeychain() throws {
        let hub = try Hub(); defer { hub.stop() }
        let vault = KeychainCredentialVault(service: "Cherry Flow credentials test")
        let project = "Teste\(UUID().uuidString.prefix(8))"
        defer { try? vault.delete(project: project, name: "API_TESTE") }
        try replaceAndDelete(hub: hub, project: project, vault: vault)
        #expect(vault.lookup(project: project, name: "API_TESTE") == .notFound)
    }
    #endif

    /// S4 on any vault: save, run, replace, run again, delete.
    private func replaceAndDelete(hub: Hub, project: String, vault: any CredentialVault) throws {
        var s = screen(project, hub, vault: vault)
        add("API_TESTE", value, on: &s)
        let a = try hub.card("[\(project)] Call the test API", needs: "API_TESTE")
        #expect(hub.toDoing(a) == 200)
        let before = hub.run(a, ["sh", "-c", "test \"$API_TESTE\" = '\(value)'"], vault: vault)
        #expect(before.code == 0, "stderr: \(before.err)")

        s.draftValue = newValue
        s.replace(name: "API_TESTE")
        #expect(s.problem == nil && s.draftValue.isEmpty)
        #expect(s.rows == ["API_TESTE"])
        for text in [String(describing: s), String(reflecting: s)] { #expect(!text.contains(value) && !text.contains(newValue)) }
        let after = hub.run(a, ["sh", "-c", "test \"$API_TESTE\" = '\(newValue)' && test \"$API_TESTE\" != '\(value)' && printf '%s' \"$API_TESTE\""], vault: vault)
        #expect(after.code == 0, "stderr: \(after.err)")
        #expect(after.out == "••••")

        s.delete(name: "API_TESTE")
        #expect(s.problem == nil)
        #expect(s.rows.isEmpty)
        #expect(try hub.index.names(project: project).isEmpty)
        #expect(try vault.names(project: project).isEmpty)
        #expect(vault.lookup(project: project, name: "API_TESTE") == .notFound)
        let everything = try hub.everything(cards: [a])
        #expect(!everything.contains(value) && !everything.contains(newValue))
        // With the name gone, the card's next run is refused and runs nothing.
        let gone = hub.run(a, ["true"], vault: vault)
        #expect(gone.code == 3)
    }
}
