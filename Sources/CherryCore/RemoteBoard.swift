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
    /// List ids by kind, Backlog and Discarded included, for moves.
    public var listIDs: [ListKind: String]

    /// Done cards older than this are left out, as on the Mac.
    static let doneDays = 7.0

    /// Throws when the reply is not a board.
    public init(lists data: Data, now: Date) throws {
        let lists = try decodeLists(data)
        var byKind: [ListKind: [RemoteCard]] = [:]
        for l in lists {
            guard let kind = ListKind(listName: l.name), ListKind.columns.contains(kind), byKind[kind] == nil else { continue }
            byKind[kind] = l.cards.compactMap { c in
                if kind == .done, now.timeIntervalSince(c.lastActivity) > Self.doneDays * 86_400 { return nil }
                let (project, title) = parseTitle(c.name)
                return RemoteCard(id: c.id, shortLink: c.shortLink, project: project, title: title, topic: topic(desc: c.desc, labels: c.labels, title: title),
                                  desc: c.desc, list: kind, lastActivity: c.lastActivity)
            }
        }
        columns = ListKind.columns.map { RemoteColumn(kind: $0, cards: byKind[$0] ?? []) }
        listIDs = CherryCore.listIDs(data)
    }

    public func card(_ id: String) -> RemoteCard? { columns.lazy.flatMap(\.cards).first { $0.id == id } }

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

    /// `CherryWriter().move`, unchanged. Nil when the move is not one of `moves(for:)` or the board has no such list.
    public func moveRequest(_ card: RemoteCard, to kind: ListKind) -> AgentRequest? {
        guard Self.moves(for: card).contains(kind), let list = listIDs[kind] else { return nil }
        return agentRoute(CherryWriter().move(card: card.id, toList: list))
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
