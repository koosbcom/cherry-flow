import Foundation
import CherryCore

/// Who made a change. Agent text never counts as the user's.
public enum Author: Equatable, Sendable {
    case user, dispatcher, agent(String), importHuman, importBot
    public var raw: String {
        switch self {
        case .user: "user"
        case .dispatcher: "dispatcher"
        case .agent(let name): "agent:\(name)"
        case .importHuman: "import:human"
        case .importBot: "import:bot"
        }
    }
}

public enum StoreError: Error, Equatable, Sendable {
    case noCard(String), noList(String), notAllowed(String), notEmpty, sqlite(String)
    public var message: String {
        switch self {
        case .noCard(let id): "There is no card \(id)."
        case .noList(let id): "There is no list \(id)."
        case .notAllowed(let why): why
        case .notEmpty: "The store already has cards, so it can't import."
        case .sqlite(let why): "The database failed: \(why)"
        }
    }
}

public struct StoredCard: Equatable, Sendable {
    public var cf: String
    public var trelloID: String?
    public var short: String
}

public struct Change: Equatable, Sendable {
    public var at: Date
    public var card: String
    public var kind: String
    public var author: String
    public var detail: String
}

public final class Store {
    public init(path: String, now: @escaping () -> Date = Date.init) throws {}
    public func resolve(_ idOrAlias: String) throws -> StoredCard? { nil }
    public func lists() throws -> Data { Data("[]".utf8) }
    public func card(_ idOrAlias: String) throws -> Data { throw StoreError.noCard(idOrAlias) }
    public func comments(_ idOrAlias: String) throws -> Data { Data("[]".utf8) }
    public func move(_ idOrAlias: String, toList list: String, by: Author) throws {}
    public func setDesc(_ idOrAlias: String, _ desc: String, by: Author) throws {}
    public func comment(_ idOrAlias: String, _ text: String, by: Author, at: Date? = nil) throws {}
    @discardableResult public func createCard(list: String, name: String, desc: String, by: Author) throws -> Data { Data("{}".utf8) }
    public func label(_ idOrAlias: String, _ name: String, color: String, by: Author) throws {}
    public func createTask(_ list: ListKind, title: String, desc: String, agent: String) throws -> String { "" }
    public func answer(_ idOrAlias: String, agent: String, dispatcher: DispatcherData) throws -> String { "" }
    @discardableResult public func importBoard(_ board: Data, actions: Data) throws -> [String: Int] { [:] }
    public func changes(since: Date) throws -> [Change] { [] }
}

public func rewriteState(_ json: Data, store: Store) throws -> (Data, unknown: [String]) { (json, []) }
