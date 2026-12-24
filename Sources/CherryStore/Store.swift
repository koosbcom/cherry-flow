import Foundation
import CherryCore
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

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
    /// CF-287: a conditional move found the card in another list than the caller expected.
    case moved(String)
    /// CF-504: a conditional edit found the card's description changed since the caller read it.
    case conflict(String)
    /// CF-304: a move to Doing for a card whose `Needs access:` names a credential the project has not saved yet.
    case waitsForAccess(project: String, names: [String])
    public var message: String {
        switch self {
        case .waitsForAccess(let project, let names): "Waits for access: \(names.joined(separator: ", ")) (a Cherry Flow credential not saved for \(project) yet)."
        case .moved(let id): "Card \(id) is no longer in the list it was expected in, so it was not moved."
        case .conflict(let id): "Card \(id) changed before the edit was saved."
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
    /// The dispatcher's short id: the Trello one for an imported card, else the CF id.
    public var short: String
    fileprivate var seq: Int64
}

public struct Change: Equatable, Sendable {
    public var at: Date
    public var card: String
    public var kind: String
    public var author: String
    public var detail: String
}

/// The cards, in SQLite. One process owns it (CherryAgent). Reads answer with the JSON the dispatcher already reads from Trello.
public final class Store {
    let db: DB
    private let now: () -> Date
    /// CF-304: the names index (`credentialIndexURL(home:)`), names only. Nil: no gate, as before.
    private let credentials: CredentialIndex?
    /// How many times the names index was read; tests check a request reads it once, before any write.
    private(set) var credentialReads = 0
    /// CF-407: `project-rules.json` (`projectRulesURL(home:)`), read again on every new card. Nil: cards are created as sent.
    private let projectRules: URL?
    /// CF-473: `lint-repos.json` (`lintBookURL(home:)`), read on every move to Done. Nil, or no rules file: no lint gate.
    private let lintBook: URL?

    public init(path: String, now: @escaping () -> Date = Date.init, credentialIndex: URL? = nil, projectRules: URL? = nil, lintBook: URL? = nil) throws {
        db = try DB(path: path)
        self.now = now
        self.projectRules = projectRules
        self.lintBook = lintBook
        credentials = credentialIndex.map(CredentialIndex.init(url:))
        try db.exec("""
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS lists(id TEXT PRIMARY KEY, name TEXT NOT NULL, pos REAL NOT NULL, closed INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS cards(seq INTEGER PRIMARY KEY AUTOINCREMENT, trello_id TEXT UNIQUE, short TEXT UNIQUE, list TEXT NOT NULL,
            name TEXT NOT NULL, desc TEXT NOT NULL, pos REAL NOT NULL, closed INTEGER NOT NULL DEFAULT 0, created REAL NOT NULL, active REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS labels(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, color TEXT);
        CREATE TABLE IF NOT EXISTS card_labels(card INTEGER NOT NULL, label TEXT NOT NULL, PRIMARY KEY(card, label));
        CREATE TABLE IF NOT EXISTS comments(id INTEGER PRIMARY KEY AUTOINCREMENT, card INTEGER NOT NULL, at REAL NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS comments_card ON comments(card, at);
        CREATE TABLE IF NOT EXISTS project_names(stored TEXT PRIMARY KEY, shown TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS changes(id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, card TEXT NOT NULL, kind TEXT NOT NULL, author TEXT NOT NULL, detail TEXT NOT NULL);
        """)
        try Self.migrateAgentSessions(db)
    }

    static func migrateAgentSessions(_ db: DB) throws {
        try db.exec("""
        CREATE TABLE IF NOT EXISTS agent_sessions(
            id TEXT PRIMARY KEY, card TEXT NOT NULL, role TEXT NOT NULL, title TEXT NOT NULL,
            provider TEXT NOT NULL, model TEXT NOT NULL, effort TEXT NOT NULL, cwd TEXT NOT NULL,
            access TEXT NOT NULL, provider_id TEXT, state TEXT NOT NULL, last_error TEXT,
            resets_at REAL, quota_attempt INTEGER NOT NULL DEFAULT 0, pending TEXT NOT NULL DEFAULT '[]',
            settled INTEGER NOT NULL DEFAULT 0, settled_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS agent_sessions_card ON agent_sessions(card, created_at);
        CREATE TABLE IF NOT EXISTS agent_events(
            session TEXT NOT NULL REFERENCES agent_sessions(id), seq INTEGER NOT NULL,
            type TEXT NOT NULL, text TEXT, json TEXT NOT NULL, PRIMARY KEY(session, seq)
        );
        """)
        try db.transaction {
            let columns = try db.query("PRAGMA table_info(agent_sessions)")
            if !columns.contains(where: { $0[1].text == "last_event_at" }) {
                try db.exec("ALTER TABLE agent_sessions ADD COLUMN last_event_at REAL")
                // Before this column, the session update time was the only timestamp available.
                try db.exec("UPDATE agent_sessions SET last_event_at = updated_at")
            }
        }
    }

    private var boardID: String { (try? db.query("SELECT value FROM meta WHERE key = 'board'").first?[0].text) ?? "cherryflow" }

    // MARK: Ids

    public func resolve(_ idOrAlias: String) throws -> StoredCard? {
        let key = idOrAlias.trimmingCharacters(in: .whitespaces)
        let rows: [[Value]]
        if let n = cfNumber(key) { rows = try db.query("SELECT seq, trello_id, short FROM cards WHERE seq = ?", [.int(n)]) }
        else { rows = try db.query("SELECT seq, trello_id, short FROM cards WHERE trello_id = ? OR short = ?", [.text(key), .text(key)]) }
        guard let r = rows.first, let seq = r[0].int else { return nil }
        return StoredCard(cf: "CF-\(seq)", trelloID: r[1].text, short: r[2].text ?? "CF-\(seq)", seq: seq)
    }

    private func cfNumber(_ s: String) -> Int64? { s.hasPrefix("CF-") ? Int64(s.dropFirst(3)) : nil }
    private func need(_ id: String) throws -> StoredCard { guard let c = try resolve(id) else { throw StoreError.noCard(id) }; return c }
    private func needList(_ id: String) throws -> String {
        guard let name = try db.query("SELECT name FROM lists WHERE id = ? AND closed = 0", [.text(id)]).first?[0].text else { throw StoreError.noList(id) }
        return name
    }

    // MARK: Reads, shaped like Trello's

    /// `shown`: for the app, with renamed businesses under their new names (see `renameProject`). Everyone else gets the titles as kept.
    public func lists(shown: Bool = false) throws -> Data {
        let board = boardID, names = shown ? try shownNames() : [:]
        let lists = try db.query("SELECT id, name, pos FROM lists WHERE closed = 0 ORDER BY pos")
        let labels = try labelsByCard()
        var out: [[String: Any]] = []
        for l in lists {
            let id = l[0].text ?? ""
            let cards = try db.query("SELECT seq, short, name, desc, pos, active, created FROM cards WHERE list = ? AND closed = 0 ORDER BY pos, seq", [.text(id)])
            out.append(["id": id, "name": l[1].text ?? "", "closed": false, "pos": l[2].real ?? 0, "idBoard": board, "cards": cards.map { c in
                let seq = c[0].int ?? 0, cf = "CF-\(seq)", tags = labels[seq] ?? []
                return ["id": cf, "shortLink": c[1].text ?? cf, "name": showingTitle(c[2].text ?? "", names), "desc": c[3].text ?? "", "idList": id, "pos": c[4].real ?? 0,
                        "shortUrl": "cherryflow://card/\(cf)", "idLabels": tags.map(\.id), "labels": tags.map { ["id": $0.id, "name": $0.name] },
                        "idBoard": board, "closed": false, "dateLastActivity": iso(Date(timeIntervalSince1970: c[5].real ?? 0)),
                        "dateCreated": iso(Date(timeIntervalSince1970: c[6].real ?? 0))] as [String: Any]
            }])
        }
        return try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    }

    public func card(_ idOrAlias: String, shown: Bool = false, includeDesc: Bool = false) throws -> Data {
        let c = try need(idOrAlias), names = shown ? try shownNames() : [:]
        let r = try db.query("SELECT c.name, c.closed, c.list, l.name, c.desc FROM cards c JOIN lists l ON l.id = c.list WHERE c.seq = ?", [.int(c.seq)])[0]
        var object: [String: Any] = ["id": c.cf, "name": showingTitle(r[0].text ?? "", names), "closed": r[1].int == 1, "shortLink": c.short, "idBoard": boardID, "list": ["id": r[2].text ?? "", "name": r[3].text ?? ""]]
        if includeDesc { object["desc"] = r[4].text ?? "" }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// What an agent may read about one card: where it is and the dispatcher's latest question.
    public func status(_ idOrAlias: String) throws -> Data {
        let c = try need(idOrAlias)
        let r = try db.query("SELECT c.name, c.closed, l.name FROM cards c JOIN lists l ON l.id = c.list WHERE c.seq = ?", [.int(c.seq)])[0]
        var object: [String: Any] = ["id": c.cf, "shortLink": c.short, "name": r[0].text ?? "", "closed": r[1].int == 1, "list": r[2].text ?? ""]
        if let ask = latestAsk(try allComments(c)) { object["ask"] = ask.text; object["askedAt"] = iso(ask.at) }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// A copy for the day, next to nothing else that day. Keeps the newest ones. Nil when today's exists.
    @discardableResult public func backup(into folder: URL, now: Date, keep: Int = 14) throws -> URL? {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM-dd"
        let file = folder.appendingPathComponent("cherry-flow-\(f.string(from: now)).sqlite")
        if FileManager.default.fileExists(atPath: file.path) { return nil }
        try db.exec("VACUUM INTO '\(file.path.replacingOccurrences(of: "'", with: "''"))'")
        let old = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("cherry-flow-") && $0.hasSuffix(".sqlite") }.sorted().dropLast(keep)
        for name in old { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        return file
    }

    /// Moves the WAL into the database and empties it (CF-363). Throws when a reader kept it from finishing.
    public func checkpoint() throws {
        let row = try db.query("PRAGMA wal_checkpoint(TRUNCATE)").first
        if let busy = row?.first?.int, busy != 0 { throw StoreError.sqlite("wal checkpoint busy") }
    }

    /// The newest ones (50 unless asked), newest first, as Trello's comment actions.
    public func comments(_ idOrAlias: String, limit: Int = 50) throws -> Data {
        let c = try need(idOrAlias)
        let rows = try db.query("SELECT id, at, author, text FROM comments WHERE card = ? ORDER BY at DESC, id DESC LIMIT ?", [.int(c.seq), .int(Int64(max(1, min(limit, 1_000))))])
        let out: [[String: Any]] = rows.map { r in
            ["id": "c\(r[0].int ?? 0)", "type": "commentCard", "date": iso(Date(timeIntervalSince1970: r[1].real ?? 0)),
             "data": ["text": r[3].text ?? "", "card": ["id": c.cf]], "memberCreator": ["username": r[2].text ?? ""]]
        }
        return try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    }

    private func allComments(_ c: StoredCard) throws -> [TrelloComment] {
        try db.query("SELECT at, text FROM comments WHERE card = ? ORDER BY at, id", [.int(c.seq)]).map { TrelloComment(at: Date(timeIntervalSince1970: $0[0].real ?? 0), text: $0[1].text ?? "") }
    }

    private func labelsByCard() throws -> [Int64: [(id: String, name: String)]] {
        var out: [Int64: [(id: String, name: String)]] = [:]
        for r in try db.query("SELECT cl.card, l.id, l.name FROM card_labels cl JOIN labels l ON l.id = cl.label ORDER BY l.name") {
            out[r[0].int ?? 0, default: []].append((r[1].text ?? "", r[2].text ?? ""))
        }
        return out
    }

    // MARK: Writes

    public func move(_ idOrAlias: String, toList list: String, by: Author) throws {
        let c = try need(idOrAlias), name = try needList(list)
        var refused: String?
        try db.transaction {
            try refuseOnDelivered(c, by: by); try checkAccess(c, listName: name)
            refused = try lintRefusal(c, listName: name)
            if refused == nil { try applyMove(c, toList: list, listName: name, by: by) }
        }
        try refuseOnLint(c, refused)
    }

    public func setName(_ idOrAlias: String, _ name: String, by: Author) throws {
        let c = try need(idOrAlias), cleaned = try checkedName(name)
        try db.transaction { try applyName(c, cleaned, by: by) }
    }

    public func setDesc(_ idOrAlias: String, _ desc: String, by: Author) throws {
        let c = try need(idOrAlias)
        try db.transaction { try applyDesc(c, desc, by: by) }
    }

    /// Applies name, desc and idList in that order in one transaction, so a bad list or title leaves the card untouched.
    /// With `ifList`, nothing changes unless the card is in that list at the moment of the write (CF-287: the app never moves
    /// a card over a column the dispatcher just gave it). With `ifNoNewerThan` (a comment id, "c12"), nothing changes if the
    /// dispatcher commented on the card after that comment: the decision the change was made for is no longer the open one.
    /// With `comment` (CF-312), the comment is added in the same transaction as the move: both happen or neither does.
    func updateCard(_ idOrAlias: String, name: String?, desc: String?, toList list: String?, ifList: String? = nil, ifDesc: String? = nil, ifNoNewerThan: String? = nil, comment: String? = nil, by: Author) throws {
        // SQLite keeps a text only up to its first NUL, so the credential check and the write both take that stored text.
        let desc = desc.map { $0.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "" }
        let expectedDesc = ifDesc.map { $0.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "" }
        var refused: String?, refusedCard: StoredCard?
        try db.transaction {
            let c = try need(idOrAlias)
            refusedCard = c
            try refuseOnDelivered(c, by: by)
            if ifList != nil || expectedDesc != nil {
                let row = try db.query("SELECT list, desc, closed FROM cards WHERE seq = ?", [.int(c.seq)]).first
                let currentList = row?[0].text, currentDesc = row?[1].text ?? "", closed = row?[2].int == 1
                if let ifList, closed || currentList != ifList { throw StoreError.moved(c.cf) }
                if let expectedDesc, closed || currentDesc != expectedDesc { throw StoreError.conflict(c.cf) }
            }
            if let ifNoNewerThan {
                guard ifNoNewerThan.hasPrefix("c"), let since = Int64(ifNoNewerThan.dropFirst()) else { throw StoreError.notAllowed("ifNoNewerThan takes a comment id.") }
                let newer = try db.query("SELECT 1 FROM comments WHERE card = ? AND author = ? AND id > ? LIMIT 1", [.int(c.seq), .text(Author.dispatcher.raw), .int(since)])
                if !newer.isEmpty { throw StoreError.moved(c.cf) }
            }
            let cleaned = try name.map(checkedName)
            let listName = try list.map(needList)
            if let listName { try checkAccess(c, listName: listName, name: cleaned, desc: desc) }
            // Before any write, so a refused move leaves name, desc and comment as they were.
            if let listName { refused = try lintRefusal(c, listName: listName, adding: comment); if refused != nil { return } }
            if let cleaned { try applyName(c, cleaned, by: by) }
            if let desc { try applyDesc(c, desc, by: by) }
            if let list, let listName { try applyMove(c, toList: list, listName: listName, by: by) }
            if let comment { try applyComment(c, comment, by: by, at: stamp()) }
        }
        if let c = refusedCard { try refuseOnLint(c, refused) }
    }

    private func checkedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw StoreError.notAllowed("A card needs a title.") }
        guard !trimmed.contains(where: \.isNewline) else { throw StoreError.notAllowed("A card's title takes one line.") }
        guard !trimmed.utf8.contains(0) else { throw StoreError.notAllowed("A card's title cannot contain a NUL character.") }
        return trimmed
    }

    private func applyName(_ c: StoredCard, _ trimmed: String, by: Author) throws {
        let stored = storingTitle(trimmed, try shownNames())
        try db.run("UPDATE cards SET name = ?, active = ? WHERE seq = ?", [.text(stored), .real(stamp()), .int(c.seq)])
        try log(c.cf, "title", by, stored)
    }

    private func applyDesc(_ c: StoredCard, _ desc: String, by: Author) throws {
        try db.run("UPDATE cards SET desc = ?, active = ? WHERE seq = ?", [.text(desc), .real(stamp()), .int(c.seq)])
        try log(c.cf, "description", by, desc)
    }

    /// Callers run `checkAccess` once, before their first write, so the index is read once per request.
    private func applyMove(_ c: StoredCard, toList list: String, listName: String, by: Author) throws {
        try db.run("UPDATE cards SET list = ?, pos = ?, active = ? WHERE seq = ?", [.text(list), .real(try top(of: list)), .real(stamp()), .int(c.seq)])
        try log(c.cf, "move", by, "to \(listName)")
    }

    /// CF-473: why a move to Done must wait for lint, or nil. Only with the project's lint rule on, for a card created at or
    /// after `lintSince`, whose `Repo:` is `configured` in the lint book; a `Lint setup:` card passes.
    /// A stage card passes too: it has no PR, so no CI `Lint:` line can ever reach it, and approving it would loop. Its code was
    /// gated on the task cards, and what merges it (a promote card, or the single PR's rollout) needs the PR's checks green. `adding` is a comment the
    /// same request writes, judged as the newest one.
    private func lintRefusal(_ c: StoredCard, listName: String, adding: String? = nil) throws -> String? {
        guard ListKind(listName: listName) == .done, let lintBook, projectRules != nil,
              let row = try db.query("SELECT name, desc, created FROM cards WHERE seq = ?", [.int(c.seq)]).first else { return nil }
        let desc = row[1].text ?? "", created = Date(timeIntervalSince1970: row[2].real ?? 0)
        guard lintSetupRepo(desc) == nil, stageLine(cardMetadataHeader(desc)) == nil, let repo = repoLine(desc),
              let rules = try projectRulesFor(name: row[0].text ?? "", names: try shownNames())?.rules,
              rules.lint, ruleActive(since: rules.lintSince, at: created),
              let entry = LintBook.load(url: lintBook)[repo: repo] else { return nil }
        var comments = try allComments(c)
        if let adding { comments.append(TrelloComment(at: Date(timeIntervalSince1970: stamp()), text: adding)) }
        return lintDoneProblem(repo: repo, lint: entry.lint, comments: comments)
    }

    /// After the refused request rolled back: comments the reason on the card (once in a row) and throws it.
    private func refuseOnLint(_ c: StoredCard, _ why: String?) throws {
        guard let why else { return }
        try db.transaction {
            let last = try db.query("SELECT text FROM comments WHERE card = ? ORDER BY at DESC, id DESC LIMIT 1", [.int(c.seq)]).first?[0].text
            if last != why { try applyComment(c, why, by: .agent(lintGateAgentName), at: stamp()) }
        }
        throw StoreError.notAllowed(why)
    }

    /// CF-304: refuses a move to Doing (or Building) while the card waits for a credential name. `name` and `desc` are the
    /// values the same request is about to write, so the check runs before any of them is written.
    private func checkAccess(_ c: StoredCard, listName: String, name: String? = nil, desc: String? = nil) throws {
        guard listName == "Doing" || ListKind(listName: listName) == .building, credentials != nil else { return }
        let row = try db.query("SELECT name, desc FROM cards WHERE seq = ?", [.int(c.seq)]).first
        let title = try name.map { storingTitle($0, try shownNames()) } ?? row?[0].text ?? ""
        if let wait = waitingNames(name: title, desc: desc ?? row?[1].text ?? "") { throw StoreError.waitsForAccess(project: wait.project, names: wait.names) }
    }

    /// The credential names the card asks for that the index lacks for its project, or nil when it may go on. An index that
    /// can't be read counts as empty, so the card waits rather than starting without its access.
    private func waitingNames(name: String, desc: String) -> (project: String, names: [String])? {
        guard let credentials else { return nil }
        let project = parseTitle(name).project
        credentialReads += 1
        let names = (try? credentials.missing(project: project, desc: desc)) ?? credentialNeeds(desc: desc)
        return names.isEmpty ? nil : (project, names)
    }

    /// CF-304: the cards in To Do that wait for a credential name, for the app's warning. Names only, never values.
    public func waitingForAccess() throws -> [(card: String, project: String, names: [String])] {
        let rows = try db.query("""
            SELECT c.seq, c.name, c.desc FROM cards c JOIN lists l ON l.id = c.list
            WHERE l.name = ? AND l.closed = 0 AND c.closed = 0 ORDER BY c.pos
            """, [.text(ListKind.toDo.rawValue)])
        return rows.compactMap { r in
            waitingNames(name: r[1].text ?? "", desc: r[2].text ?? "").map { ("CF-\(r[0].int ?? 0)", $0.project, $0.names) }
        }
    }

    public func comment(_ idOrAlias: String, _ text: String, by: Author, at: Date? = nil, once: Bool = false) throws {
        let c = try need(idOrAlias), when = at.map { $0.timeIntervalSince1970 } ?? stamp()
        try db.transaction {
            if once, !(try db.query("SELECT 1 FROM comments WHERE card = ? AND author = ? AND text = ? LIMIT 1",
                                    [.int(c.seq), .text(by.raw), .text(text)])).isEmpty { return }
            try refuseOnDelivered(c, by: by)
            try applyComment(c, text, by: by, at: when)
        }
    }

    /// CF-312: whether the user marked the card delivered and it is still in Done that way: the last move was the user's,
    /// to Done, and the card has the user's signed delivery comment.
    func markedDelivered(_ idOrAlias: String) throws -> Bool { try markedDelivered(try need(idOrAlias)) }

    private func markedDelivered(_ c: StoredCard) throws -> Bool {
        guard let done = try? listID(.done), try db.query("SELECT list FROM cards WHERE seq = ?", [.int(c.seq)]).first?[0].text == done else { return false }
        let last = try db.query("SELECT author, detail FROM changes WHERE card = ? AND kind = 'move' ORDER BY id DESC LIMIT 1", [.text(c.cf)]).first
        guard last?[0].text == Author.user.raw, last?[1].text == "to Done" else { return false }
        return !(try db.query("SELECT 1 FROM comments WHERE card = ? AND author = ? AND substr(text, 1, ?) = ? LIMIT 1",
                              [.int(c.seq), .text(Author.user.raw), .int(Int64(deliveredSignature.count)), .text(deliveredSignature)]).isEmpty)
    }

    /// A tick the dispatcher began before the delivery must not move the card again or ask on it. Moving the card back to
    /// Ready, by hand, gives it back to the dispatcher.
    private func refuseOnDelivered(_ c: StoredCard, by: Author) throws {
        if by == .dispatcher, try markedDelivered(c) { throw StoreError.notAllowed("Sergio marked \(c.cf) delivered, so the dispatcher no longer changes it or comments on it.") }
    }

    private func applyComment(_ c: StoredCard, _ text: String, by: Author, at when: Double) throws {
        try db.run("INSERT INTO comments(card, at, author, text) VALUES (?, ?, ?, ?)", [.int(c.seq), .real(when), .text(by.raw), .text(text)])
        try db.run("UPDATE cards SET active = ? WHERE seq = ?", [.real(stamp()), .int(c.seq)])
        try log(c.cf, "comment", by, text)
    }

    /// At the top of the list, like the dispatcher asks Trello for.
    @discardableResult public func createCard(list: String, name: String, desc: String, by: Author) throws -> Data {
        _ = try needList(list)
        var made = "", stored = desc
        try db.transaction { (made, stored) = try insertCard(list: list, name: name, desc: desc, by: by) }
        let object: [String: Any] = ["id": made, "shortLink": made, "name": name, "desc": stored, "idList": list, "shortUrl": "cherryflow://card/\(made)", "idLabels": [String](), "idBoard": boardID]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Inside a transaction the caller holds. Returns the new CF id and the desc as stored.
    private func insertCard(list: String, name raw: String, desc sent: String, by: Author) throws -> (id: String, desc: String) {
        let t = stamp(), names = try shownNames(), name = storingTitle(raw, names)
        let desc = withProjectRules(sent, name: name, names: names)
        try db.run("INSERT INTO cards(list, name, desc, pos, created, active) VALUES (?, ?, ?, ?, ?, ?)", [.text(list), .text(name), .text(desc), .real(try top(of: list)), .real(t), .real(t)])
        let seq = db.lastID, made = "CF-\(seq)"
        try db.run("UPDATE cards SET short = ? WHERE seq = ?", [.text(made), .int(seq)])
        try log(made, "create", by, name)
        return (made, desc)
    }

    /// CF-407: the desc with the project's rules block appended under `## Project rules`. The file is read on every call, so
    /// rules saved after the agent started reach the next card. No file, no free text or a desc that already has a block: as sent.
    private func withProjectRules(_ desc: String, name: String, names: [String: String]) -> String {
        guard !desc.contains("<project-rules") else { return desc }
        guard let found = projectRulesFor(name: name, names: names),
              let block = projectRulesBlock(project: found.project, rules: found.rules) else { return desc }
        return desc + projectRulesHeading + block
    }

    /// The project's key in `project-rules.json` and its rules, for a stored card title, or nil.
    private func projectRulesFor(name: String, names: [String: String]) -> (project: String, rules: ProjectRules)? {
        guard let projectRules else { return nil }
        let stored = parseTitle(name).project
        guard !stored.isEmpty else { return nil }
        // Names match as the chat and the titles do (`sameName`). The app keeps rules under the name it shows; a renamed
        // business's titles keep the old one.
        let shown = names[stored] ?? names.sorted { $0.key < $1.key }.first { sameName($0.key, stored) }?.value ?? stored
        let book = ProjectRulesBook.load(url: projectRules)
        // The shown name first, then the stored one; for each, an exact key wins over one that differs only in case.
        let keys = book.rules.keys.sorted()
        func key(_ name: String) -> String? { book[name] != nil ? name : keys.first { sameName($0, name) } }
        guard let project = key(shown) ?? key(stored), let rules = book[project] else { return nil }
        return (project, rules)
    }

    /// Adds it once. A missing label is created.
    public func label(_ idOrAlias: String, _ name: String, color: String, by: Author) throws {
        let c = try need(idOrAlias)
        try db.transaction {
            var id = try db.query("SELECT id FROM labels WHERE name = ?", [.text(name)]).first?[0].text
            if id == nil { id = "label-\(UUID().uuidString.lowercased())"; try db.run("INSERT INTO labels(id, name, color) VALUES (?, ?, ?)", [.text(id!), .text(name), .text(color)]) }
            let before = db.changes
            try db.run("INSERT OR IGNORE INTO card_labels(card, label) VALUES (?, ?)", [.int(c.seq), .text(id!)])
            if db.changes > before { try log(c.cf, "label", by, name) }
        }
    }

    private func top(of list: String) throws -> Double { (try db.query("SELECT MIN(pos) FROM cards WHERE list = ?", [.text(list)]).first?[0].real).map { $0 - 1 } ?? 1 }
    private func stamp() -> Double { (now().timeIntervalSince1970 * 1000).rounded() / 1000 }
    private func log(_ card: String, _ kind: String, _ by: Author, _ detail: String) throws {
        try db.run("INSERT INTO changes(at, card, kind, author, detail) VALUES (?, ?, ?, ?, ?)", [.real(stamp()), .text(card), .text(kind), .text(by.raw), .text(detail)])
    }

    // MARK: Renaming and deleting projects and features (step 5)

    /// Renamed businesses: the project in their titles, which the dispatcher takes cards by, and the name the app shows.
    func shownNames() throws -> [String: String] {
        Dictionary(try db.query("SELECT stored, shown FROM project_names").map { ($0[0].text ?? "", $0[1].text ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    /// Only the user. A project the dispatcher works on (`businesses`, see `dispatcherBusinesses`) keeps its titles, so the dispatcher
    /// and agents go on as before; the app is shown the new name, and cards created under it get the old title. Any other project:
    /// every card whose title names it gets the new name, Done and Discarded too, in one transaction. A rename isn't activity:
    /// last activity stays, so old Done cards don't come back on the board. Returns the cards of the project. Nil businesses refuse.
    public func renameProject(_ from: String, to raw: String, by: Author, businesses: Set<String>?) throws -> [String] {
        guard by == .user else { throw StoreError.notAllowed("Only Sergio can rename a project, from the app.") }
        let shown = try shownNames()
        if let why = projectRenameProblem(from: from, to: raw, businesses: businesses, shown: shown) { throw StoreError.notAllowed(why) }
        let to = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = shown.first { sameName($0.value, from) }?.key ?? from
        let all = try db.query("SELECT seq, name FROM cards ORDER BY seq").compactMap { r in r[0].int.map { ($0, r[1].text ?? "") } }
        let mine = all.filter { renamedTitle($0.1, from: stored, to: stored) != nil }

        if let businesses, dispatcherBusiness(project: stored, businesses: businesses) != nil {
            let others = Set(all.map { parseTitle($0.1).project }).filter { !sameName($0, stored) }
            if others.contains(where: { sameName($0, to) }) { throw StoreError.notAllowed("\(to) is a project already, and the dispatcher's \(stored) cards can't join it. Choose another name.") }
            let key = shown.keys.first { sameName($0, stored) } ?? stored
            try db.transaction {
                if sameName(to, stored) { try db.run("DELETE FROM project_names WHERE stored = ?", [.text(key)]) }
                else { try db.run("INSERT OR REPLACE INTO project_names(stored, shown) VALUES (?, ?)", [.text(key), .text(to)]) }
                try log("project", "project name", by, sameName(to, stored) ? "\(key) shown as itself again" : "\(key) shown as \(to)")
            }
            return mine.map { "CF-\($0.0)" }
        }

        var changed: [String] = []
        try db.transaction {
            for (seq, name) in mine {
                guard let next = renamedTitle(name, from: stored, to: to), next != name else { continue }
                try db.run("UPDATE cards SET name = ? WHERE seq = ?", [.text(next), .int(seq)])
                try log("CF-\(seq)", "name", by, next)
                changed.append("CF-\(seq)")
            }
        }
        return changed
    }

    /// The `Topic:` line of each card named, when it names `from`. The app names the cards, because a feature can also
    /// be set by hand, which only the app knows. Only the user; all or nothing; last activity stays, as for a project.
    public func renameTopic(cards: [String], from: String, to: String, by: Author) throws -> [String] {
        guard by == .user else { throw StoreError.notAllowed("Only Sergio can rename a feature, from the app.") }
        if let why = groupNameProblem(to, .feature) { throw StoreError.notAllowed(why) }
        var changed: [String] = []
        try db.transaction {
            for id in cards {
                let c = try need(id)
                guard let desc = try db.query("SELECT desc FROM cards WHERE seq = ?", [.int(c.seq)]).first?[0].text,
                      let next = renamedTopic(desc, from: from, to: to), next != desc else { continue }
                try db.run("UPDATE cards SET desc = ? WHERE seq = ?", [.text(next), .int(c.seq)])
                try log(c.cf, "description", by, next)
                changed.append(c.cf)
            }
        }
        return changed
    }

    /// Moves every card named to Discarded, running ones too, in one transaction. Cards in Done or Discarded stay where they are.
    /// One unknown card refuses all of it. Only the user: it deletes a project or a feature.
    public func discard(_ cards: [String], by: Author) throws -> [String] {
        guard by == .user else { throw StoreError.notAllowed("Only Sergio can delete a project or a feature, from the app.") }
        let dropped = try listID(.discarded), done = try? listID(.done)
        var moved: [String] = []
        try db.transaction {
            for id in cards {
                let c = try need(id)
                let list = try db.query("SELECT list FROM cards WHERE seq = ?", [.int(c.seq)]).first?[0].text
                guard list != dropped, list != done, !moved.contains(c.cf) else { continue }
                try db.run("UPDATE cards SET list = ?, pos = ?, active = ? WHERE seq = ?", [.text(dropped), .real(try top(of: dropped)), .real(stamp()), .int(c.seq)])
                try log(c.cf, "move", by, "to Discarded")
                moved.append(c.cf)
            }
        }
        return moved
    }

    // MARK: What agents may do

    /// Agents create in To Do or Backlog only. To Do needs a card the dispatcher can work from.
    public func createTask(_ list: ListKind, title: String, desc: String, agent: String) throws -> String {
        guard list == .toDo || list == .backlog else { throw StoreError.notAllowed("Agents can create tasks in To Do or Backlog only.") }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw StoreError.notAllowed("A task needs a title.") }
        if list == .toDo, let why = try toDoProblem(title: title, desc: desc) { throw StoreError.notAllowed(why) }
        let made = try JSONSerialization.jsonObject(with: createCard(list: try listID(list), name: title, desc: desc, by: .agent(agent))) as? [String: Any]
        return made?["id"] as? String ?? ""
    }

    /// Why a card can't go to To Do, or nil when the dispatcher can work from it.
    /// Only for new cards (createTask, createFeature): their text counts whole.
    private func toDoProblem(title: String, desc: String) throws -> String? {
        try toDoProblems(title: title, desc: desc, new: true) { try resolve($0) != nil }
    }

    private func listID(_ kind: ListKind) throws -> String {
        guard let id = try db.query("SELECT id, name FROM lists WHERE closed = 0 ORDER BY pos").first(where: { ListKind(listName: $0[1].text ?? "") == kind })?[0].text else {
            throw StoreError.noList(kind.rawValue)
        }
        return id
    }

    /// Every card of a feature, or none (step 4, R72). Cards are made in the order given; `{{D1}}` in a desc becomes the id made for D1,
    /// so it must name an earlier card. Each passes the To Do checks agents get. A refusal undoes all of it and starts with the card's ref.
    /// Only the user, through the app: agents can't create features in v1.
    public func createFeature(_ cards: [NewFeatureCard], by: Author) throws -> [String: String] {
        guard by == .user else { throw StoreError.notAllowed("Only Sergio can create a feature, from the app.") }
        guard !cards.isEmpty else { throw StoreError.notAllowed("A feature needs at least one card.") }
        var made: [String: String] = [:]
        try db.transaction {
            for card in cards {
                func refuse(_ why: String) -> StoreError { .notAllowed("\(card.ref): \(why)") }
                guard made[card.ref] == nil else { throw refuse("Another card has the same ref.") }
                guard card.list == .toDo || card.list == .backlog else { throw refuse("A feature's cards go to To Do or Backlog only.") }
                let title = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { throw refuse("A task needs a title.") }
                let desc = try fillPlaceholders(card.desc, made: made, refuse: refuse)
                if card.list == .toDo, let why = try toDoProblem(title: title, desc: desc) { throw refuse(why) }
                made[card.ref] = try insertCard(list: try listID(card.list), name: title, desc: desc, by: by).id
            }
        }
        return made
    }

    /// `{{Dn}}` replaced by the ids made so far, through CherryCore's `resolve` as the review does. One that names no card made yet
    /// is a refusal. Other braces, such as `{{version}}` or `${{github.ref}}`, are text and stay as written.
    private func fillPlaceholders(_ desc: String, made: [String: String], refuse: (String) -> StoreError) throws -> String {
        if let m = desc.matches(of: /\{\{(D\d+)\}\}/).first(where: { made[String($0.output.1)] == nil }) {
            throw refuse("{{\(m.output.1)}} names no card created before it.")
        }
        return CherryCore.resolve(desc: desc, ids: made)
    }

    /// Only a retry or a wait, and only with the dispatcher's own recommended words.
    @discardableResult public func answer(_ idOrAlias: String, agent: String, dispatcher: DispatcherData) throws -> String {
        let c = try need(idOrAlias), comments = try allComments(c)
        let open = answerable(card: c.cf, dispatcher: dispatcher, comments: comments)
        if case .no(let why) = open { throw StoreError.notAllowed(why.isEmpty ? "Nobody would read an answer on \(c.cf) now." : why) }
        guard let ask = latestAsk(comments) else { throw StoreError.notAllowed("\(c.cf) has no question from the dispatcher.") }
        guard let reply = agentReply(ask: ask, pr: dispatcher.cards[c.cf]?.pr, answer: open) else {
            throw StoreError.notAllowed("Only Sergio can answer this one: it is not a retry or a wait.")
        }
        try comment(c.cf, reply, by: .agent(agent))
        return reply
    }

    // MARK: Import and the change report

    /// From a Trello board export plus its comment actions. Only into an empty store.
    @discardableResult public func importBoard(_ board: Data, actions: Data) throws -> [String: Int] {
        struct Board: Decodable {
            struct L: Decodable { var id, name: String; var closed: Bool?; var pos: Double? }
            struct C: Decodable { var id, shortLink, name: String; var desc: String?; var idList: String; var pos: Double?; var idLabels: [String]?; var closed: Bool? }
            struct Tag: Decodable { var id: String; var name: String?; var color: String? }
            var id: String?; var lists: [L]; var cards: [C]; var labels: [Tag]?
        }
        struct Act: Decodable { struct D: Decodable { struct Ref: Decodable { var id: String }; var text: String?; var card: Ref? }; var type: String; var date: String; var data: D }
        let b = try JSONDecoder().decode(Board.self, from: board)
        let acts = try JSONDecoder().decode([Act].self, from: actions)
        guard try db.query("SELECT COUNT(*) FROM cards").first?[0].int == 0 else { throw StoreError.notEmpty }

        var counts: [String: Int] = [:]
        let names = Dictionary(b.lists.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        // Trello ids start with the creation time in seconds.
        func made(_ id: String) -> Double { Double(UInt64(id.prefix(8), radix: 16) ?? 0) }
        try db.transaction {
            if let id = b.id { try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES ('board', ?)", [.text(id)]) }
            for (i, l) in b.lists.enumerated() { try db.run("INSERT INTO lists(id, name, pos, closed) VALUES (?, ?, ?, ?)", [.text(l.id), .text(l.name), .real(l.pos ?? Double(i)), .int(l.closed == true ? 1 : 0)]) }
            for t in b.labels ?? [] where !(t.name ?? "").isEmpty { try db.run("INSERT OR IGNORE INTO labels(id, name, color) VALUES (?, ?, ?)", [.text(t.id), .text(t.name!), t.color.map(Value.text) ?? .null]) }
            var seqs: [String: Int64] = [:]
            for c in b.cards.sorted(by: { (made($0.id), $0.id) < (made($1.id), $1.id) }) {
                guard names[c.idList] != nil else { throw StoreError.noList(c.idList) }
                try db.run("INSERT INTO cards(trello_id, short, list, name, desc, pos, closed, created, active) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                           [.text(c.id), .text(c.shortLink), .text(c.idList), .text(c.name), .text(c.desc ?? ""), .real(c.pos ?? 0), .int(c.closed == true ? 1 : 0), .real(made(c.id)), .real(made(c.id))])
                let seq = db.lastID
                seqs[c.id] = seq
                for l in c.idLabels ?? [] { try db.run("INSERT OR IGNORE INTO card_labels(card, label) SELECT ?, id FROM labels WHERE id = ?", [.int(seq), .text(l)]) }
                counts[names[c.idList]!, default: 0] += 1
                try log("CF-\(seq)", "import", .importBot, "\(c.shortLink) \(c.name)")
            }
            for a in acts where a.type == "commentCard" {
                guard let text = a.data.text, let card = a.data.card?.id, let seq = seqs[card], let at = isoDate(a.date) else { continue }
                let author: Author = text.firstMatch(of: /^\s*[^|\n]{2,40} \|/) != nil ? .importBot : .importHuman
                try db.run("INSERT INTO comments(card, at, author, text) VALUES (?, ?, ?, ?)", [.int(seq), .real(at.timeIntervalSince1970), .text(author.raw), .text(text)])
                try db.run("UPDATE cards SET active = MAX(active, ?) WHERE seq = ?", [.real(at.timeIntervalSince1970), .int(seq)])
                try log("CF-\(seq)", "comment", author, text)
            }
        }
        return counts
    }

    /// Every write after `since`, oldest first.
    public func changes(since: Date) throws -> [Change] {
        try db.query("SELECT at, card, kind, author, detail FROM changes WHERE at > ? ORDER BY id", [.real(since == .distantPast ? -Double.greatestFiniteMagnitude : since.timeIntervalSince1970)]).map {
            Change(at: Date(timeIntervalSince1970: $0[0].real ?? 0), card: $0[1].text ?? "", kind: $0[2].text ?? "", author: $0[3].text ?? "", detail: $0[4].text ?? "")
        }
    }
}

/// The dispatcher's state with card keys moved from Trello ids to CF ids. Everything else stays. Keys with no card are kept and returned.
public func rewriteState(_ json: Data, store: Store) throws -> (Data, unknown: [String]) {
    guard var root = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw StoreError.notAllowed("state.json is not an object.") }
    var unknown: [String] = []
    for section in ["cards", "groom"] {
        guard let old = root[section] as? [String: Any] else { continue }
        var new: [String: Any] = [:]
        for (key, value) in old {
            if let c = try store.resolve(key), c.trelloID == key || c.cf == key { new[c.cf] = value }
            else { new[key] = value; if !unknown.contains(key) { unknown.append(key) } }
        }
        root[section] = new
    }
    return (try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted]), unknown.sorted())
}

private func iso(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: d)
}

// MARK: SQLite

enum Value {
    case int(Int64), real(Double), text(String), null
    var int: Int64? { if case .int(let v) = self { v } else if case .real(let v) = self { Int64(v) } else { nil } }
    var real: Double? { if case .real(let v) = self { v } else if case .int(let v) = self { Double(v) } else { nil } }
    var text: String? { if case .text(let v) = self { v } else { nil } }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class DB {
    private var handle: OpaquePointer?

    init(path: String) throws {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { throw StoreError.sqlite(message) }
        sqlite3_busy_timeout(handle, 5_000)
        try exec("PRAGMA foreign_keys = ON;")
    }
    deinit { sqlite3_close_v2(handle) }

    var message: String { handle.map { String(cString: sqlite3_errmsg($0)) } ?? "could not open" }
    var lastID: Int64 { sqlite3_last_insert_rowid(handle) }
    var changes: Int32 { sqlite3_total_changes(handle) }
    var lastChanges: Int32 { sqlite3_changes(handle) }

    func exec(_ sql: String) throws { guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.sqlite(message) } }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do { try body(); try exec("COMMIT") } catch { try? exec("ROLLBACK"); throw error }
    }

    func run(_ sql: String, _ args: [Value] = []) throws { _ = try query(sql, args) }

    func query(_ sql: String, _ args: [Value] = []) throws -> [[Value]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw StoreError.sqlite(message) }
        defer { sqlite3_finalize(stmt) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case .int(let v): sqlite3_bind_int64(stmt, n, v)
            case .real(let v): sqlite3_bind_double(stmt, n, v)
            case .text(let v): sqlite3_bind_text(stmt, n, v, -1, transient)
            case .null: sqlite3_bind_null(stmt, n)
            }
        }
        var rows: [[Value]] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw StoreError.sqlite(message) }
            rows.append((0..<sqlite3_column_count(stmt)).map { c in
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: .int(sqlite3_column_int64(stmt, c))
                case SQLITE_FLOAT: .real(sqlite3_column_double(stmt, c))
                case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(stmt, c)))
                default: .null
                }
            })
        }
        return rows
    }
}

/// Moves whole Trello ids to CF ids in any JSON file, as keys or as string values. Returns how many it changed.
/// With `toTrello`, the other way, for an undo: CF ids of imported cards go back to their Trello ids; new cards keep theirs.
public func rewriteIDs(_ json: Data, store: Store, toTrello: Bool = false) throws -> (data: Data, changed: Int) {
    var changed = 0
    func cf(_ s: String) throws -> String? {
        if toTrello {
            guard s.hasPrefix("CF-"), let c = try store.resolve(s), c.cf == s else { return nil }
            return c.trelloID
        }
        guard s.count == 24, s.allSatisfy(\.isHexDigit), let c = try store.resolve(s), c.trelloID == s else { return nil }
        return c.cf
    }
    func walk(_ v: Any) throws -> Any {
        switch v {
        case let d as [String: Any]:
            var out: [String: Any] = [:]
            for (k, value) in d { let key = try cf(k); if key != nil { changed += 1 }; out[key ?? k] = try walk(value) }
            return out
        case let a as [Any]: return try a.map(walk)
        case let s as String: if let id = try cf(s) { changed += 1; return id }; return s
        default: return v
        }
    }
    let root = try walk(try JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed]))
    return (try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]), changed)
}

/// How many daily backups to keep: settings.json's `upkeep.backupsKept`. 14 without the file, the value, or one under 1.
public func backupsKept(settings file: URL) -> Int {
    struct S: Decodable { struct U: Decodable { var backupsKept: Int? }; var upkeep: U? }
    guard let data = try? Data(contentsOf: file), let kept = (try? JSONDecoder().decode(S.self, from: data))?.upkeep?.backupsKept, kept >= 1 else { return 14 }
    return kept
}
