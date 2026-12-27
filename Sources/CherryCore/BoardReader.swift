import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The app opens the card's panel for this link. `key` is the card's id or short id.
public func cardLink(_ key: String) -> URL {
    var c = URLComponents()
    c.scheme = "cherryflow"; c.host = "card"; c.path = "/" + key
    return c.url!
}

public struct BoardCard: Equatable, Sendable {
    public var id: String
    public var shortLink: String
    public var name: String
    public var desc: String
    public var labels: [String]
    public var lastActivity: Date
    /// CF-474: when the card was made: Cherry Flow's `dateCreated`, else the time in an imported id. Nil when neither says.
    public var created: Date?
    public init(id: String, shortLink: String, name: String, desc: String = "", labels: [String] = [], lastActivity: Date, created: Date? = nil) {
        self.id = id; self.shortLink = shortLink; self.name = name; self.desc = desc; self.labels = labels; self.lastActivity = lastActivity
        self.created = created ?? importedIdDate(id)
    }
    /// Opens the card's panel in the app; a card has no web page.
    public var url: URL { cardLink(shortLink) }
}

public struct CardList: Equatable, Sendable {
    public var name: String
    public var cards: [BoardCard]
    public init(name: String, cards: [BoardCard]) { self.name = name; self.cards = cards }
}

public struct CardComment: Codable, Equatable, Sendable {
    public var at: Date
    public var text: String
    /// The comment's id where the reader gave one (CherryAgent's "c12"). CF-287 conditions a send-back's moves on it.
    /// Not part of equality: the same comment read with or without its id is the same comment.
    public var id: String?
    public init(at: Date, text: String, id: String? = nil) { self.at = at; self.text = text; self.id = id }
    public static func == (a: CardComment, b: CardComment) -> Bool { a.at == b.at && a.text == b.text }
}

/// Builds read requests for CherryAgent. It has no way to write.
public struct BoardReader: Sendable {
    public let boardID: String
    public init(boardID: String) { self.boardID = boardID }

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
        c.scheme = "http"; c.host = agentHost; c.path = path
        c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var r = URLRequest(url: c.url!)
        r.httpMethod = "GET"
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }
}

/// The creation time an imported id (24 hex digits) carries in its first 8 hex digits (seconds since 1970), or nil for any other id.
public func importedIdDate(_ id: String) -> Date? {
    guard id.count == 24, id.allSatisfy(\.isHexDigit), let seconds = UInt32(id.prefix(8), radix: 16) else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(seconds))
}

public struct BadDate: Error { public var text: String }

private func commentDate(_ s: String) throws -> Date { if let d = isoDate(s) { d } else { throw BadDate(text: s) } }

public struct BoardListRead: Sendable {
    public let lists: [CardList]
    public let boardID: String?
    public let listIDs: [ListKind: String]

    public init(lists: [CardList], boardID: String?, listIDs: [ListKind: String]) {
        self.lists = lists
        self.boardID = boardID
        self.listIDs = listIDs
    }
}

private struct ListPayload: Decodable {
    struct Card: Decodable {
        struct Tag: Decodable { var name: String? }
        var id, shortLink, name: String
        var desc: String?
        var labels: [Tag]?
        var dateLastActivity: String
        var dateCreated: String?

        func value() throws -> BoardCard {
            BoardCard(id: id, shortLink: shortLink, name: name, desc: desc ?? "", labels: (labels ?? []).compactMap(\.name).filter { !$0.isEmpty },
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

    func value() throws -> CardList {
        CardList(name: name, cards: try (cards ?? []).map { try $0.value() })
    }
}

public func decodeLists(_ data: Data) throws -> [CardList] {
    try JSONDecoder().decode([ListPayload].self, from: data).map { try $0.value() }
}

/// The first poll needs both card data and board identity from the same reply.
public func decodeBoardLists(_ data: Data) throws -> BoardListRead {
    let raw = try JSONDecoder().decode([ListPayload].self, from: data)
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

    func comment() throws -> CardComment? {
        try data.text.map { CardComment(at: try commentDate(date), text: $0, id: id) }
    }
}

public func decodeComments(_ data: Data) throws -> [CardComment] {
    try JSONDecoder().decode([CommentAction].self, from: data).compactMap { try $0.comment() }
}

public func decodeComment(_ data: Data) throws -> CardComment? {
    try JSONDecoder().decode(CommentAction.self, from: data).comment()
}

/// Once a minute while someone is looking, every five when nobody is, and slower each time CherryAgent says it is too much.
public struct PollSchedule: Sendable {
    private var slowdown: TimeInterval = 1
    /// CherryAgent asked us to slow down, and nothing has worked since.
    public var backingOff: Bool { slowdown > 1 }
    public init() {}
    public mutating func next(visible: Bool, lastStatus: Int) -> TimeInterval {
        let base: TimeInterval = visible ? 60 : 300
        if lastStatus == 429 { slowdown = min(slowdown * 2, 16) } else if (200..<300).contains(lastStatus) { slowdown = 1 }
        return min(base * slowdown, 900)
    }
}

public func needsComments(card: BoardCard, fetched: [String: Date]) -> Bool {
    guard let seen = fetched[card.id] else { return true }
    return card.lastActivity > seen
}
