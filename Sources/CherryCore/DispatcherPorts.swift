import Foundation

// The ports the Swift dispatcher drives: T3 threads, the cards board, GitHub PRs, access checks, the clock and its saved state.
// Each one is a protocol so the engine runs against fakes in tests and against T3, the cards database and gh when it ships.

/// Whether the Swift dispatcher acts: not at all, beside the Node one without writing (shadow), or for real.
public enum DispatcherMode: String, Codable, CaseIterable, Sendable {
    case off, shadow, live
}

/// A provider, model and effort T3 can run a thread on ("claudeAgent", "codex", "antigravity").
public struct T3Pick: Equatable, Hashable, Codable, Sendable {
    public var provider: String
    public var model: String
    public var effort: String?
    public init(provider: String, model: String, effort: String? = nil) {
        self.provider = provider; self.model = model; self.effort = effort
    }
}

/// What a new thread needs: where it runs, what it is called and its first message.
public struct T3Start: Equatable, Sendable {
    public var project: String
    public var title: String
    public var prompt: String
    public var pick: T3Pick
    public init(project: String, title: String, prompt: String, pick: T3Pick) {
        self.project = project; self.title = title; self.prompt = prompt; self.pick = pick
    }
}

/// Where a thread stands. `finished(at:)` carries the time of its last reply.
public enum T3Status: Equatable, Sendable {
    case working
    case finished(at: Date)
    /// It asks something (a question or an approval) and waits for an answer.
    case waiting
    case failed(String)
    /// T3 itself says the provider ran out of usage.
    case limit
}

/// An open request of a thread: a question it asks or an approval it needs.
public struct T3Pending: Equatable, Sendable {
    public var id: String
    public var thread: String
    public var text: String
    public init(id: String, thread: String, text: String) { self.id = id; self.thread = thread; self.text = text }
}

/// A thread T3 lists as stopped by a usage limit, with the reset time when T3 knows it.
public struct T3Limit: Equatable, Sendable {
    public var thread: String
    public var resetAt: Date?
    public init(thread: String, resetAt: Date?) { self.thread = thread; self.resetAt = resetAt }
}

/// A T3 project: the folder its threads work in.
public struct T3Project: Equatable, Sendable {
    public var id: String
    public var title: String
    public var path: String
    public init(id: String, title: String, path: String) { self.id = id; self.title = title; self.path = path }
}

/// Whether T3 answers, and with a version the dispatcher can use.
public enum T3Health: Equatable, Sendable {
    case ok(String)
    case unsupported(String)
    case unreachable(String)
}

public protocol T3Threads: Sendable {
    /// Starts a thread and returns its id.
    func start(_ start: T3Start) async throws -> String
    func send(_ thread: String, _ prompt: String) async throws
    func status(_ thread: String) async throws -> T3Status
    /// The thread's last reply.
    func read(_ thread: String) async throws -> String
    func pending(_ thread: String) async throws -> [T3Pending]
    func answer(_ thread: String, request: String, text: String) async throws
    func stop(_ thread: String) async throws
    /// Ends a thread's work for good: nothing queued, nothing running.
    func settle(_ thread: String) async throws
    func limits() async throws -> [T3Limit]
    func switchModel(_ thread: String, to pick: T3Pick) async throws
    /// The provider and model a thread runs on now.
    func models(_ thread: String) async throws -> T3Pick
    func projects() async throws -> [T3Project]
    func selfTest() async -> T3Health
}

/// A card as the dispatcher sees it. `id` is `CF-<n>`; `shortId` is the 8-character id of a card that came from Trello.
public struct BoardCard: Equatable, Sendable {
    public var id: String
    public var shortId: String?
    public var list: ListKind
    public var title: String
    public var desc: String
    public var labels: [String]
    public init(id: String, shortId: String? = nil, list: ListKind, title: String, desc: String = "", labels: [String] = []) {
        self.id = id; self.shortId = shortId; self.list = list; self.title = title; self.desc = desc; self.labels = labels
    }
}

public struct CardComment: Equatable, Sendable {
    public var date: Date
    public var text: String
    public init(date: Date, text: String) { self.date = date; self.text = text }
}

public protocol DispatcherBoard: Sendable {
    /// Every card that is not archived.
    func openCards() async throws -> [BoardCard]
    func card(_ id: String) async throws -> BoardCard?
    func move(_ id: String, to list: ListKind) async throws
    func setDesc(_ id: String, _ desc: String) async throws
    func comment(_ id: String, _ text: String) async throws
    func comments(_ id: String) async throws -> [CardComment]
    func createCard(title: String, desc: String, list: ListKind) async throws -> BoardCard?
    func label(_ id: String, _ label: String) async throws
}

/// One file of a PR. The counts are nil when GitHub did not give them.
public struct PRFile: Equatable, Sendable {
    public var path: String
    public var additions: Int?
    public var deletions: Int?
    public init(path: String, additions: Int? = nil, deletions: Int? = nil) { self.path = path; self.additions = additions; self.deletions = deletions }
}

public struct PRInfo: Equatable, Sendable {
    public var state: String
    public var baseRef: String
    public var headSha: String
    public var additions: Int
    public var deletions: Int
    public var changedFiles: Int
    public var files: [PRFile]
    public init(state: String = "OPEN", baseRef: String = "main", headSha: String = "", additions: Int = 0, deletions: Int = 0, changedFiles: Int = 0, files: [PRFile] = []) {
        self.state = state; self.baseRef = baseRef; self.headSha = headSha
        self.additions = additions; self.deletions = deletions; self.changedFiles = changedFiles; self.files = files
    }
}

/// A check as `gh pr checks --json name,bucket` gives it: bucket is pass, fail, pending, skipping or cancel.
public struct PRCheck: Equatable, Sendable {
    public var name: String
    public var bucket: String
    public init(name: String = "ci", bucket: String) { self.name = name; self.bucket = bucket }
}

public protocol GitHubPRs: Sendable {
    func pr(_ url: String) async throws -> PRInfo
    func checks(_ url: String) async throws -> [PRCheck]
    /// Merges the PR at this head commit, so a newer push is never merged unseen.
    func merge(_ url: String, head: String) async throws
    /// Review state per reviewer login.
    func reviews(_ url: String) async throws -> [String: String]
    /// Reruns the failed checks and returns how many it reran.
    func rerunFailed(_ url: String) async throws -> Int
}

/// Something a card needs to reach before it starts. Names only, never values.
public enum AccessNeed: Equatable, Sendable {
    case aws(String)
    case keychain(String, account: String?)
}

public protocol AccessCheck: Sendable {
    func has(_ need: AccessNeed) async -> Bool
}

public protocol Clock: Sendable {
    var now: Date { get }
}

public struct SystemClock: Clock {
    public init() {}
    public var now: Date { Date() }
}

/// Where the dispatcher keeps its state between ticks.
public protocol StateStore: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
}
