import Foundation
import CherryCore

// CF-369: the Swift dispatcher reads and writes the cards database in the agent's own process, with CF ids,
// not through the Trello-shaped /1/... routes the Node dispatcher uses. Its state lives in the same SQLite.

/// The board the engine drives, over the cards database. Every write is the dispatcher's.
public final class DispatcherBoardStore: DispatcherBoard, @unchecked Sendable {
    let store: Store
    public init(store: Store) { self.store = store }

    public func openCards() async throws -> [BoardCard] { try store.serial.withLock { try store.boardCards(seq: nil) } }

    /// By `CF-<n>`, or by the short id a card brought from Trello.
    public func card(_ id: String) async throws -> BoardCard? {
        try store.serial.withLock {
            guard let c = try store.resolve(id), let seq = Int64(c.cf.dropFirst(3)) else { return nil }
            return try store.boardCards(seq: seq).first
        }
    }

    public func move(_ id: String, to list: ListKind) async throws {
        try store.serial.withLock { try store.move(id, toList: try store.listID(list), by: .dispatcher) }
    }

    public func setDesc(_ id: String, _ desc: String) async throws {
        try store.serial.withLock { try store.setDesc(id, desc, by: .dispatcher) }
    }

    public func comment(_ id: String, _ text: String) async throws {
        try store.serial.withLock { try store.comment(id, text, by: .dispatcher) }
    }

    public func comments(_ id: String) async throws -> [CardComment] { try await comments(id, limit: 50) }

    /// The newest `limit`, oldest first.
    public func comments(_ id: String, limit: Int) async throws -> [CardComment] {
        try store.serial.withLock {
            guard let c = try store.resolve(id) else { throw StoreError.noCard(id) }
            let rows = try store.db.query("SELECT at, text FROM comments WHERE card = ? ORDER BY at DESC, id DESC LIMIT ?",
                                          [.int(Int64(c.cf.dropFirst(3)) ?? 0), .int(Int64(max(1, min(limit, 1_000))))])
            return rows.reversed().map { CardComment(date: Date(timeIntervalSince1970: $0[0].real ?? 0), text: $0[1].text ?? "") }
        }
    }

    public func createCard(title: String, desc: String, list: ListKind) async throws -> BoardCard? {
        try store.serial.withLock {
            let made = try JSONSerialization.jsonObject(with: try store.createCard(list: try store.listID(list), name: title, desc: desc, by: .dispatcher)) as? [String: Any]
            guard let id = made?["id"] as? String, let seq = Int64(id.dropFirst(3)) else { return nil }
            return try store.boardCards(seq: seq).first
        }
    }

    /// The colour the /1/... route gives a label when none is sent.
    public func label(_ id: String, _ label: String) async throws {
        try store.serial.withLock { try store.label(id, label, color: "red", by: .dispatcher) }
    }
}

/// The engine's state in `dispatcher_state` (one row per card, keyed by CF id) and `dispatcher_meta` (every other
/// top-level key of the state). Records keep the field names of the Node dispatcher's state.json.
public final class SQLiteStateStore: StateStore, @unchecked Sendable {
    let store: Store
    public init(store: Store) { self.store = store }

    /// `{"cards": {CF id: record}, ...meta}`, or nil when nothing was ever saved.
    public func load() throws -> Data? {
        try store.serial.withLock {
            let cards = try store.dispatcherRecords(), meta = try store.db.query("SELECT key, value FROM dispatcher_meta")
            guard !cards.isEmpty || !meta.isEmpty else { return nil }
            var root: [String: Any] = [:]
            for r in meta { if let key = r[0].text { root[key] = try r[1].text.map(parse) ?? NSNull() } }
            var records: [String: Any] = [:]
            for (card, text) in cards { records[card] = try parse(text) }
            root["cards"] = records
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        }
    }

    /// Rows that did not change keep their `updated`; cards gone from the state lose their row.
    public func save(_ data: Data) throws {
        try store.serial.withLock {
            let root = try stateObject(data)
            let cards = try (root["cards"] as? [String: Any] ?? [:]).mapValues(serialize)
            try store.db.transaction {
                let old = Dictionary(try store.db.query("SELECT card, record FROM dispatcher_state").map { ($0[0].text ?? "", $0[1].text ?? "") }, uniquingKeysWith: { a, _ in a })
                for card in old.keys where cards[card] == nil { try store.db.run("DELETE FROM dispatcher_state WHERE card = ?", [.text(card)]) }
                let now = store.stamp()
                for (card, record) in cards where old[card] != record {
                    try store.db.run("INSERT OR REPLACE INTO dispatcher_state(card, record, updated) VALUES (?, ?, ?)", [.text(card), .text(record), .real(now)])
                }
                try store.writeMeta(root)
            }
        }
    }
}

/// What `import-state` did: records written, and the cards in state.json the store doesn't have.
public struct DispatcherImport: Equatable, Sendable {
    public var imported: Int
    public var unknown: [String]
}

extension Store {
    /// Cards with their list and labels; every open one in an open list, or the one card `seq` (archived or not).
    func boardCards(seq: Int64?) throws -> [BoardCard] {
        var labels: [Int64: [String]] = [:]
        for r in try db.query("SELECT cl.card, l.name FROM card_labels cl JOIN labels l ON l.id = cl.label ORDER BY l.name") { labels[r[0].int ?? 0, default: []].append(r[1].text ?? "") }
        let sql = "SELECT c.seq, c.short, c.name, c.desc, l.name FROM cards c JOIN lists l ON l.id = c.list "
            + (seq == nil ? "WHERE c.closed = 0 AND l.closed = 0 ORDER BY l.pos, c.pos, c.seq" : "WHERE c.seq = ?")
        return try db.query(sql, seq.map { [.int($0)] } ?? []).compactMap { r in
            let n = r[0].int ?? 0, cf = "CF-\(n)"
            guard let list = ListKind(listName: r[4].text ?? "") else { return nil }
            let short = r[1].text.flatMap { $0 == cf ? nil : $0 }
            return BoardCard(id: cf, shortId: short, list: list, title: r[2].text ?? "", desc: r[3].text ?? "", labels: labels[n] ?? [])
        }
    }

    /// Each card's saved record, as JSON text, by CF id.
    public func dispatcherRecords() throws -> [String: String] {
        Dictionary(try db.query("SELECT card, record FROM dispatcher_state").map { ($0[0].text ?? "", $0[1].text ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    /// The Node dispatcher's state.json, copied in at the switch. It replaces whatever was saved before, in one transaction.
    /// A record is found by its key (Trello id, short id or CF id) or by its `shortLink`, in whatever list the card is;
    /// Done cards too, since the engine only reads open ones. A record whose card the store lacks is skipped and named.
    public func importDispatcherState(_ json: Data) throws -> DispatcherImport {
        try serial.withLock {
            let root = try stateObject(json)
            var records: [String: String] = [:], unknown: [String] = []
            for (key, value) in (root["cards"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let short = (value as? [String: Any])?["shortLink"] as? String
                if let c = try resolve(key) ?? short.flatMap({ try resolve($0) }) { records[c.cf] = try serialize(value) }
                else { unknown.append(short ?? key) }
            }
            try db.transaction {
                try db.run("DELETE FROM dispatcher_state")
                let now = stamp()
                for (card, record) in records { try db.run("INSERT INTO dispatcher_state(card, record, updated) VALUES (?, ?, ?)", [.text(card), .text(record), .real(now)]) }
                try writeMeta(root)
            }
            return DispatcherImport(imported: records.count, unknown: unknown.sorted())
        }
    }

    /// Inside a transaction the caller holds: every top-level key but `cards`.
    func writeMeta(_ root: [String: Any]) throws {
        try db.run("DELETE FROM dispatcher_meta")
        for (key, value) in root where key != "cards" {
            try db.run("INSERT INTO dispatcher_meta(key, value) VALUES (?, ?)", [.text(key), .text(try serialize(value))])
        }
    }
}

private func stateObject(_ data: Data) throws -> [String: Any] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw StoreError.notAllowed("The dispatcher state is not a JSON object.") }
    return root
}
private func serialize(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]), as: UTF8.self)
}
private func parse(_ text: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) }
