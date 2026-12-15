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

// End-to-end tests for deleting feature drafts (CF-257): S1 to S5 run D1's `draftDeletionCheck` and `runDraftDeletion` with real
// effects: the real `feature-drafts-<board>.json`, the real folder of copies (`deleteFeatureFileFolder`), a real `Task` as the
// helper, and for S3/S4 a real `cherry-agent serve` on a temporary Unix socket with its own HOME and SQLite database.
// `Fixtures/draft-delete-e2e/board.json` is invented: three "Shelf labels" cards a draft created (one open, one in Done, one in
// Discarded) and "Expiry reminders", which belongs to no draft and must never move. No network, no account.

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Fixtures/draft-delete-e2e")
private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func ago(_ minutes: Double) -> Date { noon.addingTimeInterval(-minutes * 60) }
private let boardName = "Pantry board"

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

/// A real `cherry-agent serve` with the invented board imported, under a temporary HOME in /tmp.
private final class DraftHub: @unchecked Sendable {
    let home: URL
    var db: String { home.appendingPathComponent("db.sqlite").path }
    var socket: String { home.appendingPathComponent("agent.sock").path }
    let reader = TrelloReader(boardID: "b-draft-delete-e2e", key: "k", token: "t")

    private let served = Process()
    private let pipe = Pipe()
    private let output = ProcessOutput()
    private let exited = DispatchSemaphore(value: 0)
    private var servedStarted = false

    init() throws {
        // Short path under /tmp so the Unix socket path stays well below the 104-byte limit.
        home = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-draft-\(UUID().uuidString.prefix(8))")
        let dispatcher = home.appendingPathComponent("dispatcher")
        var setupComplete = false
        defer { if !setupComplete { stop() } }

        try FileManager.default.createDirectory(at: dispatcher, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("state.json"), to: dispatcher.appendingPathComponent("state.json"))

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

        var ready = false
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, served.isRunning {
            if output.text.split(separator: "\n").contains(where: { $0.hasPrefix("CherryAgent on ") }) { ready = true; break }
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
    }

    private func run(_ args: [String]) throws -> (Int32, String) {
        let p = Process()
        try configure(p, args)
        let out = Pipe()
        let collected = ProcessOutput()
        p.standardOutput = out
        p.standardError = out
        // Drain while it runs, so a child that never closes the pipe can't block us before the timeout starts.
        let handle = out.fileHandleForReading
        handle.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil } else { collected.append(chunk) }
        }
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try p.run()
        let timedOut = done.wait(timeout: .now() + .seconds(10)) == .timedOut
        if timedOut {
            if p.isRunning { p.terminate() }
            if done.wait(timeout: .now() + .seconds(2)) == .timedOut, p.processIdentifier > 0 {
                kill(p.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + .seconds(2))
            }
        }
        handle.readabilityHandler = nil
        if !timedOut {
            let tail = handle.readDataToEndOfFile()
            if !tail.isEmpty { collected.append(tail) }
        }
        try? handle.close()
        try #require(!timedOut, "cherry-agent \(args.first ?? "") timed out after 10s: \(collected.text)")
        return (p.terminationStatus, collected.text)
    }

    /// Sends a URLRequest over cherry-agent's Unix socket, exactly as `Web.load` in CherryFlow does.
    func send(_ request: URLRequest, authorOverride: String? = nil) throws -> (status: Int, data: Data) {
        var route = try #require(agentRoute(request), "Request did not route to cherry-agent: \(String(describing: request.url))")
        if let authorOverride { route.headers["X-Cherry-Author"] = authorOverride }
        let body = route.body.isEmpty && route.method == "GET" ? nil : route.body
        let reply = try #require(
            agentHTTP(socket: socket, method: route.method, target: route.target, headers: route.headers, body: body, timeout: 20),
            "No response from cherry-agent socket for \(route.method) \(route.target)"
        )
        return (reply.status, reply.data)
    }

    func lists() throws -> [TrelloList] {
        let (status, data) = try send(reader.board())
        try #require(status == 200, "GET lists failed: \(status)")
        return try decodeLists(data)
    }

    /// Card id → the name of the list it is in, read from the Store through the socket.
    func placement() throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try lists().flatMap { l in l.cards.map { ($0.id, l.name) } })
    }

    /// Card id by title, so the test never guesses the CF numbers `import` gives out.
    func id(_ title: String) throws -> String {
        try #require(try lists().flatMap(\.cards).first { $0.name.hasSuffix(title) }?.id, "no card named \(title)")
    }

    /// The board as `draftDeletionCheck` sees it in the app.
    func board() throws -> [FeatureCard] {
        featureCards(try lists(), dispatcher: DispatcherData())
    }

    func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
        if servedStarted {
            if served.isRunning { served.terminate() }
            if exited.wait(timeout: .now() + .seconds(5)) == .timedOut, served.processIdentifier > 0 {
                kill(served.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
            servedStarted = false
        }
        try? FileManager.default.removeItem(at: home)
    }
}

/// A temporary support folder holding the real drafts file and the real `feature-files/<draft>/` copies.
private struct DraftDisk {
    let support: URL
    var file: URL { featureDraftsFile(folder: support, board: boardName) }

    init() throws {
        support = FileManager.default.temporaryDirectory.appendingPathComponent("cf-draft-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    func write(_ drafts: [FeatureDraft]) throws {
        var book = FeatureDrafts()
        for d in drafts { book.save(d) }
        try saveFeatureDrafts(book, to: file)
    }

    func load() throws -> FeatureDrafts { try loadFeatureDrafts(from: file, now: noon).drafts }

    /// Copies one invented file into the draft's folder, as the app does when he attaches a document.
    @discardableResult
    func addCopy(_ draft: String, name: String) throws -> URL {
        let folder = featureFileFolder(base: support, draft: draft)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(name)
        try Data("invented notes for \(draft)\n".utf8).write(to: copy)
        return copy
    }

    func folderExists(_ draft: String) -> Bool {
        FileManager.default.fileExists(atPath: featureFileFolder(base: support, draft: draft).path)
    }

    /// Every copy in the draft's folder with its bytes, so a file rewritten under the same name is caught.
    func folderSnapshot(_ draft: String) throws -> [String: Data] {
        let folder = featureFileFolder(base: support, draft: draft)
        var out: [String: Data] = [:]
        for name in folderContents(draft) { out[name] = try Data(contentsOf: folder.appendingPathComponent(name)) }
        return out
    }

    func folderContents(_ draft: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: featureFileFolder(base: support, draft: draft).path).sorted()) ?? []
    }

    func remove() { try? FileManager.default.removeItem(at: support) }
}

/// Holds the helper until the test opens it. Not cancellable on purpose, like a helper's network call: cancellation in Swift
/// is cooperative, so the late reply still arrives. `reached()` lets the test wait until the helper is really parked here.
@MainActor
private final class Gate {
    private var opened = false
    private(set) var parked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { c in
            waiters.append(c)
            parked = true
            let w = watchers
            watchers = []
            for c in w { c.resume() }
        }
    }
    /// Returns once a helper is parked in `wait()`.
    func reached() async {
        if parked { return }
        await withCheckedContinuation { watchers.append($0) }
    }
    func open() {
        opened = true
        let w = waiters
        waiters = []
        for c in w { c.resume() }
    }
}

/// The deletion effects with real side effects: the drafts file on disk, the folder of copies, the Store behind the socket,
/// and the helper's real `Task`. UI-only steps (`clearState`, `closeFlow`) are recorded, since a SwiftUI click does not run in tests.
@MainActor
private final class DiskEffects: DraftDeletionEffects {
    let disk: DraftDisk
    let id: String
    let hub: DraftHub?
    var helper: Task<Bool, Never>?
    var calls: [String] = []
    var moved: [String] = []
    /// The HTTP status CherryAgent gave the discard, nil until it was sent.
    var discardStatus: Int?
    var helperCancelledAtSave: Bool?

    init(disk: DraftDisk, id: String, hub: DraftHub? = nil, helper: Task<Bool, Never>? = nil) {
        self.disk = disk
        self.id = id
        self.hub = hub
        self.helper = helper
    }

    var currentDrafts: FeatureDrafts { (try? disk.load()) ?? FeatureDrafts() }

    func cancelHelper() {
        calls.append("cancelHelper")
        helper?.cancel()
    }

    func discard(_ cards: [String]) async -> String? {
        calls.append("discard:\(cards.joined(separator: ","))")
        guard let hub else { return "No CherryAgent in this test" }
        do {
            let r = try hub.send(CherryWriter().discard(cards: cards), authorOverride: authorOverride)
            discardStatus = r.status
            let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any]
            guard r.status == 200 else { return "Not deleted. \(json?["error"] as? String ?? "CherryAgent answered with error \(r.status).")" }
            moved = json?["moved"] as? [String] ?? []
            return nil
        } catch {
            return "Not deleted. \(error)"
        }
    }

    /// Set to send the discard as someone other than the user, so the Agent answers with an error.
    var authorOverride: String?

    func markDiscarded(_ cards: [String]) { calls.append("markDiscarded:\(cards.joined(separator: ","))") }

    func save(_ drafts: FeatureDrafts) throws {
        calls.append("saveDrafts")
        helperCancelledAtSave = helper?.isCancelled
        try saveFeatureDrafts(drafts, to: disk.file)
    }

    func deleteFiles() throws {
        calls.append("deleteFiles")
        try deleteFeatureFileFolder(base: disk.support, draft: id)
    }

    func clearState() { calls.append("clearState") }
    func closeFlow() { calls.append("closeFlow") }
}

private func draft(_ id: String, _ description: String, created: [String: String] = [:], archivedAt: Date? = nil) -> FeatureDraft {
    var d = FeatureDraft(id: id, project: "Pantry", description: description, at: ago(90))
    if !created.isEmpty { d.markCreated(created, now: ago(60)) }
    d.archivedAt = archivedAt
    return d
}

@Suite struct DraftDeleteEndToEndTests {
    @Test("S1 trash removes an active and an archived draft for good")
    @MainActor
    func trashRemovesActiveAndArchived() async throws {
        let disk = try DraftDisk()
        defer { disk.remove() }
        try disk.write([
            draft("draft-active", "Shelf labels"),
            draft("draft-archived", "Old pantry idea", archivedAt: ago(30)),
            draft("draft-kept", "Expiry reminders"),
        ])
        try disk.addCopy("draft-active", name: "labels.pdf")
        try disk.addCopy("draft-archived", name: "old.txt")
        try disk.addCopy("draft-kept", name: "expiry.md")
        #expect(try disk.load().active.map(\.id).contains("draft-active"))
        #expect(try disk.load().archived.map(\.id) == ["draft-archived"])

        for id in ["draft-active", "draft-archived"] {
            let ctx = DraftDeletionContext(drafts: try disk.load(), id: id)
            guard case .allowed(let cards, let message) = draftDeletionCheck(ctx) else {
                Issue.record("deleting \(id) was refused")
                continue
            }
            #expect(cards.isEmpty)
            #expect(message == draftDeletionMessage(cards: 0))
            let effects = DiskEffects(disk: disk, id: id)
            #expect(await runDraftDeletion(ctx, effects: effects) == nil)
            #expect(effects.calls == ["saveDrafts", "deleteFiles", "clearState"])
        }

        // Read back from disk: neither list has them, and the other draft is untouched.
        let reread = try disk.load()
        #expect(reread.draft("draft-active") == nil)
        #expect(reread.draft("draft-archived") == nil)
        #expect(!reread.active.map(\.id).contains("draft-active"))
        #expect(reread.archived.isEmpty)
        #expect(reread.active.map(\.id) == ["draft-kept"])
        #expect(featureDraftIDs(in: disk.support) == ["draft-kept"])
        #expect(!disk.folderExists("draft-active"))
        #expect(!disk.folderExists("draft-archived"))
        #expect(disk.folderContents("draft-kept") == ["expiry.md"])
    }

    @Test("S2 deleting the open draft removes its files and closes the flow")
    @MainActor
    func deletingOpenDraftClosesFlow() async throws {
        let disk = try DraftDisk()
        defer { disk.remove() }
        try disk.write([draft("draft-open", "Shelf labels"), draft("draft-other", "Expiry reminders")])
        try disk.addCopy("draft-open", name: "labels.pdf")
        try disk.addCopy("draft-open", name: "sketch.png")
        try disk.addCopy("draft-other", name: "expiry.md")
        #expect(disk.folderContents("draft-open") == ["labels.pdf", "sketch.png"])

        let ctx = DraftDeletionContext(drafts: try disk.load(), id: "draft-open", shown: true)
        let effects = DiskEffects(disk: disk, id: "draft-open")
        #expect(await runDraftDeletion(ctx, effects: effects) == nil)

        #expect(effects.calls == ["saveDrafts", "deleteFiles", "clearState", "closeFlow"])
        #expect(effects.calls.last == "closeFlow")
        #expect(try disk.load().draft("draft-open") == nil)
        #expect(!disk.folderExists("draft-open"))
        #expect(disk.folderContents("draft-other") == ["expiry.md"])
        #expect(try disk.load().draft("draft-other") != nil)

        // A draft that is not on screen does not close the flow.
        let other = DraftDeletionContext(drafts: try disk.load(), id: "draft-other", shown: false)
        let otherEffects = DiskEffects(disk: disk, id: "draft-other")
        #expect(await runDraftDeletion(other, effects: otherEffects) == nil)
        #expect(!otherEffects.calls.contains("closeFlow"))
        #expect(!disk.folderExists("draft-other"))
    }

    @Test("S3 created cards go to Discarded")
    @MainActor
    func createdCardsGoToDiscarded() async throws {
        let hub = try DraftHub()
        defer { hub.stop() }
        let open = try hub.id("Shelf labels: data model")
        let done = try hub.id("Shelf labels: print sheet")
        let dropped = try hub.id("Shelf labels: colour picker")
        let other = try hub.id("Expiry reminders")
        let missing = "CF-999"
        let before = try hub.placement()
        let listsBefore = try hub.lists()
        #expect(before[open] == "Backlog")
        #expect(before[done] == "Done")
        #expect(before[dropped] == "Discarded")
        #expect(before[missing] == nil)

        let created = ["D1": open, "D2": done, "D3": dropped, "D4": missing]

        // Variant first: the Agent answers with an error, so the draft and every card stay as they were.
        do {
            let disk = try DraftDisk()
            defer { disk.remove() }
            try disk.write([draft("draft-made", "Shelf labels", created: created)])
            try disk.addCopy("draft-made", name: "labels.pdf")
            let bytes = try Data(contentsOf: disk.file)
            let ctx = DraftDeletionContext(drafts: try disk.load(), id: "draft-made", board: try hub.board())
            let effects = DiskEffects(disk: disk, id: "draft-made", hub: hub)
            effects.authorOverride = "dispatcher"
            let problem = await runDraftDeletion(ctx, effects: effects)
            // Only the user may discard: the Agent refuses the dispatcher with 403.
            #expect(effects.discardStatus == 403)
            #expect(problem?.hasPrefix("Not deleted.") == true, "got \(String(describing: problem))")
            #expect(effects.calls == ["discard:\(open)"])
            #expect(try Data(contentsOf: disk.file) == bytes)
            #expect(try disk.load().draft("draft-made")?.created == created)
            #expect(disk.folderContents("draft-made") == ["labels.pdf"])
            // Whole lists, card fields included, not only which list each card is in.
            #expect(try hub.lists() == listsBefore)
        }

        let disk = try DraftDisk()
        defer { disk.remove() }
        try disk.write([draft("draft-made", "Shelf labels", created: created)])
        try disk.addCopy("draft-made", name: "labels.pdf")
        let ctx = DraftDeletionContext(drafts: try disk.load(), id: "draft-made", board: try hub.board())

        // The confirmation counts only the open card: Done, Discarded and the missing id are left out.
        guard case .allowed(let cards, let message) = draftDeletionCheck(ctx) else {
            Issue.record("deletion was refused")
            return
        }
        #expect(cards == [open])
        // Written out by hand, so a wrong count or plural in `draftDeletionMessage` can't pass.
        #expect(message == "Its 1 open card goes to Discarded on the board. The draft is gone for good; this can't be undone.")

        let effects = DiskEffects(disk: disk, id: "draft-made", hub: hub)
        #expect(await runDraftDeletion(ctx, effects: effects) == nil)
        #expect(effects.calls == ["discard:\(open)", "markDiscarded:\(open)", "saveDrafts", "deleteFiles", "clearState"])
        #expect(effects.moved == [open])

        let after = try hub.placement()
        #expect(after[open] == "Discarded")
        #expect(after[done] == "Done")
        #expect(after[dropped] == "Discarded")
        #expect(after[other] == before[other])
        #expect(after.count == before.count)
        #expect(try disk.load().draft("draft-made") == nil)
        #expect(!disk.folderExists("draft-made"))
    }

    @Test("S4 cancel changes nothing")
    @MainActor
    func cancelChangesNothing() async throws {
        let hub = try DraftHub()
        defer { hub.stop() }
        let open = try hub.id("Shelf labels: data model")
        let done = try hub.id("Shelf labels: print sheet")
        let disk = try DraftDisk()
        defer { disk.remove() }
        try disk.write([
            draft("draft-made", "Shelf labels", created: ["D1": open, "D2": done]),
            draft("draft-archived", "Old pantry idea", archivedAt: ago(30)),
        ])
        try disk.addCopy("draft-made", name: "labels.pdf")
        let bytes = try Data(contentsOf: disk.file)
        let folder = try disk.folderSnapshot("draft-made")
        let lists = try hub.lists()

        // The dialog opens (the check runs) and he presses Cancel: nothing else runs.
        for id in ["draft-made", "draft-archived"] {
            let ctx = DraftDeletionContext(drafts: try disk.load(), id: id, board: try hub.board(), shown: true)
            guard case .allowed = draftDeletionCheck(ctx) else {
                Issue.record("the check refused \(id)")
                continue
            }
        }

        #expect(try Data(contentsOf: disk.file) == bytes)
        #expect(try disk.folderSnapshot("draft-made") == folder)
        #expect(folder.keys.sorted() == ["labels.pdf"])
        #expect(try hub.lists() == lists)
    }

    @Test("S5 the helper's task is cancelled and a late reply does not restore")
    @MainActor
    func helperCancelledAndLateReplyDoesNotRestore() async throws {
        let disk = try DraftDisk()
        defer { disk.remove() }
        try disk.write([draft("draft-busy", "Shelf labels"), draft("draft-other", "Expiry reminders")])
        try disk.addCopy("draft-busy", name: "labels.pdf")
        let revision = try #require(try disk.load().draft("draft-busy")).revision

        // The helper: a real Task waiting on the interviewer's reply, which then writes it to the drafts file.
        let gate = Gate()
        let helper = Task { @MainActor () -> Bool in
            await gate.wait()
            var drafts = (try? disk.load()) ?? FeatureDrafts()
            let applied = drafts.apply(.started(feature: "Late shelf labels", size: .small), to: "draft-busy", revision: revision, now: ago(1))
            if applied { try? saveFeatureDrafts(drafts, to: disk.file) }
            return applied
        }
        // The helper must really be waiting for its reply before anything is deleted.
        await gate.reached()
        #expect(gate.parked)

        // While cards are being created, deletion is refused and nothing changes.
        do {
            let bytes = try Data(contentsOf: disk.file)
            let copies = try disk.folderSnapshot("draft-busy")
            let ctx = DraftDeletionContext(drafts: try disk.load(), id: "draft-busy", working: "Creating the cards")
            let effects = DiskEffects(disk: disk, id: "draft-busy", helper: helper)
            #expect(await runDraftDeletion(ctx, effects: effects) == refusalText(.creatingCards))
            #expect(effects.calls.isEmpty)
            #expect(!helper.isCancelled)
            #expect(try Data(contentsOf: disk.file) == bytes)
            #expect(try disk.folderSnapshot("draft-busy") == copies)
            #expect(copies.keys.sorted() == ["labels.pdf"])
        }

        // While the interviewer is thinking, deletion cancels the helper before the drafts are saved.
        let ctx = DraftDeletionContext(drafts: try disk.load(), id: "draft-busy", working: "Asking the interviewer")
        let effects = DiskEffects(disk: disk, id: "draft-busy", helper: helper)
        #expect(await runDraftDeletion(ctx, effects: effects) == nil)
        #expect(effects.calls == ["cancelHelper", "saveDrafts", "deleteFiles", "clearState"])
        #expect(effects.helperCancelledAtSave == true)
        #expect(helper.isCancelled)

        // The reply arrives late: it is not applied and the draft stays gone.
        gate.open()
        #expect(await helper.value == false)
        let reread = try disk.load()
        #expect(reread.draft("draft-busy") == nil)
        #expect(reread.draft("draft-other") != nil)
        #expect(!disk.folderExists("draft-busy"))
    }
}
