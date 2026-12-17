import Foundation

// The board's wire shapes, as CherryAgent's `/1/...` routes serve them (CF-384). The Trello names stay until R13.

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
