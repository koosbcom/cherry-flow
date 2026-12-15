import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Scenario S1 end to end (CF-213): the iPad's `RemoteAgent`, with a paired device token, talks HTTP to a real `cherry-agent`
// loopback listener over a temporary database. Tailscale Serve only proxies https to that listener, so the test skips it.
// Every cherry-agent process runs with HOME set to a temporary folder, so the real support folder is never touched.
// The fixture board, its one comment and state.json are in Fixtures/ipad-e2e; every sample is invented.

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ipad-e2e")

/// What a child process printed, collected as it arrives.
private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

/// One run of the scenario: the temporary folder T, the agent serving from it, and every process started for it.
private final class Hub: @unchecked Sendable {
    let home: URL
    var db: String { home.appendingPathComponent("db.sqlite").path }
    var support: URL { home.appendingPathComponent("Library/Application Support/Cherry Flow") }
    private let served = Process(), pipe = Pipe(), output = Output()
    private let exited = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var homes: [String] = []
    private var servedStarted = false
    private(set) var port = 0

    /// Starts `cherry-agent serve` on T, reads its port, imports the fixture board and pairs `e2e-ipad`.
    init() throws {
        // Short, so the socket path stays under the 104 bytes a Unix socket allows.
        home = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-e2e-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try configure(served, ["serve", "--db", db, "--socket", home.appendingPathComponent("agent.sock").path,
                               "--remote-port", "0", "--dispatcher", fixtures.path])
        served.standardOutput = pipe
        served.standardError = pipe
        let output = output
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if d.isEmpty { handle.readabilityHandler = nil } else { output.append(d) }
        }
        let exited = exited
        served.terminationHandler = { _ in exited.signal() }
        try served.run()
        servedStarted = true
        let prefix = "CherryAgent remote on 127.0.0.1:", deadline = Date().addingTimeInterval(30)
        while Date() < deadline, served.isRunning {
            if let line = output.text.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }), let n = Int(line.dropFirst(prefix.count)) { port = n; break }
            usleep(20_000)
        }
    }

    /// Every cherry-agent process gets HOME = T and nothing else from this process's environment.
    private func configure(_ p: Process, _ args: [String]) throws {
        p.executableURL = try agentBinary()
        p.arguments = args
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        lock.lock(); homes.append(p.environment?["HOME"] ?? ""); lock.unlock()
    }

    /// Runs one `cherry-agent` command to the end: its exit status and what it printed.
    func run(_ args: [String]) throws -> (Int32, String) {
        let p = Process()
        try configure(p, args)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The HOME each process was started with.
    var processHomes: [String] { lock.lock(); defer { lock.unlock() }; return homes }
    var log: String { output.text }

    /// Imports the fixture board into the running agent's database and pairs the iPad: the token it was given.
    func setUp() throws -> String {
        let imported = try run(["import", "--board", fixtures.appendingPathComponent("board.json").path,
                                "--actions", fixtures.appendingPathComponent("actions.json").path, "--db", db])
        try #require(imported.0 == 0, "import: \(imported.1)")
        let (status, printed) = try run(["device", "add", "e2e-ipad"])
        try #require(status == 0, "device add: \(printed)")
        return try #require(printed.split(separator: "\n").last.map(String.init))
    }

    func agent(_ token: String) throws -> RemoteAgent {
        try #require(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1:\(port)")!, token: token))
    }

    /// Every write in the database, read straight from the file.
    func changes() throws -> [Change] { try Store(path: db).changes(since: .distantPast) }

    func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
        if servedStarted {
            servedStarted = false
            if served.isRunning { served.terminate() }
            if exited.wait(timeout: .now() + .seconds(5)) == .timedOut, served.processIdentifier > 0 {
                kill(served.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
        }
        try? FileManager.default.removeItem(at: home)
    }
}

private func object(_ data: Data) throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]) }
private func array(_ data: Data) throws -> [[String: Any]] { try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) }
private func text(_ comment: [String: Any]) -> String? { (comment["data"] as? [String: Any])?["text"] as? String }
private func author(_ comment: [String: Any]) -> String? { (comment["memberCreator"] as? [String: Any])?["username"] as? String }

/// The same request with no Authorization header at all, sent with a plain URLSession.
private func withoutToken(_ route: AgentRequest, port: Int) async throws -> Int? {
    var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(route.target)")!)
    r.httpMethod = route.method
    for (k, v) in route.headers { r.setValue(v, forHTTPHeaderField: k) }
    if !route.body.isEmpty { r.httpBody = route.body }
    let (_, response) = try await URLSession(configuration: .ephemeral).data(for: r)
    return (response as? HTTPURLResponse)?.statusCode
}

@Suite(.serialized) struct IPadEndToEndTests {
    @Test("S1 the iPad reads the board, moves a card from Building (Doing) to Backlog and comments, as the user") func moveAndComment() async throws {
        let hub = try Hub()
        defer { hub.stop() }
        try #require(hub.port > 0, "printed: \(hub.log)")
        let started = Date().addingTimeInterval(-1)
        let ipad = try hub.agent(try hub.setUp())
        #expect(await ipad.check() == .ok)

        // The board, read and parsed by the iPad's own model.
        let (status, data) = await ipad.send(RemoteBoard.boardRequest)
        try #require(status == 200)
        let board = try RemoteBoard(lists: data, now: Date())
        let card = try #require(board.columns.first { $0.kind == .building }?.cards.first)
        #expect(card.id == "CF-2" && card.title == "Checkout page" && card.project == "Shop")
        #expect(board.columns.first { $0.kind == .needsYou }?.cards.map(\.id) == ["CF-1"])
        let before = try hub.changes().count

        // The move, built as the Mac builds it.
        let move = try #require(board.moveRequest(card, to: .backlog))
        #expect(await ipad.send(move).status == 200)
        let (read, one) = await ipad.send(RemoteBoard.cardRequest(card: card.id))
        #expect(read == 200)
        #expect((try object(one)["list"] as? [String: Any])?["id"] as? String == board.listIDs[.backlog])
        #expect(try RemoteBoard(lists: await ipad.send(RemoteBoard.boardRequest).data, now: Date()).card(card.id)?.list == .backlog)

        // The comment, then the comments read back: it comes first, written by the user.
        let comment = try #require(RemoteBoard.commentRequest(card: card.id, text: "  Parked until the payment provider is picked.  "))
        #expect(await ipad.send(comment).status == 200)
        let (listed, comments) = await ipad.send(RemoteBoard.commentsRequest(card: card.id))
        #expect(listed == 200)
        let first = try #require(try array(comments).first)
        #expect(text(first) == "Parked until the payment provider is picked." && author(first) == "user")
        #expect(try decodeComments(comments).first?.text == "Parked until the payment provider is picked.")

        // The store: both writes are the user's, and `cherry-agent changes --since` lists them.
        let rows = try hub.changes().dropFirst(before)
        #expect(rows.map(\.kind) == ["move", "comment"] && rows.allSatisfy { $0.author == "user" && $0.card == "CF-2" })
        let iso = ISO8601DateFormatter()
        let (code, printed) = try hub.run(["changes", "--since", iso.string(from: started), "--db", hub.db])
        #expect(code == 0)
        let lines = printed.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
        #expect(lines.contains { $0.count >= 4 && $0[1] == "CF-2" && $0[2] == "move" && $0[3] == "user" }, "\(printed)")
        #expect(lines.contains { $0.count >= 5 && $0[1] == "CF-2" && $0[2] == "comment" && $0[3] == "user" && $0[4].contains("Parked") }, "\(printed)")

        #expect(!hub.processHomes.isEmpty && hub.processHomes.allSatisfy { $0 == hub.home.path })
    }

    @Test("S1 a decision read from remote/snapshot is answered by comment, and a feature idea reaches T's feature-ideas.json") func answerAndIdea() async throws {
        let hub = try Hub()
        defer { hub.stop() }
        try #require(hub.port > 0, "printed: \(hub.log)")
        let ipad = try hub.agent(try hub.setUp())

        let (status, data) = await ipad.send(RemoteSnapshot.request)
        try #require(status == 200, "\(String(decoding: data, as: UTF8.self))")
        let snapshot = try RemoteSnapshot(data: data)
        #expect(snapshot.dispatcherReadable)
        let decision = try #require(snapshot.decisions.first)
        #expect(decision.card == "CF-1" && decision.title == "Pick a payment provider" && !decision.question.isEmpty)
        let reply = try #require(decision.replies.first?.text)
        #expect(decision.answerProblem(reply) == nil)
        let before = try hub.changes().count

        let answer = try #require(RemoteSnapshot.answerRequest(card: decision.card, text: reply))
        #expect(await ipad.send(answer).status == 200)
        let first = try #require(try array(await ipad.send(RemoteBoard.commentsRequest(card: decision.card)).data).first)
        #expect(text(first) == reply && author(first) == "user")
        let rows = try hub.changes().dropFirst(before)
        #expect(rows.map(\.kind) == ["comment"] && rows.first?.card == "CF-1" && rows.first?.author == "user" && rows.first?.detail == reply)
        // Answered, so the Mac would offer no second reply; neither does the snapshot.
        let after = try RemoteSnapshot(data: await ipad.send(RemoteSnapshot.request).data)
        #expect(after.decisions.first { $0.card == "CF-1" }?.replies.isEmpty ?? true)

        // A feature idea, named after the device the token belongs to, in T's support folder only.
        let idea = RemoteSnapshot.ideaRequest(project: "Shop", title: "Saved carts", idea: "Keep a cart for a week.")
        let (sent, reply2) = await ipad.send(idea)
        #expect(sent == 200, "\(String(decoding: reply2, as: UTF8.self))")
        let inbox = try loadFeatureIdeas(from: featureIdeasFile(folder: hub.support))
        #expect(inbox.ideas.map(\.title) == ["Saved carts"])
        #expect(inbox.ideas.first?.device == "e2e-ipad" && inbox.ideas.first?.project == "Shop" && inbox.ideas.first?.idea == "Keep a cart for a week.")
        #expect(FileManager.default.fileExists(atPath: hub.home.appendingPathComponent("Library/Application Support/Cherry Flow/feature-ideas.json").path))

        #expect(hub.processHomes.count == 3 && hub.processHomes.allSatisfy { $0 == hub.home.path }, "\(hub.processHomes)")
    }

    @Test("S1 no token is 401, a device removed by the CLI is 401, POST /agent/discard is 403, and none of them changes anything") func refused() async throws {
        let hub = try Hub()
        defer { hub.stop() }
        try #require(hub.port > 0, "printed: \(hub.log)")
        let token = try hub.setUp()
        let ipad = try hub.agent(token)
        let board = try RemoteBoard(lists: await ipad.send(RemoteBoard.boardRequest).data, now: Date())
        let card = try #require(board.card("CF-2"))
        let move = try #require(board.moveRequest(card, to: .backlog))
        let comment = try #require(RemoteBoard.commentRequest(card: "CF-2", text: "Should not land."))
        let idea = RemoteSnapshot.ideaRequest(project: nil, title: "Should not land", idea: "")
        let before = try hub.changes().count
        let commentsBefore = try Store(path: hub.db).comments("CF-2", limit: 1_000) // what CF-2 holds, read from the file

        // No token.
        #expect(try await withoutToken(move, port: hub.port) == 401)
        #expect(try await withoutToken(comment, port: hub.port) == 401)
        #expect(try await withoutToken(idea, port: hub.port) == 401)
        #expect(try await withoutToken(RemoteBoard.boardRequest, port: hub.port) == 401)

        // Off the listener's list, with a good token.
        let discard = try #require(agentRoute(CherryWriter().discard(cards: ["CF-3"]))) // the Mac's own discard request
        #expect(await ipad.send(discard).status == 403)

        // Removed by a separate process while the agent keeps running.
        let removed = try hub.run(["device", "remove", "e2e-ipad"])
        #expect(removed.0 == 0, "\(removed.1)")
        #expect(await ipad.check() == .unauthorized)
        #expect(await ipad.send(move).status == 401)
        #expect(await ipad.send(comment).status == 401)
        #expect(await ipad.send(idea).status == 401)

        // Nothing changed: no new rows, the cards are where they were, no idea was kept.
        #expect(try hub.changes().count == before)
        #expect(try Store(path: hub.db).comments("CF-2", limit: 1_000) == commentsBefore) // no refused comment was stored, row or not
        let lists = try decodeLists(Store(path: hub.db).lists(shown: false))
        #expect(lists.first { $0.name == "Building" }?.cards.map(\.id) == ["CF-2"])
        #expect(lists.first { $0.name == "To Do" }?.cards.map(\.id) == ["CF-3"])
        #expect(lists.first { $0.name == "Discarded" }?.cards.isEmpty ?? true)
        #expect(!FileManager.default.fileExists(atPath: featureIdeasFile(folder: hub.support).path))

        #expect(hub.processHomes.count == 4 && hub.processHomes.allSatisfy { $0 == hub.home.path }, "\(hub.processHomes)")
    }
}
