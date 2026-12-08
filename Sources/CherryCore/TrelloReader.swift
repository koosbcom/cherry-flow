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

public struct TrelloComment: Equatable, Sendable {
    public var at: Date
    public var text: String
    public init(at: Date, text: String) { self.at = at; self.text = text }
}

/// Builds read requests. It has no way to write.
public struct TrelloReader: Sendable {
    let boardID, key, token: String
    public init(boardID: String, key: String, token: String) { self.boardID = boardID; self.key = key; self.token = token }
    public func board() -> URLRequest { URLRequest(url: URL(string: "about:blank")!) }
    public func comments(card: String) -> URLRequest { URLRequest(url: URL(string: "about:blank")!) }
}

public struct PollSchedule: Sendable {
    public init() {}
    public mutating func next(visible: Bool, lastStatus: Int) -> TimeInterval { 0 }
}

public func needsComments(card: TrelloCard, fetched: [String: Date]) -> Bool { false }
