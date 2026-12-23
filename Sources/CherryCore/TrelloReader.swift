import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct TrelloCard: Equatable, Sendable {
    public var id: String
    public var shortLink: String
    public var name: String
    public var desc: String
    public var labels: [String]
    public var lastActivity: Date
    /// CF-474: when the card was made: Cherry Flow's `dateCreated`, else the time in a Trello id. Nil when neither says.
    public var created: Date?
    public init(id: String, shortLink: String, name: String, desc: String = "", labels: [String] = [], lastActivity: Date, created: Date? = nil) {
        self.id = id; self.shortLink = shortLink; self.name = name; self.desc = desc; self.labels = labels; self.lastActivity = lastActivity
        self.created = created ?? trelloIdDate(id)
    }
    public var url: URL { URL(string: "https://trello.com/c/\(shortLink)")! }
}

public struct TrelloList: Equatable, Sendable {
    public var name: String
    public var cards: [TrelloCard]
    public init(name: String, cards: [TrelloCard]) { self.name = name; self.cards = cards }
}

public struct TrelloComment: Codable, Equatable, Sendable {
    public var at: Date
    public var text: String
    /// The comment's id where the reader gave one (CherryAgent's "c12"). CF-287 conditions a send-back's moves on it.
    /// Not part of equality: the same comment read with or without its id is the same comment.
    public var id: String?
    public init(at: Date, text: String, id: String? = nil) { self.at = at; self.text = text; self.id = id }
    public static func == (a: TrelloComment, b: TrelloComment) -> Bool { a.at == b.at && a.text == b.text }
}

/// Builds read requests. It has no way to write.
public struct TrelloReader: Sendable {
    public let boardID: String
    let key, token: String
    public init(boardID: String, key: String, token: String) { self.boardID = boardID; self.key = key; self.token = token }

    public func board() -> URLRequest {
        get("/1/boards/\(boardID)/lists", ["cards": "open", "card_fields": "name,desc,labels,shortLink,dateLastActivity", "filter": "open", "fields": "name,idBoard"])
    }
    public func comments(card: String) -> URLRequest {
        get("/1/cards/\(card)/actions", ["filter": "commentCard", "limit": "200", "fields": "data,date", "member": "false", "memberCreator": "false"])
    }

    /// Where one card is now.
    public func card(_ id: String) -> URLRequest { get("/1/cards/\(id)", ["fields": "closed,idBoard", "list": "true"]) }

    private func get(_ path: String, _ query: [String: String]) -> URLRequest {
        var c = URLComponents()
        c.scheme = "https"; c.host = "api.trello.com"; c.path = path
        c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var r = URLRequest(url: c.url!)
        r.httpMethod = "GET"
        r.setValue("OAuth oauth_consumer_key=\"\(key)\", oauth_token=\"\(token)\"", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }
}

/// The creation time a Trello id carries in its first 8 hex digits (seconds since 1970), or nil for any other id.
public func trelloIdDate(_ id: String) -> Date? {
    guard id.count == 24, id.allSatisfy(\.isHexDigit), let seconds = UInt32(id.prefix(8), radix: 16) else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(seconds))
}

public struct BadDate: Error { public var text: String }

private func commentDate(_ s: String) throws -> Date { if let d = isoDate(s) { d } else { throw BadDate(text: s) } }

public struct BoardListRead: Sendable {
    public let lists: [TrelloList]
    public let boardID: String?
    public let listIDs: [ListKind: String]

    public init(lists: [TrelloList], boardID: String?, listIDs: [ListKind: String]) {
        self.lists = lists
        self.boardID = boardID
        self.listIDs = listIDs
    }
}

private struct BoardList: Decodable {
    struct Card: Decodable {
        struct Tag: Decodable { var name: String? }
        var id, shortLink, name: String
        var desc: String?
        var labels: [Tag]?
        var dateLastActivity: String
        var dateCreated: String?

        func value() throws -> TrelloCard {
            TrelloCard(id: id, shortLink: shortLink, name: name, desc: desc ?? "", labels: (labels ?? []).compactMap(\.name).filter { !$0.isEmpty },
                       lastActivity: try commentDate(dateLastActivity), created: dateCreated.flatMap(isoDate))
        }
    }

    var name: String
    var cards: [Card]?
    var id: String?
    var idBoard: String?

    private enum CodingKeys: CodingKey { case name, cards, id, idBoard }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        cards = try container.decodeIfPresent([Card].self, forKey: .cards)
        id = try? container.decode(String.self, forKey: .id)
        idBoard = try? container.decode(String.self, forKey: .idBoard)
    }

    func value() throws -> TrelloList {
        TrelloList(name: name, cards: try (cards ?? []).map { try $0.value() })
    }
}

public func decodeLists(_ data: Data) throws -> [TrelloList] {
    try JSONDecoder().decode([BoardList].self, from: data).map { try $0.value() }
}

/// The first poll needs both card data and board identity from the same reply.
public func decodeBoardLists(_ data: Data) throws -> BoardListRead {
    let raw = try JSONDecoder().decode([BoardList].self, from: data)
    let board = raw.first?.idBoard.flatMap { id in
        !id.isEmpty && raw.allSatisfy { $0.idBoard == id } ? id : nil
    }
    var ids: [ListKind: String] = [:]
    if raw.allSatisfy({ $0.id != nil }) {
        for list in raw {
            guard let kind = ListKind(listName: list.name), ids[kind] == nil else { continue }
            ids[kind] = list.id
        }
    }
    return try BoardListRead(lists: raw.map { try $0.value() }, boardID: board, listIDs: ids)
}

/// CF-288: the board's own id, as the lists of `board()` carry it. `config.json` may name the board by its shortLink, while a
/// card read gives the canonical id. Nil when there are no lists or they disagree.
public func boardIdOfLists(_ data: Data) -> String? {
    struct L: Decodable { var idBoard: String? }
    guard let lists = try? JSONDecoder().decode([L].self, from: data) else { return nil }
    let ids = Set(lists.map { $0.idBoard ?? "" })
    guard ids.count == 1, let id = ids.first, !id.isEmpty else { return nil }
    return id
}

private struct CommentAction: Decodable {
    struct Content: Decodable { var text: String? }
    var id: String?
    var date: String
    var data: Content

    func comment() throws -> TrelloComment? {
        try data.text.map { TrelloComment(at: try commentDate(date), text: $0, id: id) }
    }
}

public func decodeComments(_ data: Data) throws -> [TrelloComment] {
    try JSONDecoder().decode([CommentAction].self, from: data).compactMap { try $0.comment() }
}

public func decodeComment(_ data: Data) throws -> TrelloComment? {
    try JSONDecoder().decode(CommentAction.self, from: data).comment()
}

/// Once a minute while someone is looking, every five when nobody is, and slower each time Trello says it is too much.
public struct PollSchedule: Sendable {
    private var slowdown: TimeInterval = 1
    /// Trello asked us to slow down, and nothing has worked since.
    public var backingOff: Bool { slowdown > 1 }
    public init() {}
    public mutating func next(visible: Bool, lastStatus: Int) -> TimeInterval {
        let base: TimeInterval = visible ? 60 : 300
        if lastStatus == 429 { slowdown = min(slowdown * 2, 16) } else if (200..<300).contains(lastStatus) { slowdown = 1 }
        return min(base * slowdown, 900)
    }
}

public func needsComments(card: TrelloCard, fetched: [String: Date]) -> Bool {
    guard let seen = fetched[card.id] else { return true }
    return card.lastActivity > seen
}
