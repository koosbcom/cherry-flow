import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CherryCore

/// A `1/boards/*/lists` reply as CherryAgent sends it, lists out of the Mac's order. Every name in it is invented.
private let listsReply = json("""
[
 {"id":"l-backlog","name":"Backlog","cards":[{"id":"CF-9","shortLink":"sl9","name":"[Storefront] Later","desc":"","labels":[],"dateLastActivity":"2026-12-08T11:00:00.000Z"}]},
 {"id":"l-todo","name":"To Do","cards":[
   {"id":"CF-1","shortLink":"sl1","name":"[Storefront] Keep the cart · to do (priority 3)","desc":"Topic: Checkout\\nRepo: acme/shop","labels":[],"dateLastActivity":"2026-12-08T11:00:00.000Z"},
   {"id":"CF-2","shortLink":"sl2","name":"[Garden] Water plan","desc":"","labels":[{"id":"x","name":"Watering"}],"dateLastActivity":"2026-12-08T11:00:00.000Z"}]},
 {"id":"l-done","name":"Done","cards":[
   {"id":"CF-3","shortLink":"sl3","name":"[Storefront] Shipped","desc":"","labels":[],"dateLastActivity":"2026-12-08T10:00:00.000Z"},
   {"id":"CF-4","shortLink":"sl4","name":"[Storefront] Long ago","desc":"","labels":[],"dateLastActivity":"2026-11-01T10:00:00.000Z"}]},
 {"id":"l-ready","name":"Ready","cards":[]},
 {"id":"l-building","name":"Building","cards":[{"id":"CF-5","shortLink":"sl5","name":"[Storefront] In the works","desc":"Topic: Checkout","labels":[],"dateLastActivity":"2026-12-08T11:30:00.000Z"}]},
 {"id":"l-verifying","name":"Verifying","cards":[]},
 {"id":"l-needs","name":"Needs Sergio","cards":[{"id":"CF-6","shortLink":"sl6","name":"[Garden] Pick a hose","desc":"","labels":[],"dateLastActivity":"2026-12-08T11:30:00.000Z"}]},
 {"id":"l-discarded","name":"Discarded","cards":[]}
]
""")

@Suite struct RemoteBoardTests {
    private func board() throws -> RemoteBoard { try RemoteBoard(lists: listsReply, now: noon) }
    private func find(_ id: String) throws -> RemoteCard { try #require(try board().card(id)) }

    @Test("A lists reply gives the Mac's columns in the Mac's order with the right card counts")
    func columnOrder() throws {
        let b = try board()
        #expect(b.columns.map(\.kind) == ListKind.columns)
        #expect(b.columns.map(\.kind) == [.toDo, .ready, .building, .verifying, .needsYou, .done])
        #expect(b.columns.map(\.cards.count) == [2, 0, 1, 0, 1, 1]) // Done older than a week is left out, as on the Mac
        #expect(b.columns.first?.cards.map(\.id) == ["CF-1", "CF-2"])
    }

    @Test("Titles, project and topic are parsed as the Mac parses them")
    func cardParsing() throws {
        let c = try find("CF-1")
        #expect(c.project == "Storefront")
        #expect(c.title == "Keep the cart")
        #expect(c.topic == "Checkout")
        #expect(c.desc.hasPrefix("Topic: Checkout"))
        #expect(c.list == .toDo)
        #expect(try find("CF-2").topic == "Watering")
        #expect(try find("CF-6").list == .needsYou)
    }

    @Test("A card in Doing moves to Ready, Backlog or Discarded; a Done card does not move")
    func moves() throws {
        #expect(RemoteBoard.moves(for: try find("CF-5")) == [.ready, .backlog, .discarded])
        #expect(RemoteBoard.moves(for: try find("CF-3")) == [])
        #expect(RemoteBoard.moves(for: try find("CF-1")) == [.ready, .backlog, .discarded])
    }

    @Test("Empty and over-long comments are refused; 16,384 UTF-16 units are fine")
    func commentLimits() {
        #expect(RemoteBoard.commentProblem(String(repeating: "a", count: 16_385)) != nil)
        #expect(RemoteBoard.commentProblem("") != nil)
        #expect(RemoteBoard.commentProblem("  \n ") != nil)
        #expect(RemoteBoard.commentProblem(String(repeating: "a", count: 16_384)) == nil)
        #expect(RemoteBoard.commentProblem(String(repeating: "😀", count: 8_193)) != nil) // 16,386 UTF-16 units
        #expect(RemoteBoard.commentProblem("Looks good") == nil)
    }

    @Test("The move the iPad sends is the request CherryWriter builds for the Mac")
    func moveRequestMatchesMac() async throws {
        let b = try board(), c = try find("CF-5")
        let mine = try #require(b.moveRequest(c, to: .backlog))
        let mac = try #require(agentRoute(CherryWriter().move(card: "CF-5", toList: "l-backlog")))
        #expect(mine == mac)
        #expect(b.moveRequest(try find("CF-3"), to: .ready) == nil) // never from Done
        #expect(b.moveRequest(c, to: .verifying) == nil)

        let (session, host) = StubProtocol.session(.status(200, Data("{}".utf8)))
        let agent = try #require(RemoteAgent(base: URL(string: "https://\(host)")!, token: "t", session: session))
        _ = await agent.send(mine)
        let seen = try #require(StubProtocol.requests(host).first)
        let macURL = try #require(CherryWriter().move(card: "CF-5", toList: "l-backlog").url)
        #expect(seen.method == "PUT")
        #expect(seen.url.path == macURL.path)
        #expect(seen.url.query == macURL.query)
        #expect(seen.body == (CherryWriter().move(card: "CF-5", toList: "l-backlog").httpBody ?? Data()))
    }

    @Test("The comment the iPad sends is the request CherryWriter builds for the Mac")
    func commentRequestMatchesMac() async throws {
        let text = "Ship it & thanks: 100%"
        let mine = try #require(RemoteBoard.commentRequest(card: "CF-1", text: text))
        let macRequest = CherryWriter().comment(card: "CF-1", text: text)
        #expect(mine == agentRoute(macRequest))
        #expect(RemoteBoard.commentRequest(card: "CF-1", text: "") == nil)

        let (session, host) = StubProtocol.session(.status(200, Data("{}".utf8)))
        let agent = try #require(RemoteAgent(base: URL(string: "https://\(host)")!, token: "t", session: session))
        _ = await agent.send(mine)
        let seen = try #require(StubProtocol.requests(host).first)
        #expect(seen.method == "POST")
        #expect(seen.url.path == macRequest.url?.path)
        #expect(seen.body == macRequest.httpBody)
        #expect(seen.headers["Content-Type"] == macRequest.value(forHTTPHeaderField: "Content-Type"))
    }

    @Test("The comment is sent trimmed, as the Mac sends it")
    func commentTrimmed() throws {
        #expect(RemoteBoard.commentRequest(card: "CF-1", text: "  Hi \n") == agentRoute(CherryWriter().comment(card: "CF-1", text: "Hi")))
    }

    @Test("Board and comment reads are GETs the iPad's listener allows")
    func reads() {
        #expect(RemoteBoard.boardRequest.method == "GET")
        #expect(RemoteBoard.boardRequest.target.hasPrefix("/1/boards/"))
        #expect(RemoteBoard.boardRequest.target.contains("/lists"))
        let r = RemoteBoard.commentsRequest(card: "CF-1")
        #expect(r.method == "GET")
        #expect(r.target == "/1/cards/CF-1/actions?filter=commentCard&limit=50")
    }

    @Test("Move and comment replies are worded as on the Mac")
    func wording() {
        #expect(RemoteBoard.moveMessage(status: 200, data: Data(), to: .backlog) == "Moved to Backlog")
        #expect(RemoteBoard.moveMessage(status: 400, data: json(#"{"error":"No such list."}"#), to: .ready) == "Not moved. No such list.")
        #expect(RemoteBoard.moveMessage(status: 500, data: Data(), to: .ready) == "Not moved. CherryAgent answered with error 500.")
        #expect(RemoteBoard.moveMessage(status: nil, data: Data(), to: .ready) == "Not moved. Couldn't reach your Mac.")
        #expect(RemoteBoard.commentMessage(status: 200, data: Data()) == "Comment added")
        #expect(RemoteBoard.commentMessage(status: nil, data: Data()) == "Not sent. Couldn't reach your Mac.")
    }

    @Test("F2 A card in Backlog or Discarded is still found, with the moves it has from there")
    func hiddenListsKnown() throws {
        let b = try board()
        let later = try #require(b.card("CF-9"))
        #expect(later.list == .backlog)
        #expect(b.moves(for: later) == [.ready, .discarded])
        #expect(!b.columns.flatMap(\.cards).contains { $0.id == "CF-9" })
    }

    @Test("F2 A move that worked shows at once: the card leaves its column and its moves follow")
    func applyMove() throws {
        var b = try board()
        b.applyMove("CF-5", to: .backlog)
        #expect(b.card("CF-5")?.list == .backlog)
        #expect(b.columns.first { $0.kind == .building }?.cards.isEmpty == true)
        #expect(b.moveRequest(try #require(b.card("CF-5")), to: .backlog) == nil) // no second PUT to where it already is
        b.applyMove("CF-5", to: .ready)
        #expect(b.columns.first { $0.kind == .ready }?.cards.map(\.id) == ["CF-5"])
    }

    @Test("F3 Only destinations that are on the board are offered")
    func missingDestination() throws {
        let reply = json("""
        [{"id":"l-b","name":"Building","cards":[{"id":"CF-5","shortLink":"sl5","name":"[S] A","desc":"","labels":[],"dateLastActivity":"2026-12-08T11:30:00.000Z"}]},
         {"id":"l-r","name":"Ready","cards":[]}]
        """)
        let b = try RemoteBoard(lists: reply, now: noon)
        let c = try #require(b.card("CF-5"))
        #expect(RemoteBoard.moves(for: c) == [.ready, .backlog, .discarded])
        #expect(b.moves(for: c) == [.ready])
        #expect(b.moveRequest(c, to: .backlog) == nil)
    }

    @Test("F6 A drop is taken only when it carries this board's own drag token")
    func dragPayload() {
        let payload = RemoteBoard.dragPayload(card: "CF-5", token: "abc")
        #expect(RemoteBoard.draggedCard(payload, token: "abc") == "CF-5")
        #expect(RemoteBoard.draggedCard(payload, token: "other") == nil)
        #expect(RemoteBoard.draggedCard("CF-5", token: "abc") == nil)
        #expect(RemoteBoard.draggedCard("cherryflow-card:abc:", token: "abc") == nil)
    }

    @Test("F2 A board read that started before a confirmed move cannot put the card back")
    func staleReadAfterMove() throws {
        var confirmed = ConfirmedMoves()
        let early = confirmed.startRead()          // read sent while the move is on its way
        confirmed.confirm("CF-5", from: .building, to: .backlog)     // CherryAgent took the move
        let stale = confirmed.settle(try board(), read: early) // the early read still has CF-5 in Building
        #expect(stale.card("CF-5")?.list == .backlog)
        #expect(stale.moveRequest(try #require(stale.card("CF-5")), to: .backlog) == nil) // no second PUT
        #expect(stale.columns.first { $0.kind == .building }?.cards.isEmpty == true)

        let late = confirmed.startRead()           // read sent after the move: trusted as it is
        let fresh = confirmed.settle(try board(), read: late)
        #expect(fresh.card("CF-5")?.list == .building)
        #expect(confirmed.settle(try board(), read: early).card("CF-5")?.list == .building) // settled once a later read came
    }

    /// CF-5 alone, in the list named, with Ready, Backlog and Discarded on the board.
    private func boardWithCF5(in list: String) throws -> RemoteBoard {
        try RemoteBoard(lists: json("""
        [{"id":"l-ready","name":"Ready","cards":[]},{"id":"l-backlog","name":"Backlog","cards":[]},{"id":"l-discarded","name":"Discarded","cards":[]},
         {"id":"l-x","name":"\(list)","cards":[{"id":"CF-5","shortLink":"sl5","name":"[Storefront] In the works","desc":"","labels":[],"dateLastActivity":"2026-12-08T11:30:00.000Z"}]}]
        """), now: noon)
    }

    @Test("F9 A read sent before a confirmed move that shows the card somewhere new is kept as it is")
    func staleReadShowsCardElsewhere() throws {
        var confirmed = ConfirmedMoves()
        let early = confirmed.startRead()
        confirmed.confirm("CF-5", from: .building, to: .ready)
        let settled = confirmed.settle(try boardWithCF5(in: "Done"), read: early)
        let card = try #require(settled.card("CF-5"))
        #expect(card.list == .done)
        #expect(settled.moves(for: card) == [])
        #expect(settled.moveRequest(card, to: .backlog) == nil)
    }

    @Test("F9 A read sent before a confirmed move that still shows the card where it was gets the move")
    func staleReadShowsCardWhereItWas() throws {
        var confirmed = ConfirmedMoves()
        let early = confirmed.startRead()
        confirmed.confirm("CF-5", from: .building, to: .ready)
        let settled = confirmed.settle(try boardWithCF5(in: "Building"), read: early)
        #expect(settled.card("CF-5")?.list == .ready)
    }

    @Test("A reply that is not a board is an error, not an empty board")
    func badReply() {
        #expect(throws: (any Error).self) { try RemoteBoard(lists: json("{\"error\":\"nope\"}"), now: noon) }
    }
}
