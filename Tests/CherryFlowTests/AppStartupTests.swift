import Foundation
import Testing
@testable import CherryCore
@testable import CherryFlow

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct AppStartupTests {
    private typealias Reply = (status: Int?, data: Data)

    private final class SuspendedRead {
        let entered: AsyncStream<Void>
        private let signal: AsyncStream<Void>.Continuation
        private var response: CheckedContinuation<Reply, Never>?

        init() {
            (entered, signal) = AsyncStream.makeStream()
        }

        func read() async -> Reply {
            await withCheckedContinuation {
                response = $0
                signal.yield()
                signal.finish()
            }
        }

        func finish(with reply: Reply) {
            response?.resume(returning: reply)
            response = nil
        }
    }

    private struct Fixture {
        let folder: URL
        private let previousStore = Web.store

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"cards":{}}"#.utf8).write(to: folder.appendingPathComponent("state.json"))
            try Data().write(to: folder.appendingPathComponent("events.jsonl"))
            try configure("orchard")
        }

        func configure(_ board: String) throws {
            let id = folder.lastPathComponent + board
            // No `keychain`: Cherry Flow's own store must load without it.
            let config = #"{"boardId":"\#(id)","store":{"kind":"cherry","socket":"\#(board)"}}"#
            try Data(config.utf8).write(to: folder.appendingPathComponent("config.json"))
        }

        func cleanUp() {
            Web.store = previousStore
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func board(_ project: String, ready: String = "ready", waiting: Bool = true) -> Reply {
        let json = """
            [{"id":"list-ready","name":"Ready","idBoard":"canonical","cards":[\(card(ready, project: project))]},
             {"id":"list-wait","name":"Needs Sergio","idBoard":"canonical","cards":[\(waiting ? card("question", project: project) : "")]}]
            """
        return (200, Data(json.utf8))
    }

    private func card(_ id: String, project: String) -> String {
        #"{"id":"\#(id)","shortLink":"\#(id)","name":"[\#(project)] Card","desc":"Topic: Checkout","dateLastActivity":"2026-12-01T12:00:00Z"}"#
    }

    private func question(_ text: String) -> Reply {
        (200, Data(#"[{"date":"2026-12-01T11:00:00Z","data":{"text":"Dispatcher | Sergio ask: \#(text)"}}]"#.utf8))
    }

    @Test func selectionWorksWhileCommentsAreSuspended() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = AppModel(sample: true, dispatcherFolder: fixture.folder.path)
        model.readFiles()
        let comments = SuspendedRead()
        let poll = Task {
            await model.readBoardAndActivity(initial: true, includeT3: false) { request, _ in
                if request.url?.path.hasSuffix("/actions") == true { return await comments.read() }
                return board("Orchard")
            }
        }
        for await _ in comments.entered {
            #expect(model.loaded)
            #expect(Set(model.snapshot.tasks.map(\.id)) == ["ready", "question"])
            #expect(model.snapshot.decisions.first?.card?.id == "question")
            #expect(model.snapshot.decisions.first?.ask == nil)
            #expect(model.snapshot.decisions.first?.question == coreText("The latest question could not be read. Open the card.", table: "Shell"))
            #expect(model.boardLists.problem == nil)
            model.selectProject("Orchard")
            model.selectProject("Harbor")
            #expect(model.boardSelection.columns.allSatisfy { $0.tasks.isEmpty })
            model.selectProject("Orchard")
            model.topic = "Checkout"
            #expect(model.boardSelection.columns.flatMap(\.tasks).contains { $0.id == "ready" })
        }
        comments.finish(with: question("Which size should we use?"))
        #expect(await poll.value)
        #expect(model.snapshot.decisions.first?.ask?.text == "Which size should we use?")
        #expect(model.project == "Orchard")
        #expect(model.topic == "Checkout")
        #expect(model.boardSelection.columns == model.snapshot.columns(project: "Orchard", topic: "Checkout"))
    }

    @Test func boardAndCommentFailuresRecoverOnNextPoll() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = AppModel(sample: true, dispatcherFolder: fixture.folder.path)
        model.readFiles()
        await model.readBoardAndActivity(initial: true, includeT3: false) { _, _ in (503, Data()) }
        #expect(!model.loaded)
        #expect(model.boardLists.problem != nil)

        model.hurryBoard()
        await model.readBoardAndActivity(initial: true, includeT3: false) { request, _ in
            request.url?.path.hasSuffix("/actions") == true ? (503, Data()) : board("Orchard")
        }
        #expect(model.loaded)
        #expect(model.snapshot.decisions.first?.ask == nil)
        #expect(model.boardLists.problem != nil)

        model.hurryBoard()
        await model.readBoardAndActivity(initial: false, includeT3: false) { request, _ in
            request.url?.path.hasSuffix("/actions") == true ? question("Recovered question") : board("Orchard")
        }
        #expect(model.snapshot.decisions.first?.ask?.text == "Recovered question")
        #expect(model.boardLists.problem == nil)
    }

    @Test(arguments: [false, true]) func discardsPreviousOrigin(waitForComments: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = AppModel(sample: true, dispatcherFolder: fixture.folder.path)
        model.readFiles()
        let old = SuspendedRead()
        let first = Task {
            await model.readBoardAndActivity(initial: true, includeT3: false) { request, _ in
                if waitForComments, request.url?.path.hasSuffix("/lists") == true { return board("Orchard") }
                return await old.read()
            }
        }
        for await _ in old.entered {
            do { try fixture.configure("harbor") }
            catch {
                old.finish(with: (nil, Data()))
                throw error
            }
            model.readFiles()
            model.hurryBoard()
            #expect(await model.readBoardAndActivity(initial: true, includeT3: false) { request, _ in
                request.url?.path.hasSuffix("/actions") == true ? question("New question") : board("Harbor", ready: "new")
            })
        }
        old.finish(with: waitForComments ? question("Old question") : board("Orchard"))
        #expect(await !first.value)
        #expect(model.snapshot.projects == ["Harbor"])
        #expect(Set(model.snapshot.tasks.map(\.id)) == ["new", "question"])
        #expect(model.snapshotStore == .cherry(socket: "harbor"))
        #expect(model.snapshot.decisions.first?.ask?.text == "New question")
        #expect(model.boardLists.problem == nil)
    }

    @Test func configWithoutAStoreShowsAnErrorAndSendsNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try Data(#"{"boardId":"orchard"}"#.utf8).write(to: fixture.folder.appendingPathComponent("config.json"))
        let model = AppModel(sample: true, dispatcherFolder: fixture.folder.path)
        model.readFiles()
        await model.readBoardAndActivity(initial: true, includeT3: false) { request, _ in
            Issue.record("sent \(request)")
            return (200, Data())
        }
        #expect(model.store == .unavailable)
        #expect(!model.loaded)
        #expect(model.boardLists.problem != nil)
    }

    @Test func startIsIdempotentBeforeAndAfterPublication() async throws {
        let model = AppModel(sample: true)
        let started = try #require(model.start())
        #expect(model.start() == nil)
        await started.value
        #expect(model.loaded)
        #expect(model.task("sample-92")?.project == "Billing")
        #expect(model.task("sample-93")?.project == "Mobile")
        model.project = "Mobile"
        #expect(model.start() == nil)
        #expect(model.project == "Mobile")
    }
}
