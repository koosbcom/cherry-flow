import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One card as the iPad shows it: the title, project and topic parsed as the Mac parses them.
public struct RemoteCard: Equatable, Identifiable, Sendable {
    public var id: String
    public var shortLink: String
    public var project: String
    public var title: String
    public var topic: String?
    public var desc: String
    public var list: ListKind
    public var lastActivity: Date
}

public struct RemoteColumn: Equatable, Sendable {
    public var kind: ListKind
    public var cards: [RemoteCard]
}

/// The board the iPad reads from CherryAgent's `1/boards/*/lists`, and the requests it sends back. The writes are the very
/// requests `CherryWriter` builds for the Mac, because the remote listener allows only those.
public struct RemoteBoard: Equatable, Sendable {
    /// The Mac's columns, in the Mac's order.
    public var columns: [RemoteColumn]
    /// Cards in Backlog and Discarded: not shown as columns, as on the Mac, but a card moved there is still found.
    public var offBoard: [RemoteCard]
    /// List ids by kind, Backlog and Discarded included, for moves.
    public var listIDs: [ListKind: String]

    /// Done cards older than this are left out, as on the Mac.
    static let doneDays = 7.0

    /// Throws when the reply is not a board.
    public init(lists data: Data, now: Date) throws {
        let lists = try decodeLists(data)
        var byKind: [ListKind: [RemoteCard]] = [:]
        for l in lists {
            guard let kind = ListKind(listName: l.name), byKind[kind] == nil else { continue }
            byKind[kind] = l.cards.compactMap { c in
                if kind == .done, now.timeIntervalSince(c.lastActivity) > Self.doneDays * 86_400 { return nil }
                let (project, title) = parseTitle(c.name)
                return RemoteCard(id: c.id, shortLink: c.shortLink, project: project, title: title, topic: topic(desc: c.desc, labels: c.labels, title: title),
                                  desc: c.desc, list: kind, lastActivity: c.lastActivity)
            }
        }
        columns = ListKind.columns.map { RemoteColumn(kind: $0, cards: byKind[$0] ?? []) }
        offBoard = byKind.filter { !ListKind.columns.contains($0.key) }.sorted { $0.key.rawValue < $1.key.rawValue }.flatMap(\.value)
        listIDs = CherryCore.listIDs(data)
    }

    public func card(_ id: String) -> RemoteCard? { columns.lazy.flatMap(\.cards).first { $0.id == id } ?? offBoard.first { $0.id == id } }

    /// The moves this board can make: `moves(for:)` with only the lists it has.
    public func moves(for card: RemoteCard) -> [ListKind] { Self.moves(for: card).filter { listIDs[$0] != nil } }

    /// Shows a move that CherryAgent took before the board is read again: the card goes to the top of its new list.
    public mutating func applyMove(_ id: String, to kind: ListKind) {
        guard var moved = card(id) else { return }
        for i in columns.indices { columns[i].cards.removeAll { $0.id == id } }
        offBoard.removeAll { $0.id == id }
        moved.list = kind
        if let i = columns.firstIndex(where: { $0.kind == kind }) { columns[i].cards.insert(moved, at: 0) } else { offBoard.insert(moved, at: 0) }
    }

    // MARK: Dragging

    /// What a card carries while dragged: a token only this board knows, so text dropped from another app moves nothing.
    public static func dragPayload(card: String, token: String) -> String { "cherryflow-card:\(token):\(card)" }

    /// The card a drop names, or nil when it is not this board's own drag.
    public static func draggedCard(_ payload: String, token: String) -> String? {
        let prefix = "cherryflow-card:\(token):"
        guard !token.isEmpty, payload.hasPrefix(prefix) else { return nil }
        let id = String(payload.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    /// Where a card may be moved by hand, the Mac's Move buttons: Ready, Backlog or Discarded, never from Done.
    public static func moves(for card: RemoteCard) -> [ListKind] { [ListKind.ready, .backlog, .discarded].filter { canMove(from: card.list, to: $0) } }

    /// Why this comment cannot be sent, or nil. The Mac's rules: not empty once trimmed, at most 16,384 UTF-16 units.
    public static func commentProblem(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "Write a comment first" }
        if t.utf16.count > 16_384 { return "A comment takes at most 16,384 characters" }
        return nil
    }

    // MARK: Requests

    /// The whole board, read each time the app comes to the front.
    public static let boardRequest = AgentRequest(method: "GET", target: "/1/boards/cherryflow/lists", headers: readHeaders, body: Data())

    /// The card's latest 50 comments, newest first.
    public static func commentsRequest(card: String) -> AgentRequest {
        AgentRequest(method: "GET", target: "/1/cards/\(strict(card))/actions?filter=commentCard&limit=50", headers: readHeaders, body: Data())
    }

    /// One card by id, for a card the board read does not have (it failed, or is older than the snapshot).
    public static func cardRequest(card: String) -> AgentRequest {
        AgentRequest(method: "GET", target: "/1/cards/\(strict(card))", headers: readHeaders, body: Data())
    }

    /// The card from `cardRequest`'s reply: its title parsed as the Mac parses it, and the topic the snapshot gave.
    public static func card(reply data: Data, topic: String?) throws -> RemoteCard {
        struct C: Decodable { struct L: Decodable { var name: String }; var id: String; var name: String; var shortLink: String?; var list: L }
        let c = try JSONDecoder().decode(C.self, from: data)
        guard let kind = ListKind(listName: c.list.name) else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unknown list \(c.list.name)")) }
        let (project, title) = parseTitle(c.name)
        return RemoteCard(id: c.id, shortLink: c.shortLink ?? "", project: project, title: title, topic: topic, desc: "", list: kind, lastActivity: .distantPast)
    }

    /// `CherryWriter().move`, unchanged. Nil when the move is not one of `moves(for:)` or the board has no such list.
    public func moveRequest(_ card: RemoteCard, to kind: ListKind) -> AgentRequest? {
        guard let current = self.card(card.id), moves(for: current).contains(kind), let list = listIDs[kind] else { return nil }
        return agentRoute(CherryWriter().move(card: current.id, toList: list))
    }

    /// `CherryWriter().comment` with the trimmed text, unchanged. Nil when `commentProblem` refuses it.
    public static func commentRequest(card: String, text: String) -> AgentRequest? {
        guard commentProblem(text) == nil else { return nil }
        return agentRoute(CherryWriter().comment(card: card, text: text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private static let readHeaders = ["Accept": "application/json", "X-Cherry-Client": cherryFlowStoreMarker]

    // MARK: What the iPad says afterwards, in the Mac's words

    public static func moveMessage(status: Int?, data: Data, to kind: ListKind) -> String {
        status == 200 ? "Moved to \(kind.rawValue)" : "Not moved. \(problem(status: status, data: data))"
    }

    public static func commentMessage(status: Int?, data: Data) -> String {
        status == 200 ? "Comment added" : "Not sent. \(problem(status: status, data: data))"
    }

    /// CherryAgent's own message when it gave one.
    static func problem(status: Int?, data: Data) -> String {
        if let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String { return message }
        return status.map { "CherryAgent answered with error \($0)." } ?? "Couldn't reach your Mac."
    }
}

/// Moves CherryAgent confirmed, held until a board read that started after them comes back. A read sent before a move was
/// confirmed may still show the card where it was, so the move is put back on top of that read; a read that shows the card
/// anywhere else (or not at all) knows something newer and is kept as it is.
public struct ConfirmedMoves: Sendable {
    private var moves: [String: (from: ListKind, kind: ListKind, readsStarted: Int)] = [:]
    private var readsStarted = 0
    public init() {}

    /// Call when a board read is sent; pass the number back to `settle` with its reply.
    public mutating func startRead() -> Int { readsStarted += 1; return readsStarted }

    /// `from` is the card's list as checked against the board when the move was built.
    public mutating func confirm(_ card: String, from: ListKind, to kind: ListKind) { moves[card] = (from, kind, readsStarted) }

    /// The board to show for the reply of read `read`: confirmed moves it may predate are applied, and moves it saw are let go.
    public mutating func settle(_ board: RemoteBoard, read: Int) -> RemoteBoard {
        var b = board
        for (id, m) in moves {
            if read <= m.readsStarted, board.card(id)?.list == m.from { b.applyMove(id, to: m.kind) } else { moves[id] = nil }
        }
        return b
    }
}
