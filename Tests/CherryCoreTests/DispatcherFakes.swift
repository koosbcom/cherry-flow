import Foundation
@testable import CherryCore

// Fakes of every dispatcher port. Each one records its calls with their arguments, as "name arg arg".

/// A clock that moves only when a test says so. Starts at `noon`.
final class FixedClock: Clock, @unchecked Sendable {
    var now: Date
    init(_ now: Date = noon) { self.now = now }
    convenience init(minutesAgo: Double) { self.init(ago(minutesAgo)) }
    func advance(_ minutes: Double) { now = now.addingTimeInterval(minutes * 60) }
}

struct FakeError: Error, Equatable { var message: String }

final class FakeT3: T3Threads, @unchecked Sendable {
    var calls: [String] = []
    var statuses: [String: T3Status] = [:]
    var replies: [String: String] = [:]
    var selections: [String: T3Pick] = [:]
    var limitList: [T3Limit] = []
    var limitsBroken = false
    var pendingList: [String: [T3Pending]] = [:]
    var projectList: [T3Project] = []
    var health: T3Health = .ok("0.0.0-test")
    /// How many of the next calls fail.
    var failSend = 0, failSwitch = 0
    /// The switch happens, but the call still reports a failure.
    var lostSwitch = 0
    private var started = 0

    func start(_ s: T3Start) async throws -> String {
        started += 1
        let id = "T\(started)"
        calls.append("start \(s.project) \(s.title) \(s.pick.provider) \(s.pick.model)")
        statuses[id] = .working; selections[id] = s.pick
        return id
    }
    func send(_ thread: String, _ prompt: String) async throws {
        if failSend > 0 { failSend -= 1; throw FakeError(message: "rpc timeout") }
        calls.append("send \(thread) \(prompt)")
        statuses[thread] = .working
    }
    func status(_ thread: String) async throws -> T3Status { calls.append("status \(thread)"); return statuses[thread] ?? .working }
    func read(_ thread: String) async throws -> String { calls.append("read \(thread)"); return replies[thread] ?? "" }
    func pending(_ thread: String) async throws -> [T3Pending] { calls.append("pending \(thread)"); return pendingList[thread] ?? [] }
    func answer(_ thread: String, request: String, text: String) async throws { calls.append("answer \(thread) \(request) \(text)") }
    func stop(_ thread: String) async throws { calls.append("stop \(thread)") }
    func settle(_ thread: String) async throws { calls.append("settle \(thread)") }
    func limits() async throws -> [T3Limit] {
        calls.append("limits")
        if limitsBroken { throw FakeError(message: "unknown command") }
        return limitList
    }
    func switchModel(_ thread: String, to pick: T3Pick) async throws {
        if failSwitch > 0 { failSwitch -= 1; throw FakeError(message: "rpc timeout") }
        calls.append("switchModel \(thread) \(pick.provider) \(pick.model)")
        selections[thread] = pick
        if lostSwitch > 0 { lostSwitch -= 1; throw FakeError(message: "rpc timeout") }
    }
    func models(_ thread: String) async throws -> T3Pick {
        calls.append("models \(thread)")
        guard let s = selections[thread] else { throw FakeError(message: "no thread \(thread)") }
        return s
    }
    func projects() async throws -> [T3Project] { calls.append("projects"); return projectList }
    func selfTest() async -> T3Health { calls.append("selfTest"); return health }

    /// The thread stopped because its provider ran out; `minutes` until the reset, nil when T3 does not know it.
    func out(_ thread: String, _ minutes: Double?, at now: Date, error: String = "You've hit your usage limit") {
        statuses[thread] = .failed(error)
        limitList.removeAll { $0.thread == thread }
        limitList.append(T3Limit(thread: thread, resetAt: minutes.map { now.addingTimeInterval($0 * 60) }))
    }
}

final class FakeBoard: DispatcherBoard, @unchecked Sendable {
    var calls: [String] = []
    var cards: [BoardCard] = []
    var notes: [String: [CardComment]] = [:]
    let clock: FixedClock
    init(clock: FixedClock = FixedClock(), cards: [BoardCard] = []) { self.clock = clock; self.cards = cards }

    func openCards() async throws -> [BoardCard] { calls.append("openCards"); return cards }
    func card(_ id: String) async throws -> BoardCard? { calls.append("card \(id)"); return cards.first { $0.id == id } }
    func move(_ id: String, to list: ListKind) async throws {
        calls.append("move \(id) \(list.rawValue)")
        if let i = cards.firstIndex(where: { $0.id == id }) { cards[i].list = list }
    }
    func setDesc(_ id: String, _ desc: String) async throws {
        calls.append("setDesc \(id)")
        if let i = cards.firstIndex(where: { $0.id == id }) { cards[i].desc = desc }
    }
    func comment(_ id: String, _ text: String) async throws {
        calls.append("comment \(id) \(text)")
        notes[id, default: []].append(CardComment(date: clock.now, text: text))
    }
    func comments(_ id: String) async throws -> [CardComment] { calls.append("comments \(id)"); return notes[id] ?? [] }
    func createCard(title: String, desc: String, list: ListKind) async throws -> BoardCard? {
        let c = BoardCard(id: "CF-\(900 + cards.count)", list: list, title: title, desc: desc)
        calls.append("createCard \(title) \(list.rawValue)")
        cards.append(c)
        return c
    }
    func label(_ id: String, _ label: String) async throws { calls.append("label \(id) \(label)") }
}

final class FakeGitHub: GitHubPRs, @unchecked Sendable {
    var calls: [String] = []
    var info = PRInfo(headSha: "aaaaaaa111", additions: 10, deletions: 2, changedFiles: 1, files: [PRFile(path: "src/x.ts")])
    var checkList = [PRCheck(bucket: "pass")]
    var reviewList: [String: String] = [:]
    func pr(_ url: String) async throws -> PRInfo { calls.append("pr \(url)"); return info }
    func checks(_ url: String) async throws -> [PRCheck] { calls.append("checks \(url)"); return checkList }
    func merge(_ url: String, head: String) async throws { calls.append("merge \(url) \(head)") }
    func reviews(_ url: String) async throws -> [String: String] { calls.append("reviews \(url)"); return reviewList }
    func rerunFailed(_ url: String) async throws -> Int { calls.append("rerunFailed \(url)"); return 0 }
}

final class FakeAccess: AccessCheck, @unchecked Sendable {
    var calls: [AccessNeed] = []
    var missing: [AccessNeed] = []
    func has(_ need: AccessNeed) async -> Bool { calls.append(need); return !missing.contains(need) }
}

final class FakeStateStore: StateStore, @unchecked Sendable {
    var calls: [String] = []
    var data: Data?
    func load() throws -> Data? { calls.append("load"); return data }
    func save(_ d: Data) throws { calls.append("save \(d.count)"); data = d }
}
