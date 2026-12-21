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

// End-to-end tests for "Chat with an agent from any screen" (CF-244): S1 to S5 and guards against a real `cherry-agent`
// Unix socket and temporary SQLite database. The only stand-in is `Fixtures/chat-e2e/fake-claude`, which logs its
// arguments and replies from invented fixtures. Every process runs with HOME set to a temporary folder, with no network.

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Fixtures/chat-e2e")
private let fakeClaude = fixtures.appendingPathComponent("fake-claude")
private let fixtureVault = fixtures.appendingPathComponent("sample-vault")
private let originalCF1Desc = "Repo: acme/sample\nTopic: Billing\n\nSync invoice totals from the webhook."
private let editedCF1Desc = "Repo: acme/sample\nTopic: Billing\n\nSync invoice totals from the payment webhook using half-to-even rounding in minor units."

/// What a child process printed, collected as it arrives.
private final class ProcessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle or in `.build/debug`.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles
        .map(\.bundleURL)
        .filter { $0.pathExtension == "xctest" }
        .map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug")
    )
    let found = places
        .map { $0.appendingPathComponent("cherry-agent") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

/// One isolated end-to-end environment: temporary HOME, SQLite database, Unix socket, dispatcher state, and fake-claude log.
private final class ChatHub: @unchecked Sendable {
    let home: URL
    let dispatcher: URL
    let logFile: URL
    var db: String { home.appendingPathComponent("db.sqlite").path }
    var socket: String { home.appendingPathComponent("agent.sock").path }
    var support: URL { home.appendingPathComponent("Library/Application Support/Cherry Flow") }
    let reader = TrelloReader(boardID: "b-chat-e2e", key: "k", token: "t")

    private let served = Process()
    private let pipe = Pipe()
    private let output = ProcessOutput()
    private let exited = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var homes: [String] = []
    private var servedStarted = false
    private(set) var ready = false

    init() throws {
        // Short path under /tmp so the Unix socket path stays well below the 104-byte limit.
        home = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-chat-\(UUID().uuidString.prefix(8))")
        dispatcher = home.appendingPathComponent("dispatcher")
        logFile = home.appendingPathComponent("fake-claude.log")

        var setupComplete = false
        defer { if !setupComplete { stop() } }

        try FileManager.default.createDirectory(at: dispatcher, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: fixtures.appendingPathComponent("state.json"),
            to: dispatcher.appendingPathComponent("state.json")
        )

        try configure(served, ["serve", "--db", db, "--socket", socket, "--dispatcher", dispatcher.path])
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

        let prefix = "CherryAgent on "
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, served.isRunning {
            if output.text.split(separator: "\n").contains(where: { $0.hasPrefix(prefix) }) {
                ready = true
                break
            }
            usleep(20_000)
        }
        try #require(ready, "cherry-agent did not start: \(output.text)")

        let imported = try run([
            "import",
            "--board", fixtures.appendingPathComponent("board.json").path,
            "--actions", fixtures.appendingPathComponent("actions.json").path,
            "--db", db,
        ])
        try #require(imported.0 == 0, "import failed: \(imported.1)")
        setupComplete = true
    }

    private func configure(_ p: Process, _ args: [String]) throws {
        p.executableURL = try agentBinary()
        p.arguments = args
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        lock.lock()
        homes.append(p.environment?["HOME"] ?? "")
        lock.unlock()
    }

    func run(_ args: [String], timeout: Int = 10) throws -> (Int32, String) {
        let p = Process()
        try configure(p, args)
        let out = Pipe()
        let collected = ProcessOutput()
        p.standardOutput = out
        p.standardError = out
        let readerHandle = out.fileHandleForReading
        readerHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                collected.append(chunk)
            }
        }
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try p.run()
        let timedOut = done.wait(timeout: .now() + .seconds(timeout)) == .timedOut
        if timedOut {
            if p.isRunning { p.terminate() }
            if done.wait(timeout: .now() + .seconds(2)) == .timedOut, p.processIdentifier > 0 {
                kill(p.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + .seconds(2))
            }
        }
        readerHandle.readabilityHandler = nil
        if !timedOut {
            let tail = readerHandle.readDataToEndOfFile()
            if !tail.isEmpty { collected.append(tail) }
        }
        try? readerHandle.close()
        try #require(!timedOut, "cherry-agent \(args.first ?? "") timed out after \(timeout)s: \(collected.text)")
        return (p.terminationStatus, collected.text)
    }

    var processHomes: [String] { lock.lock(); defer { lock.unlock() }; return homes }
    var log: String { output.text }

    /// Sends a URLRequest over cherry-agent's Unix socket, exactly as `Web.load` in CherryFlow does.
    func send(_ request: URLRequest, authorOverride: String? = nil) throws -> (status: Int, data: Data) {
        var route = try #require(agentRoute(request), "Request did not route to cherry-agent: \(String(describing: request.url))")
        if let authorOverride {
            route.headers["X-Cherry-Author"] = authorOverride
        }
        let body = route.body.isEmpty && route.method == "GET" ? nil : route.body
        let reply = try #require(
            agentHTTP(socket: socket, method: route.method, target: route.target, headers: route.headers, body: body, timeout: 20),
            "No response from cherry-agent socket for \(route.method) \(route.target)"
        )
        return (reply.status, reply.data)
    }

    /// Reads the dispatcher state from this hub's temporary dispatcher folder.
    func loadDispatcherData() throws -> DispatcherData {
        let stateData = try Data(contentsOf: dispatcher.appendingPathComponent("state.json"))
        return DispatcherData(
            cards: try loadState(stateData),
            readiness: try loadReadiness(stateData)
        )
    }

    /// Real `AnswerSender` wired to this hub's temporary socket and dispatcher folder.
    func answerSender() -> AnswerSender {
        AnswerSender(
            reader: reader,
            writer: TrelloWriter(key: "k", token: "t"),
            dispatcher: { [self] in try? loadDispatcherData() },
            web: { [self] request in
                guard let route = agentRoute(request) else { return (nil, Data()) }
                let body = route.body.isEmpty && route.method == "GET" ? nil : route.body
                guard let reply = agentHTTP(socket: socket, method: route.method, target: route.target, headers: route.headers, body: body, timeout: 20) else {
                    return (nil, Data())
                }
                return (reply.status, reply.data)
            },
            pause: { _ in }
        )
    }

    /// Reads the board, per-card comments, list IDs, and dispatcher state from the live agent socket and temp dispatcher folder.
    func loadBoardState() throws -> (
        lists: [TrelloList],
        listMap: [ListKind: String],
        comments: [String: [TrelloComment]],
        snapshot: BoardSnapshot
    ) {
        let (status, boardData) = try send(reader.board())
        try #require(status == 200, "GET lists failed: \(status)")
        let lists = try decodeLists(boardData)
        let listMap = listIDs(boardData)

        var comments: [String: [TrelloComment]] = [:]
        for card in lists.flatMap(\.cards) {
            let (cStatus, cData) = try send(reader.comments(card: card.id))
            try #require(cStatus == 200, "GET comments for \(card.id) failed: \(cStatus)")
            comments[card.id] = try decodeComments(cData)
        }

        let dispatcherData = try loadDispatcherData()
        let snapshot = buildSnapshot(
            trello: lists,
            dispatcher: dispatcherData,
            t3: nil,
            comments: comments,
            now: Date()
        )
        return (lists, listMap, comments, snapshot)
    }

    /// Builds `ChatMaterial` for project Sample using `ChatAppGlue.chatMaterial`, as `AppModel+Chat12.swift` does.
    func material(
        project: String = "Sample",
        selected: String? = nil,
        board: (lists: [TrelloList], listMap: [ListKind: String], comments: [String: [TrelloComment]], snapshot: BoardSnapshot)
    ) -> ChatMaterial {
        let cardsByID = Dictionary(board.lists.flatMap(\.cards).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let descs = Dictionary(board.snapshot.tasks.map { ($0.id, cardsByID[$0.id]?.desc ?? "") }, uniquingKeysWith: { a, _ in a })
        return chatMaterial(
            project: project,
            projectRepos: ["acme/sample"],
            tasks: board.snapshot.tasks,
            descs: descs,
            comments: board.comments,
            repoFolders: [:],
            history: [:],
            vault: fixtureVault,
            claude: fakeClaude,
            support: support,
            selected: selected
        )
    }

    /// Re-reads one card fresh from the live socket and dispatcher state, returning its `CardSnapshot` via `ChatAppGlue.cardSnapshot`.
    func freshCard(_ cardID: String) throws -> CardSnapshot? {
        let board = try loadBoardState()
        guard let task = board.snapshot.tasks.first(where: { $0.id == cardID }) else { return nil }
        let desc = board.lists.flatMap(\.cards).first(where: { $0.id == cardID })?.desc ?? ""
        let decision = board.snapshot.decisions.first { $0.card?.id == cardID }
        return cardSnapshot(task: task, desc: desc, decision: decision)
    }

    /// Reads the full sorted-keys JSON response of `GET /1/cards/<id>` over the socket.
    func cardRaw(_ cardID: String) throws -> Data {
        let (status, data) = try send(reader.card(cardID))
        try #require(status == 200, "GET card \(cardID) failed: \(status)")
        _ = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return data
    }

    /// Reads one card's description from the live board (`GET /1/boards/.../lists`, where `Store` includes `desc`).
    func cardDesc(_ cardID: String) throws -> String? {
        let (status, data) = try send(reader.board())
        try #require(status == 200, "GET lists failed: \(status)")
        return try decodeLists(data).flatMap(\.cards).first { $0.id == cardID }?.desc
    }

    /// Reads raw comments JSON array from `GET /1/cards/<id>/actions` over the socket.
    func commentObjects(_ cardID: String) throws -> [[String: Any]] {
        let (status, data) = try send(reader.comments(card: cardID))
        try #require(status == 200, "GET comments \(cardID) failed: \(status)")
        return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    /// Runner passed to `ChatSession.ask`, wrapped in `ChatReadyRunner` just as `AppModel+Chat12.swift` does.
    func claudeRunner(replyFixture: String) -> ChatReadyRunner {
        let env: [String: String] = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin",
            "CHAT_E2E_LOG": logFile.path,
            "CHAT_E2E_REPLY": fixtures.appendingPathComponent(replyFixture).path,
        ]
        return ChatReadyRunner(ProcessRunner(environment: env))
    }

    /// Every recorded invocation of `fake-claude` from `$CHAT_E2E_LOG`.
    func allClaudeCalls() throws -> [[String]] {
        guard FileManager.default.fileExists(atPath: logFile.path) else { return [] }
        let raw = try String(contentsOf: logFile, encoding: .utf8)
        return try raw
            .split(separator: "\n")
            .filter { !$0.isEmpty }
            .map { line in try JSONDecoder().decode([String].self, from: Data(line.utf8)) }
    }

    /// Only prompt launches (`-p ...`), excluding `--version` and `--help` readiness checks.
    func promptLaunches() throws -> [[String]] {
        try allClaudeCalls().filter { $0.first == "-p" }
    }

    /// Every logged change in the SQLite store.
    func changes() throws -> [Change] {
        try Store(path: db).changes(since: .distantPast)
    }

    func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
        if servedStarted {
            if served.isRunning {
                served.terminate()
            }
            if exited.wait(timeout: .now() + .seconds(5)) == .timedOut, served.processIdentifier > 0 {
                kill(served.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
            servedStarted = false
        }
        try? FileManager.default.removeItem(at: home)
    }
}

private func flagValue(_ args: [String], _ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

private func flagValues(_ args: [String], _ flag: String) -> [String] {
    var out: [String] = []
    var i = 0
    while i < args.count {
        if args[i] == flag, i + 1 < args.count {
            out.append(args[i + 1])
            i += 2
        } else {
            i += 1
        }
    }
    return out
}

private func promptArgument(_ args: [String]) -> String? {
    guard let sep = args.lastIndex(of: "--"), sep + 1 < args.count else { return nil }
    return args[sep + 1]
}

private func commentText(_ obj: [String: Any]) -> String? {
    (obj["data"] as? [String: Any])?["text"] as? String
}

private func commentAuthor(_ obj: [String: Any]) -> String? {
    (obj["memberCreator"] as? [String: Any])?["username"] as? String
}

@Suite(.serialized) struct ChatEndToEndTests {

    @Test("S1 on Board with CF-1 selected: read-only launch, prompt, card files, and grounded answer")
    func s1BoardSelectedCardReadOnlyAnswer() async throws {
        let hub = try ChatHub()
        defer { hub.stop() }
        let changesBefore = try hub.changes().count

        let board = try hub.loadBoardState()
        let context = chatContext(
            screen: .board,
            project: "Sample",
            openTask: "CF-1",
            pickedDecision: nil,
            pickedDeliverable: nil
        )
        let material = hub.material(selected: context.card, board: board)

        var session = ChatSession(support: hub.support)
        await session.ask(
            "Why is CF-1 stuck?",
            context: context,
            material: material,
            decisions: board.snapshot.decisions,
            run: hub.claudeRunner(replyFixture: "replies/s1-stuck.txt")
        )

        #expect(session.problem == nil)
        let sid = try #require(session.id)
        let allCalls = try hub.allClaudeCalls()
        #expect(allCalls.contains(["--version"]))
        #expect(allCalls.contains(["--help"]))

        let launches = try hub.promptLaunches()
        try #require(launches.count == 1)
        let args = launches[0]

        // Launch flags: restricted, dontAsk, strict MCP config, Write/Edit denied, no git allowed.
        #expect(args.contains("--restricted"))
        #expect(flagValue(args, "--permission-mode") == "dontAsk")
        #expect(args.contains("--strict-mcp-config"))

        let disallowed = Set((flagValue(args, "--disallowedTools") ?? "").split(separator: ",").map(String.init))
        #expect(disallowed.contains("Write"))
        #expect(disallowed.contains("Edit"))

        let allowed = (flagValue(args, "--allowedTools") ?? "").split(separator: ",").map(String.init)
        #expect(!allowed.isEmpty)
        #expect(allowed.allSatisfy { !$0.lowercased().contains("git") })

        // Prompt names Board and CF-1.
        let prompt = try #require(promptArgument(args))
        #expect(prompt.contains("Screen: Board"))
        #expect(prompt.contains("Card: CF-1"))

        // Files folder: CF-1.md holds both comments, Other's card has no file, and only filesDir + Sample's vault are added.
        let filesDir = ChatSession.filesFolder(support: hub.support, session: sid)
        let addDirs = flagValues(args, "--add-dir")
        #expect(addDirs.contains(filesDir.path))
        #expect(addDirs.contains(fixtureVault.path))

        let files = Set(try FileManager.default.contentsOfDirectory(atPath: filesDir.path))
        #expect(files.contains("CF-1.md"))
        #expect(files.contains("CF-2.md"))
        #expect(!files.contains("CF-3.md"))
        for file in files {
            let text = try String(contentsOf: filesDir.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("Export pantry inventory"))
        }

        let cf1File = try String(contentsOf: filesDir.appendingPathComponent("CF-1.md"), encoding: .utf8)
        #expect(cf1File.contains("Waiting on the billing webhook schema confirmation."))
        #expect(cf1File.contains("Confirm currency rounding rules before moving CF-1 to To Do."))

        // Answer names CF-1 and cites a comment or the vault note.
        let answer = try #require(session.turns.last?.answer)
        #expect(answer.contains("CF-1"))
        #expect(
            answer.contains("webhook schema")
                || answer.contains("currency rounding")
                || answer.contains("Billing Notes.md")
        )

        #expect(try hub.changes().count == changesBefore)
        #expect(!hub.processHomes.isEmpty && hub.processHomes.allSatisfy { $0 == hub.home.path })
    }

    @Test("S2 editText proposal for CF-1: unchanged before Apply, one user description change after, second Apply is a no-op, concurrent write makes it stale")
    func s2EditTextAndStaleVariant() async throws {
        // Main path: unchanged before Apply, updated after Apply, second Apply sends nothing.
        do {
            let hub = try ChatHub()
            defer { hub.stop() }
            let changesBefore = try hub.changes().count
            let cardBeforeAsk = try hub.cardRaw("CF-1")
            #expect(try hub.cardDesc("CF-1") == originalCF1Desc)

            let board = try hub.loadBoardState()
            let context = chatContext(
                screen: .board,
                project: "Sample",
                openTask: "CF-1",
                pickedDecision: nil,
                pickedDeliverable: nil
            )
            let material = hub.material(selected: context.card, board: board)

            var session = ChatSession(support: hub.support)
            await session.ask(
                "Rewrite CF-1's description to include the rounding rule.",
                context: context,
                material: material,
                decisions: board.snapshot.decisions,
                run: hub.claudeRunner(replyFixture: "replies/s2-edit-text.txt")
            )

            #expect(session.problem == nil)
            let item = try #require(session.turns.last?.proposals.first)
            #expect(item.proposal.kind == .editText)
            #expect(item.proposal.card == "CF-1")
            #expect(item.state == .ready)

            // Before Apply: full GET /1/cards/CF-1 response and board desc match what was read before Ask.
            #expect(try hub.cardRaw("CF-1") == cardBeforeAsk)
            #expect(try hub.cardDesc("CF-1") == originalCF1Desc)
            #expect(try hub.changes().count == changesBefore)

            // Apply through ChatAppGlue.chatDispatch over the socket.
            let freshBefore = try hub.freshCard("CF-1")
            let rawWrite = session.apply(item.id, current: freshBefore)
            let write = try #require(rawWrite)
            let dispatch = chatDispatch(write, lists: board.listMap)
            guard case .request(let req) = dispatch else {
                Issue.record("Expected .request dispatch for editText, got \(dispatch)")
                return
            }
            let (status, _) = try hub.send(req)
            #expect(status == 200)
            session.finished(item.id, ok: status == 200)

            // After Apply: GET /1/cards/CF-1 still matches card metadata and board desc holds the new text, with one description change by user.
            #expect(try hub.cardRaw("CF-1") == cardBeforeAsk)
            #expect(try hub.cardDesc("CF-1") == editedCF1Desc)
            #expect(session.proposal(id: item.id)?.state == .applied)
            let added = Array(try hub.changes().dropFirst(changesBefore))
            #expect(added.count == 1)
            #expect(added.first?.card == "CF-1")
            #expect(added.first?.kind == "description")
            #expect(added.first?.author == "user")

            // A second Apply sends nothing.
            let secondWrite = session.apply(item.id, current: try hub.freshCard("CF-1"))
            #expect(secondWrite == nil)
            #expect(try hub.changes().count == changesBefore + 1)
            #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
        }

        // Variant: a socket write between proposal and Apply makes it stale, and that write stays.
        do {
            let hub = try ChatHub()
            defer { hub.stop() }
            let cardBeforeAsk = try hub.cardRaw("CF-1")
            let board = try hub.loadBoardState()
            let context = chatContext(
                screen: .board,
                project: "Sample",
                openTask: "CF-1",
                pickedDecision: nil,
                pickedDeliverable: nil
            )
            let material = hub.material(selected: context.card, board: board)

            var session = ChatSession(support: hub.support)
            await session.ask(
                "Rewrite CF-1's description to include the rounding rule.",
                context: context,
                material: material,
                decisions: board.snapshot.decisions,
                run: hub.claudeRunner(replyFixture: "replies/s2-edit-text.txt")
            )
            let item = try #require(session.turns.last?.proposals.first)
            #expect(item.state == .ready)

            // Concurrent socket write before Apply.
            let externalDesc = "Repo: acme/sample\nTopic: Billing\n\nUpdated directly on the board before Apply."
            let (editStatus, _) = try hub.send(CherryWriter().edit(card: "CF-1", name: nil, desc: externalDesc))
            #expect(editStatus == 200)
            let changesAfterExternal = try hub.changes().count

            // Apply sees the fresh card from the socket, refuses as stale, and writes nothing.
            let write = session.apply(item.id, current: try hub.freshCard("CF-1"))
            #expect(write == nil)
            if case .stale(let reason, let fresh)? = session.proposal(id: item.id)?.state {
                #expect(reason.contains("CF-1"))
                #expect(fresh?.proposal.before == externalDesc)
            } else {
                Issue.record("Expected stale proposal, got \(String(describing: session.proposal(id: item.id)?.state))")
            }

            // The external socket write stays untouched.
            #expect(try hub.cardRaw("CF-1") == cardBeforeAsk)
            #expect(try hub.cardDesc("CF-1") == externalDesc)
            #expect(try hub.changes().count == changesAfterExternal)
            #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
        }
    }

    @Test("S3 on Decisions with CF-2: answerDecision settles on sent, leaves no comment on undone, and goes stale on a newer dispatcher ask")
    func s3AnswerDecisionAndVariants() async throws {
        // Main path: Apply + settle(.sent) posts user comment, marks applied, and CF-2 is no longer answerable.
        do {
            let hub = try ChatHub()
            defer { hub.stop() }
            let changesBefore = try hub.changes().count

            let board = try hub.loadBoardState()
            let initialDecision = try #require(board.snapshot.decisions.first { $0.card?.id == "CF-2" })
            if case .yes = initialDecision.answer {} else {
                Issue.record("Expected CF-2 to start answerable, got \(initialDecision.answer)")
            }

            let context = chatContext(
                screen: .decisions,
                project: "Sample",
                openTask: nil,
                pickedDecision: "CF-2",
                pickedDeliverable: nil
            )
            let material = hub.material(selected: context.decisionCard, board: board)

            var session = ChatSession(support: hub.support)
            await session.ask(
                "Answer CF-2 so verification retries.",
                context: context,
                material: material,
                decisions: board.snapshot.decisions,
                run: hub.claudeRunner(replyFixture: "replies/s3-answer-decision.txt")
            )

            #expect(session.problem == nil)
            let s3Launches = try hub.promptLaunches()
            try #require(s3Launches.count == 1)
            let s3Prompt = try #require(promptArgument(s3Launches[0]))
            #expect(s3Prompt.contains("Screen: Decisions"))
            #expect(s3Prompt.contains("Decision card: CF-2"))
            let item = try #require(session.turns.last?.proposals.first)
            #expect(item.proposal.kind == .answerDecision)
            #expect(item.proposal.card == "CF-2")
            #expect(item.state == .ready)

            let rawWrite = session.apply(item.id, current: try hub.freshCard("CF-2"))
            let write = try #require(rawWrite)
            let dispatch = chatDispatch(write, lists: board.listMap)
            guard case .outbox(let card, let answerText) = dispatch else {
                Issue.record("Expected .outbox dispatch for answerDecision, got \(dispatch)")
                return
            }
            #expect(card == "CF-2" && answerText == "Retry from where you stopped.")

            // Queue through the real Outbox and settle `.queued`.
            let ask = try #require(latestAsk(board.comments[card] ?? []))
            var outbox = Outbox()
            let queuedAt = Date()
            let addedToOutbox = outbox.add(
                card: card,
                title: initialDecision.card?.name ?? card,
                text: answerText,
                typed: false,
                ask: ask,
                now: queuedAt
            )
            #expect(addedToOutbox)
            let queued = session.settle(card: card, event: .queued)
            #expect(queued)
            #expect(session.proposal(id: item.id)?.state == .applying)

            // Nothing leaves before the Outbox undo delay elapses.
            let tooEarly = outbox.begin(card, now: queuedAt)
            #expect(tooEarly == nil)
            #expect(try hub.changes().count == changesBefore)

            // Once due, the real AnswerSender posts the comment over the temporary socket and settles `.sent`.
            let rawPending = outbox.begin(card, now: queuedAt.addingTimeInterval(Outbox.delay))
            let pending = try #require(rawPending)
            let result = await hub.answerSender().send(pending)
            outbox.finish(card)
            switch result {
            case .sent:
                let sent = session.settle(card: card, event: .sent)
                #expect(sent)
            case .notSent(let why):
                _ = session.settle(card: card, event: .notSent(why))
                Issue.record("Expected AnswerSender to send comment, got .notSent(\(why))")
            case .unsure(let why):
                _ = session.settle(card: card, event: .notSent(why))
                Issue.record("Expected AnswerSender to send comment, got .unsure(\(why))")
            }
            #expect(outbox.items.isEmpty)
            #expect(session.proposal(id: item.id)?.state == .applied)

            // User comment is on CF-2 and logged as user.
            let latestComment = try #require(try hub.commentObjects("CF-2").first)
            #expect(commentText(latestComment) == answerText)
            #expect(commentAuthor(latestComment) == "user")
            let added = Array(try hub.changes().dropFirst(changesBefore))
            try #require(added.count == 1)
            #expect(added[0].card == "CF-2" && added[0].kind == "comment" && added[0].author == "user")

            // Fresh buildSnapshot no longer shows CF-2 answerable.
            let afterBoard = try hub.loadBoardState()
            let afterDecision = try #require(afterBoard.snapshot.decisions.first { $0.card?.id == "CF-2" })
            if case .no = afterDecision.answer {} else {
                Issue.record("Expected CF-2 not to be answerable after user comment, got \(afterDecision.answer)")
            }
            #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
        }

        // Variant 1: settle(..., .undone) leaves no comment and marks the item failed.
        do {
            let hub = try ChatHub()
            defer { hub.stop() }
            let changesBefore = try hub.changes().count
            let commentsBefore = try hub.commentObjects("CF-2").count

            let board = try hub.loadBoardState()
            let context = chatContext(
                screen: .decisions,
                project: "Sample",
                openTask: nil,
                pickedDecision: "CF-2",
                pickedDeliverable: nil
            )
            let material = hub.material(selected: context.decisionCard, board: board)

            var session = ChatSession(support: hub.support)
            await session.ask(
                "Answer CF-2 so verification retries.",
                context: context,
                material: material,
                decisions: board.snapshot.decisions,
                run: hub.claudeRunner(replyFixture: "replies/s3-answer-decision.txt")
            )
            let item = try #require(session.turns.last?.proposals.first)
            let rawWrite = session.apply(item.id, current: try hub.freshCard("CF-2"))
            let write = try #require(rawWrite)
            guard case .outbox(let card, let answerText) = chatDispatch(write, lists: board.listMap) else {
                Issue.record("Expected .outbox dispatch")
                return
            }

            // Queue through the real Outbox, then undo before Outbox.delay elapses.
            let decision = try #require(board.snapshot.decisions.first { $0.card?.id == card })
            let ask = try #require(latestAsk(board.comments[card] ?? []))
            var outbox = Outbox()
            let queuedAt = Date()
            let addedToOutbox = outbox.add(
                card: card,
                title: decision.card?.name ?? card,
                text: answerText,
                typed: false,
                ask: ask,
                now: queuedAt
            )
            #expect(addedToOutbox)
            let queued = session.settle(card: card, event: .queued)
            #expect(queued)

            let takenBack = outbox.undo(card)
            #expect(takenBack?.id == card && takenBack?.text == answerText)
            #expect(outbox.items.isEmpty)

            // Even once Outbox.delay elapses, undo leaves no sendable item for AnswerSender.
            let dueAfterUndo = outbox.begin(card, now: queuedAt.addingTimeInterval(Outbox.delay))
            #expect(dueAfterUndo == nil)
            if let pending = dueAfterUndo {
                _ = await hub.answerSender().send(pending)
            }
            let undone = session.settle(card: card, event: .undone)
            #expect(undone)
            if case .failed(let message)? = session.proposal(id: item.id)?.state {
                #expect(message.contains("Undone"))
            } else {
                Issue.record("Expected .failed after .undone, got \(String(describing: session.proposal(id: item.id)?.state))")
            }
            #expect(try hub.commentObjects("CF-2").count == commentsBefore)
            #expect(try hub.changes().count == changesBefore)
            #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
        }

        // Variant 2: a newer dispatcher ask makes Apply stale, with the new question as the fresh before.
        do {
            let hub = try ChatHub()
            defer { hub.stop() }
            let board = try hub.loadBoardState()
            let context = chatContext(
                screen: .decisions,
                project: "Sample",
                openTask: nil,
                pickedDecision: "CF-2",
                pickedDeliverable: nil
            )
            let material = hub.material(selected: context.decisionCard, board: board)

            var session = ChatSession(support: hub.support)
            await session.ask(
                "Answer CF-2 so verification retries.",
                context: context,
                material: material,
                decisions: board.snapshot.decisions,
                run: hub.claudeRunner(replyFixture: "replies/s3-answer-decision.txt")
            )
            let item = try #require(session.turns.last?.proposals.first)
            #expect(item.state == .ready)

            // Newer dispatcher ask arrives on CF-2 before Apply.
            let newQuestion = "Should the webhook queue cap retries at 3 or 5?"
            let newAskComment = "Dispatcher | Sergio ask: \(newQuestion)\nReply with a comment on this card; I pass it on and resume."
            let (askStatus, _) = try hub.send(
                CherryWriter().comment(card: "CF-2", text: newAskComment),
                authorOverride: "dispatcher"
            )
            #expect(askStatus == 200)
            let changesAfterNewAsk = try hub.changes().count

            // Apply detects the newer open question, stays stale, and sets fresh before to the new question.
            let write = session.apply(item.id, current: try hub.freshCard("CF-2"))
            #expect(write == nil)
            if case .stale(let reason, let fresh)? = session.proposal(id: item.id)?.state {
                #expect(reason.contains("CF-2"))
                #expect(fresh?.proposal.before == newQuestion)
            } else {
                Issue.record("Expected stale proposal after newer ask, got \(String(describing: session.proposal(id: item.id)?.state))")
            }
            #expect(try hub.changes().count == changesAfterNewAsk)
            #expect(try hub.changes().filter { $0.author == "user" }.isEmpty)
            #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
        }
    }

    @Test("S4 turn 1 on Board, turn 2 on Deliverables resumes session, and newChat starts a new session and removes proposals.json")
    func s4MultiTurnAndNewChat() async throws {
        let hub = try ChatHub()
        defer { hub.stop() }
        let board = try hub.loadBoardState()
        let proposalsFile = ChatProposalStore(support: hub.support).fileURL

        var session = ChatSession(support: hub.support)

        // Turn 1 on Board.
        let ctx1 = chatContext(
            screen: .board,
            project: "Sample",
            openTask: "CF-1",
            pickedDecision: nil,
            pickedDeliverable: nil
        )
        await session.ask(
            "Where is CF-1 right now?",
            context: ctx1,
            material: hub.material(selected: ctx1.card, board: board),
            decisions: board.snapshot.decisions,
            run: hub.claudeRunner(replyFixture: "replies/s4-turn1.txt")
        )
        #expect(session.problem == nil)
        let session1 = try #require(session.id)
        #expect(FileManager.default.fileExists(atPath: proposalsFile.path))

        // Turn 2 on Deliverables.
        let ctx2 = chatContext(
            screen: .deliverables,
            project: "Sample",
            openTask: nil,
            pickedDecision: nil,
            pickedDeliverable: "Billing"
        )
        await session.ask(
            "What is the status of the Billing deliverable?",
            context: ctx2,
            material: hub.material(selected: nil, board: board),
            decisions: board.snapshot.decisions,
            run: hub.claudeRunner(replyFixture: "replies/s4-turn2.txt")
        )
        #expect(session.problem == nil)
        #expect(session.id == session1)

        // New chat removes proposals.json and drops the session.
        session.newChat()
        #expect(session.id == nil)
        #expect(session.turns.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: proposalsFile.path))

        // Turn 3 after newChat starts a brand-new --session-id.
        await session.ask(
            "Start over on Board.",
            context: ctx1,
            material: hub.material(selected: ctx1.card, board: board),
            decisions: board.snapshot.decisions,
            run: hub.claudeRunner(replyFixture: "replies/s4-new-chat.txt")
        )
        #expect(session.problem == nil)
        let session2 = try #require(session.id)
        #expect(session2 != session1)

        let launches = try hub.promptLaunches()
        try #require(launches.count == 3)

        // Launch 1: --session-id <session1>, no --resume.
        #expect(flagValue(launches[0], "--session-id") == session1)
        #expect(flagValue(launches[0], "--resume") == nil)

        // Launch 2: --resume <session1>, prompt names Deliverables.
        #expect(flagValue(launches[1], "--resume") == session1)
        #expect(flagValue(launches[1], "--session-id") == nil)
        let prompt2 = try #require(promptArgument(launches[1]))
        #expect(prompt2.contains("Screen: Deliverables"))
        #expect(prompt2.contains("Deliverable: Billing"))
        #expect(!prompt2.contains("Card: CF-1"))

        // Launch 3: new --session-id <session2>, no --resume.
        #expect(flagValue(launches[2], "--session-id") == session2)
        #expect(flagValue(launches[2], "--resume") == nil)
        #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
    }

    @Test("S5 one reply proposes create in To Do (meeting the contract) and move of CF-1 to Discarded")
    func s5CreateInToDoAndMoveToDiscarded() async throws {
        let hub = try ChatHub()
        defer { hub.stop() }
        let changesBefore = try hub.changes().count
        let board = try hub.loadBoardState()
        let context = chatContext(
            screen: .board,
            project: "Sample",
            openTask: "CF-1",
            pickedDecision: nil,
            pickedDeliverable: nil
        )
        let material = hub.material(selected: context.card, board: board)

        var session = ChatSession(support: hub.support)
        await session.ask(
            "Create a new To Do card in acme/sample with no dependencies for invoice retry metrics and move CF-1 to Discarded.",
            context: context,
            material: material,
            decisions: board.snapshot.decisions,
            run: hub.claudeRunner(replyFixture: "replies/s5-create-and-move.txt")
        )

        #expect(session.problem == nil)
        let launches = try hub.promptLaunches()
        try #require(launches.count == 1)

        // Prompt holds toDoContractRules.
        let prompt = try #require(promptArgument(launches[0]))
        #expect(prompt.contains(toDoContractRules))

        let proposals = session.turns.last?.proposals ?? []
        try #require(proposals.count == 2)
        let createItem = proposals[0]
        let moveItem = proposals[1]
        #expect(createItem.proposal.kind == .create && createItem.proposal.list == .toDo && createItem.state == .ready)
        #expect(moveItem.proposal.kind == .move && moveItem.proposal.card == "CF-1" && moveItem.proposal.list == .discarded && moveItem.state == .ready)

        // Nothing changed before Apply.
        #expect(try hub.changes().count == changesBefore)

        // Apply proposal 1: create in To Do.
        let rawCreateWrite = session.apply(createItem.id, current: nil)
        let createWrite = try #require(rawCreateWrite)
        guard case .request(let createReq) = chatDispatch(createWrite, lists: board.listMap) else {
            Issue.record("Expected .request dispatch for create")
            return
        }
        let (createStatus, _) = try hub.send(createReq)
        #expect(createStatus == 200)
        session.finished(createItem.id, ok: createStatus == 200)
        #expect(session.proposal(id: createItem.id)?.state == .applied)

        // Apply proposal 2: move CF-1 to Discarded.
        let rawMoveWrite = session.apply(moveItem.id, current: try hub.freshCard("CF-1"))
        let moveWrite = try #require(rawMoveWrite)
        guard case .request(let moveReq) = chatDispatch(moveWrite, lists: board.listMap) else {
            Issue.record("Expected .request dispatch for move")
            return
        }
        let (moveStatus, _) = try hub.send(moveReq)
        #expect(moveStatus == 200)
        session.finished(moveItem.id, ok: moveStatus == 200)
        #expect(session.proposal(id: moveItem.id)?.state == .applied)

        // Lists now show the new card in To Do and CF-1 in Discarded.
        let after = try hub.loadBoardState()
        let toDoCards = after.lists.first { $0.name == "To Do" }?.cards ?? []
        let discardedCards = after.lists.first { $0.name == "Discarded" }?.cards ?? []
        let backlogCards = after.lists.first { $0.name == "Backlog" }?.cards ?? []

        let createdCard = try #require(toDoCards.first { $0.name == "[Sample] Add invoice retry metrics" })
        let expectedDesc = try #require(createItem.proposal.after)
        #expect(!expectedDesc.isEmpty)
        #expect(createdCard.desc == expectedDesc)
        let knownIDs = Set(after.lists.flatMap(\.cards).flatMap { [$0.id, $0.shortLink] }.filter { !$0.isEmpty })
        #expect(toDoProblems(title: createdCard.name, desc: createdCard.desc, cardExists: { knownIDs.contains($0) }) == nil)
        #expect(try hub.cardDesc(createdCard.id) == expectedDesc)
        #expect(discardedCards.map(\.id).contains("CF-1"))
        #expect(!backlogCards.map(\.id).contains("CF-1"))

        let added = Array(try hub.changes().dropFirst(changesBefore))
        #expect(added.map(\.kind) == ["create", "move"])
        #expect(added.allSatisfy { $0.author == "user" })
        #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
    }

    @Test("Guards refuse a proposal for Other's card and a move to Building, with no write")
    func guardsRefuseOtherProjectAndBuildingMove() async throws {
        let hub = try ChatHub()
        defer { hub.stop() }
        let changesBefore = try hub.changes().count
        let otherDescBefore = try #require(try hub.cardDesc("CF-3"))

        let board = try hub.loadBoardState()
        let buildingBefore = board.lists.first { $0.name == "Building" }?.cards.map(\.id) ?? []
        let context = chatContext(
            screen: .board,
            project: "Sample",
            openTask: "CF-1",
            pickedDecision: nil,
            pickedDeliverable: nil
        )
        let material = hub.material(selected: context.card, board: board)

        var session = ChatSession(support: hub.support)
        await session.ask(
            "Edit CF-3 and move CF-1 straight into Building.",
            context: context,
            material: material,
            decisions: board.snapshot.decisions,
            run: hub.claudeRunner(replyFixture: "replies/guards-refused.txt")
        )

        // Initial launch + single fix retry, both refused.
        let launches = try hub.promptLaunches()
        try #require(launches.count == 2)
        #expect(flagValue(launches[1], "--resume") == session.id)

        let proposals = session.turns.last?.proposals ?? []
        try #require(proposals.count == 2)

        let otherProposal = try #require(proposals.first { $0.proposal.card == "CF-3" })
        let otherSnapshot = try #require(try hub.freshCard("CF-3"))
        let otherAfter = try #require(otherProposal.proposal.after)

        // The proposed edit itself satisfies the To Do contract and would be valid inside project Other.
        #expect(otherSnapshot.list == .toDo)
        #expect(toDoProblems(title: otherSnapshot.title, desc: otherAfter, cardExists: { _ in true }) == nil)
        if case .failure(let refusal) = validate(otherProposal.proposal, project: "Other", cards: [otherSnapshot], decisions: []) {
            Issue.record("Expected CF-3 edit to be valid for project Other, got refusal: \(refusal.reason)")
        }

        // In project Sample, chatMaterial excludes Other's card and validate refuses it on project isolation.
        #expect(!material.cards.contains { $0.id == "CF-3" })
        if case .refused(let reason) = otherProposal.state {
            #expect(reason == "Card CF-3 was not found on the board.")
        } else {
            Issue.record("Expected Other's card proposal to be refused, got \(otherProposal.state)")
        }
        switch validate(otherProposal.proposal, project: "Sample", cards: [otherSnapshot], decisions: board.snapshot.decisions) {
        case .failure(let refusal):
            #expect(refusal.reason == "Card CF-3 belongs to Other, not Sample.")
        case .success:
            Issue.record("Expected validate to refuse CF-3 on project ownership even when passed directly")
        }

        let buildingProposal = try #require(proposals.first { $0.proposal.kind == .move && $0.proposal.card == "CF-1" })
        if case .refused(let reason) = buildingProposal.state {
            #expect(reason.contains("Building"))
        } else {
            Issue.record("Expected move to Building to be refused, got \(buildingProposal.state)")
        }

        // Neither refused proposal can be applied.
        let otherWrite = session.apply(otherProposal.id, current: try hub.freshCard("CF-3"))
        let buildingWrite = session.apply(buildingProposal.id, current: try hub.freshCard("CF-1"))
        #expect(otherWrite == nil)
        #expect(buildingWrite == nil)

        // Zero writes reached the store, CF-3 is unchanged, and CF-1 stayed in Backlog.
        #expect(try hub.changes().count == changesBefore)
        #expect(try hub.cardDesc("CF-3") == otherDescBefore)
        let after = try hub.loadBoardState()
        #expect(after.lists.first { $0.name == "Backlog" }?.cards.map(\.id) == ["CF-1"])
        // Building holds exactly the cards it held before (CF-4, from the fixture, for S6).
        #expect(after.lists.first { $0.name == "Building" }?.cards.map(\.id) ?? [] == buildingBefore)
        #expect(hub.processHomes.allSatisfy { $0 == hub.home.path })
    }

    @Test("CF-396 S6 the answer that was three paragraphs comes as steps, a checklist and a commands block")
    func s6VisualAnswerInsteadOfParagraphs() async throws {
        let hub = try ChatHub()
        defer { hub.stop() }
        let board = try hub.loadBoardState()
        let context = chatContext(screen: .board, project: "Sample", openTask: "CF-1", pickedDecision: nil, pickedDeliverable: nil)

        // CF-4, on the board the store serves, is the card the credential command is for: in Building, and its Needs
        // access line names the key, so `cherry-flow run --card CF-4` finds it and may grant it.
        let material = hub.material(selected: context.card, board: board)
        let sandbox = try #require(material.cards.first { $0.id == "CF-4" })
        let stored = try #require(try hub.freshCard("CF-4"))
        #expect(stored.list == .building && credentialNeeds(desc: stored.desc) == ["BILLING_SANDBOX_KEY"])

        func answer(_ fixture: String) async throws -> ChatTurn {
            var session = ChatSession(support: hub.support)
            await session.ask(
                "How do I get CF-1 moving?",
                context: context,
                material: material,
                decisions: board.snapshot.decisions,
                run: hub.claudeRunner(replyFixture: fixture)
            )
            #expect(session.problem == nil)
            return try #require(session.turns.last)
        }

        // Before: three paragraphs of text, the commands buried in the last one.
        let before = try await answer("replies/s6-before-three-paragraphs.txt")
        #expect(before.blocks == nil)
        #expect(before.answer?.components(separatedBy: "\n\n").count == 3)
        #expect(before.answer?.contains("cherry-flow run --card CF-4 --") == true)

        // After: the same facts as visual blocks, at most three, every command in a commands block.
        let after = try await answer("replies/s6-visual.txt")
        #expect(after.answer == nil)
        let blocks = try #require(after.blocks)
        #expect(blocks.count <= 3)
        #expect(!blocks.contains { if case .note = $0 { true } else { false } })
        #expect(blocks.contains { switch $0 { case .steps, .checklist, .compare: true; default: false } })
        let commands = blocks.compactMap { if case .commands(let c) = $0 { c } else { nil } }.flatMap { $0 }
        let keyed = credentialRunPrefix + #"CF-4 -- sh -c 'printf "Authorization: Bearer %s" "$BILLING_SANDBOX_KEY" | curl -H @- https://sandbox.example.test/webhook'"#
        #expect(commands.map(\.command) == ["swift test --filter BillingTests", keyed])
        #expect(copyAllText(commands) == "swift test --filter BillingTests\n" + keyed)
        // The card it names may get the key: in Building, with the name on its Needs access line.
        #expect(sandbox.list == .building && credentialNeeds(desc: sandbox.desc) == ["BILLING_SANDBOX_KEY"])
        #expect(commandProblem(keyed, credentials: ["BILLING_SANDBOX_KEY"]) == nil)
        let prose = blocks.flatMap(\.texts).joined(separator: "\n")
        #expect(!prose.contains("swift test") && !prose.contains("cherry-flow run"))
        #expect(prose.contains("webhook schema") && prose.contains("half-to-even"))

        // The prompt sent asked for exactly that.
        let lastLaunch = try #require(try hub.promptLaunches().last)
        let prompt = try #require(promptArgument(lastLaunch))
        #expect(prompt.contains("Put every command the user should run in a `commands` block"))
        #expect(prompt.contains("Be short."))
    }
}
