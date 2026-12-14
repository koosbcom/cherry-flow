import Foundation

/// An error the dispatcher logged about itself, not about one card.
public struct DispatcherFault: Equatable, Sendable {
    public var at: Date
    public var message: String
    /// It ended the dispatcher. The others ended one round.
    public var fatal: Bool
    public init(at: Date, message: String, fatal: Bool) { self.at = at; self.message = message; self.fatal = fatal }
}

/// Reads only the end of the log, where the recent ones are.
public func loadFaults(_ data: Data, since: Date) -> [DispatcherFault] {
    struct Line: Decodable { var t, card, error: String? }
    let decoder = JSONDecoder(), marker = Data(#""error":"#.utf8)
    return data.suffix(200_000).split(separator: UInt8(ascii: "\n")).compactMap { line in
        guard line.range(of: marker) != nil, let e = try? decoder.decode(Line.self, from: line), e.card == nil, let text = e.error, let at = e.t.flatMap(isoDate), at >= since else { return nil }
        for (start, fatal) in [("fatal: ", true), ("tick: ", false)] where text.hasPrefix(start) { return DispatcherFault(at: at, message: String(text.dropFirst(start.count)), fatal: fatal) }
        return nil
    }
}

/// Everything the watcher may look at, taken at one moment. Nil means it could not be read.
public struct Sighting: Sendable {
    public var now: Date
    /// When this Mac last woke or the app started. Old times mean nothing right after that.
    public var awakeSince: Date
    public var dispatcher: DispatcherData?
    public var stateSaved: Date?
    public var faults: [DispatcherFault]
    public var freeBytes: Int64?
    public var board: BoardSnapshot?
    /// T3 was read, or is known not to be reachable.
    public var t3Settled: Bool
    /// Cards with an answer on its way.
    public var answered: Set<String>
    /// Formats the numbers the notifications show.
    public var locale: Locale
    public init(now: Date, awakeSince: Date, dispatcher: DispatcherData? = nil, stateSaved: Date? = nil, faults: [DispatcherFault] = [], freeBytes: Int64? = nil, board: BoardSnapshot? = nil, t3Settled: Bool = true, answered: Set<String> = [], locale: Locale = .current) {
        self.now = now; self.awakeSince = awakeSince; self.dispatcher = dispatcher; self.stateSaved = stateSaved; self.faults = faults; self.freeBytes = freeBytes; self.board = board; self.t3Settled = t3Settled; self.answered = answered; self.locale = locale
    }
}

/// For the locked tests, which use the first name. It must stay internal: a public `Observation` hides Apple's module of that name from the app.
typealias Observation = Sighting

public struct Alert: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case decision, stuck, dispatcher, disk, deliverable, plan }
    public var id: String
    public var kind: Kind
    public var title: String
    public var body: String
    public var card: String?
    public var sound: Bool { kind != .stuck }
    public init(id: String, kind: Kind, title: String, body: String, card: String? = nil) { self.id = id; self.kind = kind; self.title = title; self.body = body; self.card = card }
}

/// Decides what is worth a notification, and remembers it.
///
/// A question is known by its card and the moment the dispatcher started waiting, so the same one is never announced twice.
public struct Watcher: Codable, Equatable, Sendable {
    private static let patience: TimeInterval = 90 // for the text of a question
    private static let silence: TimeInterval = 180, settling: TimeInterval = 300, window: TimeInterval = 600
    private static let lowDisk: Int64 = 10_000_000_000, enoughDisk: Int64 = 15_000_000_000

    private var known: [String: String]? // question to the notification that announced it, "" for none. Nil before the first look.
    private var lists: [String: String]? // the same for access lists, which only Trello has
    private var stuck: [String: String]? // card to the phase in which it was announced
    private var waiting: [String: Date] = [:] // questions without their text, and since when
    // What is wrong right now, also after it was announced. Kept as facts, so a saved warning reads in the language shown now.
    private var dispatcherIssue: WatcherWarning?
    private var diskIssue: WatcherWarning?
    public init() {}

    /// What is wrong with the dispatcher right now, in the current language.
    public var dispatcherProblem: String? { dispatcherIssue?.text() }
    /// What is wrong with the disk right now, in the current language.
    public var diskProblem: String? { diskIssue?.text() }

    /// New questions whose text is not here yet.
    public var waitingForText: Bool { !waiting.isEmpty }
    /// When the newest of them was noticed. A read of the board that began later should have its text.
    public var newestWaiting: Date? { waiting.values.max() }

    public mutating func look(_ o: Sighting) -> (show: [Alert], remove: [String]) {
        var show: [Alert] = [], remove: [String] = []
        lookAtQuestions(o, &show, &remove)
        lookAtAccess(o, &show, &remove)
        lookAtAgents(o, &show, &remove)
        lookAtDispatcher(o, &show, &remove)
        lookAtDisk(o, &show, &remove)
        return (show, remove)
    }

    private mutating func lookAtQuestions(_ o: Sighting, _ show: inout [Alert], _ remove: inout [String]) {
        guard let data = o.dispatcher else { return }
        var open: [String: (card: String, since: Date)] = [:]
        func add(_ card: String, _ since: Date) { open["\(card)@\(Int(since.timeIntervalSince1970 * 1000))"] = (card, since) }
        for (id, s) in data.cards where s.phase == .asking || s.phase == .approval { if let at = s.phaseAt ?? s.askAt { add(id, at) } }
        for (id, r) in data.readiness { add(id, r.askAt) }

        guard let before = known else { known = open.mapValues { _ in "" }; return }
        var now = before.filter { open[$0.key] != nil }
        remove += closed(before, now)
        waiting = waiting.filter { open[$0.key] != nil }

        var ready: [(key: String, alert: Alert)] = []
        for (key, q) in open.sorted(by: { ($0.value.since, $0.key) < ($1.value.since, $1.key) }) where now[key] == nil {
            if o.answered.contains(q.card) { now[key] = ""; waiting[key] = nil; continue }
            let since = waiting[key] ?? o.now
            let found = o.board?.decisions.first { $0.card?.id == q.card }
            // An older question on the same card must not stand in for this one.
            let text = found.flatMap { d in d.ask.map { $0.at > q.since.addingTimeInterval(-60) } == true ? d.question : nil }
            guard text != nil || o.now.timeIntervalSince(since) > Watcher.patience else { waiting[key] = since; continue }
            waiting[key] = nil
            ready.append((key, Alert(id: "decision-\(key)", kind: .decision, title: found?.card.map(name) ?? coreText("A task needs you", table: "Alerts"), body: text ?? coreText("Open Cherry Flow to see what it needs.", table: "Alerts"), card: q.card)))
        }
        if ready.count > 3 {
            let all = Alert(id: "decisions-\(ready[0].key)", kind: .decision, title: coreText("%@ new decisions", table: "Alerts", shownNumber(ready.count, o.locale)), body: coreText("Open Cherry Flow to answer them.", table: "Alerts"))
            show.append(all)
            for r in ready { now[r.key] = all.id }
        } else {
            for r in ready { show.append(r.alert); now[r.key] = r.alert.id }
        }
        known = now
    }

    private mutating func lookAtAccess(_ o: Sighting, _ show: inout [Alert], _ remove: inout [String]) {
        guard let board = o.board, let data = o.dispatcher else { return }
        var open: [String: Decision] = [:]
        for d in board.decisions where d.kind == .access { if let c = d.card, let ask = d.ask, data.cards[c.id] == nil, data.readiness[c.id] == nil { open["\(c.id)@\(Int(ask.at.timeIntervalSince1970 * 1000))"] = d } }
        guard let before = lists else { lists = open.mapValues { _ in "" }; return }
        var now = before.filter { open[$0.key] != nil }
        remove += closed(before, now)
        for (key, d) in open.sorted(by: { $0.key < $1.key }) where now[key] == nil {
            let alert = Alert(id: "access-\(key)", kind: .decision, title: coreText("Access is missing", table: "Alerts"), body: d.question, card: d.card?.id)
            show.append(alert); now[key] = alert.id
        }
        lists = now
    }

    private mutating func lookAtAgents(_ o: Sighting, _ show: inout [Alert], _ remove: inout [String]) {
        guard let board = o.board, o.t3Settled else { return }
        func phase(_ t: TaskItem) -> String { t.phase == nil ? t.stuck ?? "" : "\(Int((t.since?.timeIntervalSince1970 ?? 0) * 1000))" }
        guard var now = stuck else { stuck = Dictionary(board.stuck().map { ($0.id, phase($0)) }, uniquingKeysWith: { a, _ in a }); return }
        let tasks = Dictionary(board.tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, old) in now where tasks[id].map(phase) != old { now[id] = nil; remove.append("stuck-\(id)") }
        if o.now.timeIntervalSince(o.awakeSince) >= Watcher.settling {
            for t in board.stuck() where now[t.id] == nil {
                now[t.id] = phase(t)
                remove.removeAll { $0 == "stuck-\(t.id)" } // the new one takes its place
                show.append(Alert(id: "stuck-\(t.id)", kind: .stuck, title: name(t), body: coreText("Stuck: %@", table: "Alerts", t.stuck ?? ""), card: t.id))
            }
        }
        stuck = now
    }

    private mutating func lookAtDispatcher(_ o: Sighting, _ show: inout [Alert], _ remove: inout [String]) {
        let recent = o.faults.filter { o.now.timeIntervalSince($0.at) < Watcher.window }
        let crashes = recent.filter(\.fatal), rounds = recent.filter { !$0.fatal }
        let quiet = o.stateSaved.map { o.now.timeIntervalSince($0) } ?? 0
        var problem: WatcherWarning?
        // A full disk causes other errors after it, so it is the one to name.
        func reason(_ f: [DispatcherFault]) -> String { String((f.last { $0.message.contains("ENOSPC") } ?? f.max { $0.at < $1.at })?.message.prefix(140) ?? "") }
        if crashes.count >= 3 { problem = .crashed(times: crashes.count, reason: reason(crashes)) }
        else if rounds.count >= 10 { problem = .failing(reason: reason(rounds)) }
        else if quiet > Watcher.silence {
            // Right after waking, everything looks old. That proves nothing, good or bad.
            if o.now.timeIntervalSince(o.awakeSince) <= Watcher.silence { return }
            problem = .silent(minutes: Int(quiet / 60))
        } else if o.stateSaved == nil { return }
        if let problem, dispatcherIssue == nil { show.append(Alert(id: "dispatcher", kind: .dispatcher, title: coreText("The dispatcher is not working", table: "Alerts"), body: problem.text(o.locale))) }
        if problem == nil, dispatcherIssue != nil { remove.append("dispatcher") }
        dispatcherIssue = problem
    }

    private mutating func lookAtDisk(_ o: Sighting, _ show: inout [Alert], _ remove: inout [String]) {
        guard let free = o.freeBytes else { return }
        if free >= Watcher.enoughDisk {
            if diskIssue != nil { diskIssue = nil; remove.append("disk") }
        } else if free < Watcher.lowDisk || diskIssue != nil {
            let issue = WatcherWarning.lowDisk(gigabytes: free / 1_000_000_000)
            if diskIssue == nil { show.append(Alert(id: "disk", kind: .disk, title: coreText("Your disk is almost full", table: "Alerts"), body: issue.text(o.locale))) }
            diskIssue = issue
        }
    }

    private enum CodingKeys: String, CodingKey { case known, lists, stuck, waiting, dispatcherIssue, diskIssue, dispatcherProblem, diskProblem }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        known = try c.decodeIfPresent([String: String].self, forKey: .known)
        lists = try c.decodeIfPresent([String: String].self, forKey: .lists)
        stuck = try c.decodeIfPresent([String: String].self, forKey: .stuck)
        waiting = try c.decodeIfPresent([String: Date].self, forKey: .waiting) ?? [:]
        // State saved before warnings were kept as facts holds their English text.
        dispatcherIssue = try c.decodeIfPresent(WatcherWarning.self, forKey: .dispatcherIssue)
            ?? c.decodeIfPresent(String.self, forKey: .dispatcherProblem).map(WatcherWarning.init(english:))
        diskIssue = try c.decodeIfPresent(WatcherWarning.self, forKey: .diskIssue)
            ?? c.decodeIfPresent(String.self, forKey: .diskProblem).map(WatcherWarning.init(english:))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(known, forKey: .known)
        try c.encodeIfPresent(lists, forKey: .lists)
        try c.encodeIfPresent(stuck, forKey: .stuck)
        try c.encode(waiting, forKey: .waiting)
        try c.encodeIfPresent(dispatcherIssue, forKey: .dispatcherIssue)
        try c.encodeIfPresent(diskIssue, forKey: .diskIssue)
    }

    private func name(_ t: TaskItem) -> String { "\(t.project): \(t.title)" }
    /// Notifications that announced something before and nothing that is still open.
    private func closed(_ before: [String: String], _ now: [String: String]) -> [String] { Set(before.values).subtracting(now.values).subtracting([""]).sorted() }
}

/// A warning the watcher keeps while it lasts, as facts rather than text.
enum WatcherWarning: Codable, Equatable, Sendable {
    case crashed(times: Int, reason: String)
    case failing(reason: String)
    case silent(minutes: Int)
    case lowDisk(gigabytes: Int64)
    /// Saved text that matched none of the above.
    case text(String)

    func text(_ locale: Locale = .current) -> String {
        switch self {
        case let .crashed(times, reason): coreText("It crashed %@ times in 10 minutes: %@", table: "Alerts", shownNumber(times, locale), reason)
        case let .failing(reason): coreText("It keeps failing: %@", table: "Alerts", reason)
        case let .silent(minutes): coreText("It has not done anything for %@ minutes, so no task moves.", table: "Alerts", shownNumber(minutes, locale))
        case let .lowDisk(gigabytes): coreText("%@ GB left. The dispatcher crashes when there is no space.", table: "Alerts", shownNumber(gigabytes, locale))
        case let .text(text): text
        }
    }

    /// Reads a warning saved as English text by an earlier version.
    init(english s: String) {
        func number(_ text: Substring) -> Int64? { Int64(text.filter(\.isNumber)) }
        if s.hasPrefix("It crashed "), let cut = s.range(of: " times in 10 minutes: "), let n = number(s[s.index(s.startIndex, offsetBy: 11)..<cut.lowerBound]) {
            self = .crashed(times: Int(n), reason: String(s[cut.upperBound...]))
        } else if s.hasPrefix("It keeps failing: ") {
            self = .failing(reason: String(s.dropFirst("It keeps failing: ".count)))
        } else if s.hasPrefix("It has not done anything for "), let cut = s.range(of: " minutes, so no task moves."),
                  let n = number(s[s.index(s.startIndex, offsetBy: 29)..<cut.lowerBound]) {
            self = .silent(minutes: Int(n))
        } else if let cut = s.range(of: " GB left."), let n = number(s[..<cut.lowerBound]) {
            self = .lowDisk(gigabytes: n)
        } else {
            self = .text(s)
        }
    }
}

/// A count shown to the user, grouped the way their locale writes it (1.000 in pt-BR). Never used for stored text.
func shownNumber<N: BinaryInteger>(_ n: N, _ locale: Locale = .current) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.locale = locale
    return f.string(from: NSNumber(value: Int64(n))) ?? "\(n)"
}
