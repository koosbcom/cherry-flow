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
    public init(id: String, shortLink: String, name: String, desc: String = "", labels: [String] = [], lastActivity: Date) {
        self.id = id; self.shortLink = shortLink; self.name = name; self.desc = desc; self.labels = labels; self.lastActivity = lastActivity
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
    /// CF-382: the app builds its reads for CherryAgent, with no key or token. False only for Trello itself.
    let forAgent: Bool
    public init(boardID: String, key: String, token: String) { self.boardID = boardID; self.key = key; self.token = token; forAgent = false }
    /// The same reads, addressed to CherryAgent's socket.
    public static func agent(boardID: String) -> TrelloReader { TrelloReader(boardID: boardID) }
    private init(boardID: String) { self.boardID = boardID; key = ""; token = ""; forAgent = true }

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
        c.scheme = forAgent ? "http" : "https"; c.host = forAgent ? agentHost : "api.trello.com"; c.path = path
        c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var r = URLRequest(url: c.url!)
        r.httpMethod = "GET"
        if !forAgent { r.setValue("OAuth oauth_consumer_key=\"\(key)\", oauth_token=\"\(token)\"", forHTTPHeaderField: "Authorization") }
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }
}

public struct BadDate: Error { public var text: String }

private func date(_ s: String) throws -> Date { if let d = isoDate(s) { d } else { throw BadDate(text: s) } }

public func decodeLists(_ data: Data) throws -> [TrelloList] {
    struct L: Decodable { var name: String; var cards: [C]? }
    struct C: Decodable { var id, shortLink, name: String; var desc: String?; var labels: [Tag]?; var dateLastActivity: String }
    struct Tag: Decodable { var name: String? }
    return try JSONDecoder().decode([L].self, from: data).map { l in
        TrelloList(name: l.name, cards: try (l.cards ?? []).map { c in
            TrelloCard(id: c.id, shortLink: c.shortLink, name: c.name, desc: c.desc ?? "", labels: (c.labels ?? []).compactMap(\.name).filter { !$0.isEmpty }, lastActivity: try date(c.dateLastActivity))
        })
    }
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

public func decodeComments(_ data: Data) throws -> [TrelloComment] {
    struct A: Decodable { struct D: Decodable { var text: String? }; var id: String?; var date: String; var data: D }
    return try JSONDecoder().decode([A].self, from: data).compactMap { a in try a.data.text.map { TrelloComment(at: try date(a.date), text: $0, id: a.id) } }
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
