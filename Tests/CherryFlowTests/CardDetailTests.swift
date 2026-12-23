import Foundation
import Testing
@testable import CherryCore
@testable import CherryFlow

@Suite @MainActor struct CardDetailTests {
    enum Opening: CaseIterable {
        case first, reopening, deepLink

        @MainActor func show(_ card: String, on model: AppModel) throws {
            if self == .deepLink {
                model.open(try #require(URL(string: "cherryflow://card/\(card)")))
            } else {
                model.openTask = nil
                model.openTask = card
            }
        }
    }

    @Test("CF-512 live panel paths keep the selected details across reversed replies and recovery", arguments: Opening.allCases)
    func openingDetails(_ opening: Opening) async throws {
        let fixture = DetailFixture()
        let model = fixture.model
        let card = "a"
        let previous = [fixture.comment("Previous")]
        let latest = [fixture.comment("Latest")]
        if opening == .reopening {
            try Opening.first.show(card, on: model)
            let seed = try #require(await fixture.nextRequest())
            #expect(await seed.finish(previous, on: model))
            model.openTask = nil
        }
        let olderTask = try #require(model.loadDetails("b"))
        let older = try #require(await fixture.nextRequest())
        #expect(older.card == "b")

        try opening.show(card, on: model)
        let newer = try #require(await fixture.nextRequest())
        #expect(newer.card == card)
        #expect(model.panelTask?.id == card)
        #expect(model.detailDescription(card) == "Description A")
        #expect(model.panelComments(card)?.comments == (opening == .reopening ? previous : nil))
        #expect(!(await newer.finish(nil, on: model)))
        older.reply.resume(returning: [fixture.comment("Only B")])
        await olderTask.value
        #expect(model.panelTask?.id == card)
        #expect(model.panelComments("b")?.comments == [fixture.comment("Only B")])
        #expect(model.panelComments(card)?.problem != nil)
        #expect(model.panelComments(card)?.comments == (opening == .reopening ? previous : []))
        #expect(model.panelComments(card)?.hasReadComments == (opening == .reopening))

        try opening.show(card, on: model)
        let retry = try #require(await fixture.nextRequest())
        #expect(retry.card == card)
        #expect(await retry.finish(latest, on: model))
        #expect(model.panelComments(card) == CardDetails(comments: latest))

        try opening.show(card, on: model)
        let empty = try #require(await fixture.nextRequest())
        #expect(empty.card == card)
        #expect(await empty.finish([], on: model))
        #expect(model.panelComments(card) == CardDetails(comments: []))
        #expect(model.panelTask?.id == card)
        #expect(model.detailDescription(card) == "Description A")
        #expect(fixture.requestCount == (opening == .reopening ? 5 : 4))
    }

    @Test("CF-512 duplicate openings share a request and returning from B replaces A")
    func reopensOutOfOrder() async throws {
        let fixture = DetailFixture()
        let model = fixture.model
        var callbacks: [Bool] = []
        let prior = try #require(model.loadDetails("a") { callbacks.append($0) })
        let oldA = try #require(await fixture.nextRequest())
        try Opening.first.show("a", on: model)
        try Opening.reopening.show("a", on: model)
        try Opening.deepLink.show("a", on: model)
        #expect(model.panelComments("a") == nil)
        try Opening.first.show("b", on: model)
        let b = try #require(await fixture.nextRequest())
        #expect(b.card == "b")
        try Opening.deepLink.show("a", on: model)
        let newA = try #require(await fixture.nextRequest())
        #expect(newA.card == "a")

        let posted = fixture.comment("Posted locally")
        let saved = "Repos: maple/frontend, maple/server\nDepends on: none\n\nEdited"
        model.noteSentComment("a", posted)
        model.applySavedCardDescription("a", desc: saved, origin: model.currentCardRelationsOrigin)
        #expect(model.panelComments("a")?.hasReadComments == false)
        #expect(await newA.finish([fixture.comment("New A")], on: model))
        #expect(await b.finish([fixture.comment("Only B")], on: model))
        oldA.reply.resume(returning: [fixture.comment("Old A")])
        await prior.value
        #expect(model.panelTask?.id == "a")
        #expect(model.detailDescription("a") == saved)
        #expect(model.panelComments("a")?.comments == [posted, fixture.comment("New A")])
        #expect(callbacks == [true])
        #expect(fixture.requestCount == 3)
    }

    @Test("CF-512 changing the board rejects the old source and its callback")
    func changesOrigin() async throws {
        let fixture = DetailFixture()
        let model = fixture.model
        var callbacks: [Bool] = []
        let prior = try #require(model.loadDetails("a") { callbacks.append($0) })
        let old = try #require(await fixture.nextRequest())
        try Opening.first.show("a", on: model)
        fixture.installBoard("second-board", description: "New board description")
        #expect(model.panelTask == nil)
        #expect(model.panelComments("a") == nil)
        #expect(callbacks == [false])

        try Opening.deepLink.show("a", on: model)
        let newer = try #require(await fixture.nextRequest())
        #expect(newer.board == "second-board")
        #expect(await newer.finish([fixture.comment("New origin")], on: model))
        old.reply.resume(returning: [fixture.comment("Old origin")])
        await prior.value
        #expect(model.panelTask?.id == "a")
        #expect(model.detailDescription("a") == "New board description")
        #expect(model.panelComments("a")?.comments == [fixture.comment("New origin")])
        #expect(callbacks == [false])
    }

    @Test("CF-512 a saved relation edit immediately changes the panel description")
    func savedRelations() async throws {
        let model = AppModel(sample: true)
        let startup = try #require(model.start())
        await startup.value
        let task = try #require(model.snapshot.tasks.first)
        model.openTask = task.id
        let before = model.panelComments(task.id)
        let saved = "Repos: maple/frontend, maple/server\nDepends on: none\n\n## Goal\nEdited description"
        model.applySavedCardDescription(task.id, desc: saved, origin: model.currentCardRelationsOrigin)
        #expect(model.detailDescription(task.id) == saved)
        #expect(model.displayedCardRepos(for: task) == ["maple/frontend", "maple/server"])
        #expect(model.panelComments(task.id) == before)
    }
}

@MainActor private final class DetailFixture {
    struct Request {
        let card: String
        let board: String?
        let reply: CheckedContinuation<[TrelloComment]?, Never>

        @MainActor func finish(_ comments: [TrelloComment]?, on model: AppModel) async -> Bool {
            await withCheckedContinuation { result in
                let duplicate = model.loadDetails(card) { result.resume(returning: $0) }
                #expect(duplicate == nil)
                reply.resume(returning: comments)
            }
        }
    }

    private static let date = Date(timeIntervalSince1970: 1_700_000_000)
    let model: AppModel
    private var requests: AsyncStream<Request>.Iterator
    private let calls: RequestCount

    private final class RequestCount { var value = 0 }
    var requestCount: Int { calls.value }

    init() {
        let stream = AsyncStream.makeStream(of: Request.self)
        let calls = RequestCount()
        self.calls = calls
        requests = stream.stream.makeAsyncIterator()
        model = AppModel(sample: false, store: .cherry(socket: "/invented/detail-test.sock")) { card, origin in
            calls.value += 1
            return await withCheckedContinuation { stream.continuation.yield(Request(card: card, board: origin.boardID, reply: $0)) }
        }
        installBoard("first-board", description: "Description A")
    }

    func nextRequest() async -> Request? {
        var iterator = requests
        let next = await iterator.next()
        requests = iterator
        return next
    }

    func installBoard(_ board: String, description: String) {
        let origin = CardRelationsOrigin(folder: model.folder, store: model.store, trelloStore: model.store, boardID: board,
                                         canonicalBoardID: board, sample: false)
        let cards = [
            TrelloCard(id: "a", shortLink: "first", name: "[Maple] First", desc: description, labels: [], lastActivity: Self.date),
            TrelloCard(id: "b", shortLink: "second", name: "[Maple] Second", desc: "Description B", labels: [], lastActivity: Self.date)
        ]
        model.receiveBoard([TrelloList(name: "Ready", cards: cards)], origin: origin, begun: Self.date)
        model.rebuild()
    }

    func comment(_ text: String) -> TrelloComment {
        TrelloComment(at: Self.date, text: text)
    }
}
