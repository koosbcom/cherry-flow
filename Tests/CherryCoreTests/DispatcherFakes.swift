import Foundation
@testable import CherryCore

// Fakes of every dispatcher port. Each one records every call, failed ones included, with all its arguments, as
// "name arg | arg | …", and keeps its state behind a lock so concurrent calls are all recorded.

/// Shared by the fakes: a lock and the list of calls.
class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { locked { log } }
    func locked<T>(_ f: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try f() }
    func record(_ name: String, _ args: [String?]) {
        let line = args.isEmpty ? name : name + " " + args.map { $0 ?? "nil" }.joined(separator: " | ")
        locked { log.append(line) }
    }
}

private func describe(_ p: T3Pick) -> String { "\(p.provider)/\(p.model)/\(p.effort ?? "nil")" }

/// A clock that moves only when a test says so. Starts at `noon`.
final class FixedClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ now: Date = noon) { t = now }
    convenience init(minutesAgo: Double) { self.init(ago(minutesAgo)) }
    var now: Date { lock.lock(); defer { lock.unlock() }; return t }
    func advance(_ minutes: Double) { lock.lock(); t = t.addingTimeInterval(minutes * 60); lock.unlock() }
}

struct FakeError: Error, Equatable { var message: String }

final class FakeT3: CallLog, T3Threads, @unchecked Sendable {
    private var _statuses: [String: T3Status] = [:], _replies: [String: String] = [:], _selections: [String: T3Pick] = [:]
    private var _limitList: [T3Limit] = [], _pending: [String: [T3Pending]] = [:], _projects: [T3Project] = []
    private var _limitsBroken = false, _failSend = 0, _failSwitch = 0, _lostSwitch = 0, started = 0
    private var _threadStatuses: [String: T3ThreadStatus] = [:], _models: [String: [String]] = [:]
    var health: T3Health = .ok("0.0.0-test")
    /// What `status(thread:)` answers for a thread; without one it follows `statuses`.
    var threadStatuses: [String: T3ThreadStatus] { get { locked { _threadStatuses } } set { locked { _threadStatuses = newValue } } }
    var modelList: [String: [String]] { get { locked { _models } } set { locked { _models = newValue } } }
    private var _projectsDown: String?
    /// Why `projects()` fails, nil while it answers.
    var projectsDown: String? { get { locked { _projectsDown } } set { locked { _projectsDown = newValue } } }

    var statuses: [String: T3Status] { get { locked { _statuses } } set { locked { _statuses = newValue } } }
    var replies: [String: String] { get { locked { _replies } } set { locked { _replies = newValue } } }
    var selections: [String: T3Pick] { get { locked { _selections } } set { locked { _selections = newValue } } }
    var limitList: [T3Limit] { get { locked { _limitList } } set { locked { _limitList = newValue } } }
    var pendingList: [String: [T3Pending]] { get { locked { _pending } } set { locked { _pending = newValue } } }
    var projectList: [T3Project] { get { locked { _projects } } set { locked { _projects = newValue } } }
    var limitsBroken: Bool { get { locked { _limitsBroken } } set { locked { _limitsBroken = newValue } } }
    /// How many of the next calls fail.
    var failSend: Int { get { locked { _failSend } } set { locked { _failSend = newValue } } }
    var failSwitch: Int { get { locked { _failSwitch } } set { locked { _failSwitch = newValue } } }
    /// The switch happens, but the call still reports a failure.
    var lostSwitch: Int { get { locked { _lostSwitch } } set { locked { _lostSwitch = newValue } } }

    func start(_ s: T3Start) async throws -> String {
        let id: String = locked { started += 1; let id = "T\(started)"; _statuses[id] = .working; _selections[id] = s.pick; return id }
        record("start", [s.project, s.title, s.prompt, describe(s.pick), s.worktree, "-> \(id)"])
        return id
    }
    func send(_ thread: String, _ prompt: String) async throws {
        let fails: Bool = locked { if _failSend > 0 { _failSend -= 1; return true }; _statuses[thread] = .working; return false }
        record("send", [thread, prompt] + (fails ? ["failed"] : []))
        if fails { throw FakeError(message: "rpc timeout") }
    }
    func status(_ thread: String) async throws -> T3Status { record("status", [thread]); return locked { _statuses[thread] ?? .working } }
    func read(_ thread: String) async throws -> String { record("read", [thread]); return locked { _replies[thread] ?? "" } }
    func pending(_ thread: String) async throws -> [T3Pending] { record("pending", [thread]); return locked { _pending[thread] ?? [] } }
    func answer(_ thread: String, request: String, text: String) async throws { record("answer", [thread, request, text]) }
    func stop(_ thread: String) async throws { record("stop", [thread]) }
    func stop(_ thread: String, reason: String) async throws { record("stop", [thread, reason]) }
    func status(thread: String) async throws -> T3ThreadStatus {
        record("status", [thread, "detail"])
        if let s = locked({ _threadStatuses[thread] }) { return s }
        switch locked({ _statuses[thread] ?? .working }) {
        case .working: return T3ThreadStatus(state: "running")
        case .waiting: return T3ThreadStatus(state: "waiting")
        case .failed, .limit: return T3ThreadStatus(state: "error")
        case .finished: return T3ThreadStatus(state: "idle")
        }
    }
    func settle(_ thread: String) async throws { record("settle", [thread]) }
    func limits() async throws -> [T3Limit] {
        let broken = limitsBroken
        record("limits", broken ? ["failed"] : [])
        if broken { throw FakeError(message: "unknown command") }
        return limitList
    }
    func switchModel(_ thread: String, to pick: T3Pick) async throws {
        // fails: nothing changes; lost: the switch happens but the call still fails.
        let (fails, lost): (Bool, Bool) = locked {
            if _failSwitch > 0 { _failSwitch -= 1; return (true, false) }
            _selections[thread] = pick
            if _lostSwitch > 0 { _lostSwitch -= 1; return (false, true) }
            return (false, false)
        }
        record("switchModel", [thread, describe(pick)] + (fails ? ["failed"] : lost ? ["lost"] : []))
        if fails || lost { throw FakeError(message: "rpc timeout") }
    }
    func models(_ thread: String) async throws -> T3Pick {
        record("models", [thread])
        guard let s = locked({ _selections[thread] }) else { throw FakeError(message: "no thread \(thread)") }
        return s
    }
    func projects() async throws -> [T3Project] {
        let down = projectsDown
        record("projects", down.map { ["failed: \($0)"] } ?? [])
        if let down { throw T3Error.unreachable(down) }
        return projectList
    }
    func availableModels() async throws -> [String: [String]] { record("availableModels", []); return modelList }
    func selfTest() async -> T3Health { record("selfTest", []); return health }

    /// The thread stopped because its provider ran out; `minutes` until the reset, nil when T3 does not know it.
    func out(_ thread: String, _ minutes: Double?, at now: Date, error: String = "You've hit your usage limit") {
        locked {
            _statuses[thread] = .failed(error)
            _limitList.removeAll { $0.thread == thread }
            _limitList.append(T3Limit(thread: thread, resetAt: minutes.map { now.addingTimeInterval($0 * 60) }))
        }
    }
}

final class FakeBoard: CallLog, DispatcherBoard, @unchecked Sendable {
    private var _cards: [BoardCard], _notes: [String: [CardComment]] = [:]
    let clock: FixedClock
    init(clock: FixedClock = FixedClock(), cards: [BoardCard] = []) { self.clock = clock; _cards = cards }
    var cards: [BoardCard] { get { locked { _cards } } set { locked { _cards = newValue } } }
    var notes: [String: [CardComment]] { get { locked { _notes } } set { locked { _notes = newValue } } }

    /// A card by its CF id or by the legacy short id it came with.
    private func index(_ id: String) -> Int? { _cards.firstIndex { $0.id == id || $0.shortId == id } }

    func openCards() async throws -> [BoardCard] { record("openCards", []); return cards }
    func card(_ id: String) async throws -> BoardCard? { record("card", [id]); return locked { index(id).map { _cards[$0] } } }
    func move(_ id: String, to list: ListKind) async throws {
        record("move", [id, list.rawValue])
        locked { if let i = index(id) { _cards[i].list = list } }
    }
    func setDesc(_ id: String, _ desc: String) async throws {
        record("setDesc", [id, desc])
        locked { if let i = index(id) { _cards[i].desc = desc } }
    }
    func comment(_ id: String, _ text: String) async throws {
        record("comment", [id, text])
        let at = clock.now
        locked { let key = index(id).map { _cards[$0].id } ?? id; _notes[key, default: []].append(CardComment(date: at, text: text)) }
    }
    func comments(_ id: String) async throws -> [CardComment] {
        record("comments", [id])
        return locked { _notes[index(id).map { _cards[$0].id } ?? id] ?? [] }
    }
    func createCard(title: String, desc: String, list: ListKind) async throws -> BoardCard? {
        let c: BoardCard = locked { let c = BoardCard(id: "CF-\(900 + _cards.count)", list: list, title: title, desc: desc); _cards.append(c); return c }
        record("createCard", [title, desc, list.rawValue, "-> \(c.id)"])
        return c
    }
    func label(_ id: String, _ label: String) async throws { record("label", [id, label]) }
}

final class FakeGitHub: CallLog, GitHubPRs, @unchecked Sendable {
    private var _info = PRInfo(headSha: "aaaaaaa111", additions: 10, deletions: 2, changedFiles: 1, files: [PRFile(path: "src/x.ts")])
    private var _required = [PRCheck(bucket: "pass")], _all = [PRCheck(bucket: "pass")], _reviews = PRReviews(headSha: "aaaaaaa111")
    var info: PRInfo { get { locked { _info } } set { locked { _info = newValue } } }
    var requiredChecks: [PRCheck] { get { locked { _required } } set { locked { _required = newValue } } }
    var allChecks: [PRCheck] { get { locked { _all } } set { locked { _all = newValue } } }
    var reviewState: PRReviews { get { locked { _reviews } } set { locked { _reviews = newValue } } }
    private var _byURL: [String: PRInfo] = [:], _prDown: String?
    /// What `pr` answers for one URL; other URLs get `info`.
    var prByURL: [String: PRInfo] { get { locked { _byURL } } set { locked { _byURL = newValue } } }
    /// Why `pr` fails, nil while it answers.
    var prDown: String? { get { locked { _prDown } } set { locked { _prDown = newValue } } }

    func pr(_ url: String) async throws -> PRInfo {
        let down = prDown
        record("pr", [url] + (down.map { ["failed: \($0)"] } ?? []))
        if let down { throw FakeError(message: down) }
        return locked { _byURL[url] ?? _info }
    }
    func checks(_ url: String, requiredOnly: Bool) async throws -> [PRCheck] {
        record("checks", [url, requiredOnly ? "required" : "all"])
        return requiredOnly ? requiredChecks : allChecks
    }
    func merge(_ url: String, head: String, method: MergeMethod) async throws { record("merge", [url, head, method.rawValue]) }
    func reviews(_ url: String) async throws -> PRReviews { record("reviews", [url]); return reviewState }
    func rerunFailed(_ url: String) async throws -> Int { record("rerunFailed", [url]); return 0 }
}

final class FakeAccess: CallLog, AccessCheck, @unchecked Sendable {
    private var _missing: [AccessNeed] = []
    var missing: [AccessNeed] { get { locked { _missing } } set { locked { _missing = newValue } } }
    func has(_ need: AccessNeed) async -> Bool {
        switch need {
        case .aws(let n): record("has", ["aws", n])
        case .keychain(let n, let a): record("has", ["keychain", n, a])
        }
        return !missing.contains(need)
    }
}

final class FakeStateStore: CallLog, StateStore, @unchecked Sendable {
    private var _data: Data?
    var data: Data? { get { locked { _data } } set { locked { _data = newValue } } }
    func load() throws -> Data? { record("load", []); return data }
    func save(_ d: Data) throws { record("save", [String(decoding: d, as: UTF8.self)]); data = d }
}
