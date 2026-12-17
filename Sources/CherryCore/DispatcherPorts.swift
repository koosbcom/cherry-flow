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
/// `worktree`: the base ref T3 makes the thread's git worktree from. Nil for a multi-repo project: its prompt makes its own worktree.
public struct T3Start: Equatable, Sendable {
    public var project: String
    public var title: String
    public var prompt: String
    public var pick: T3Pick
    public var worktree: String?
    public init(project: String, title: String, prompt: String, pick: T3Pick, worktree: String? = nil) {
        self.project = project; self.title = title; self.prompt = prompt; self.pick = pick; self.worktree = worktree
    }
}

/// Where a thread stands.
public enum T3Status: Equatable, Sendable {
    /// Running, or work is still queued on it.
    case working
    /// Its turn ended (T3 `idle`, `asked-you` or `plan-ready`) and nothing is queued. `at`: its last reply, nil when it never replied.
    case finished(at: Date?)
    /// It has an open request (a question or an approval) and waits for an answer (T3 `waiting`).
    case waiting
    case failed(String)
    /// T3 itself says the provider ran out of usage.
    case limit

    /// From the fields T3 reports, the way the Node dispatcher reads them.
    public init(state: String, queued: Int = 0, lastReplyAt: Date? = nil, lastError: String? = nil) {
        switch state {
        case "running": self = .working
        case "idle", "asked-you", "plan-ready": self = queued > 0 ? .working : .finished(at: lastReplyAt)
        case "waiting": self = .waiting
        case "error": self = .failed(lastError ?? "")
        default: self = .failed(lastError ?? state)
        }
    }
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

/// A thread's state as T3 shows it, for a caller that must know whether queued work is held (mark delivered, CF-373).
/// `state` is `running`, `waiting`, `plan-ready`, `error`, `asked-you` or `idle`. `queueHeld`: every queued run is held.
public struct T3ThreadStatus: Equatable, Sendable {
    public var state: String
    public var queued: Int
    public var queueHeld: Bool
    public init(state: String, queued: Int = 0, queueHeld: Bool = false) { self.state = state; self.queued = queued; self.queueHeld = queueHeld }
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
    /// Interrupts the running run with `reason` and holds the queue. Nothing running: nothing sent.
    func stop(_ thread: String, reason: String) async throws
    /// The thread's own state, queued runs and whether they are held.
    func status(thread: String) async throws -> T3ThreadStatus
    /// Ends a thread's work for good: nothing queued, nothing running.
    func settle(_ thread: String) async throws
    func limits() async throws -> [T3Limit]
    func switchModel(_ thread: String, to pick: T3Pick) async throws
    /// The provider and model a thread runs on now.
    func models(_ thread: String) async throws -> T3Pick
    func projects() async throws -> [T3Project]
    /// Every model T3 has run, by provider.
    func availableModels() async throws -> [String: [String]]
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
    public var number: Int
    public var state: String
    public var baseRef: String
    public var headSha: String
    public var isDraft: Bool
    public var additions: Int
    public var deletions: Int
    public var changedFiles: Int
    public var files: [PRFile]
    public var mergedAt: Date?
    /// The merge commit, once merged: what a stage pins.
    public var mergeCommit: String?
    public init(number: Int = 1, state: String = "OPEN", baseRef: String = "main", headSha: String = "", isDraft: Bool = false, additions: Int = 0, deletions: Int = 0,
                changedFiles: Int = 0, files: [PRFile] = [], mergedAt: Date? = nil, mergeCommit: String? = nil) {
        self.number = number; self.state = state; self.baseRef = baseRef; self.headSha = headSha; self.isDraft = isDraft
        self.additions = additions; self.deletions = deletions; self.changedFiles = changedFiles; self.files = files
        self.mergedAt = mergedAt; self.mergeCommit = mergeCommit
    }
}

/// A check as `gh pr checks --json name,bucket` gives it: bucket is pass, fail, pending, skipping or cancel.
public struct PRCheck: Equatable, Sendable {
    public var name: String
    public var bucket: String
    public init(name: String = "ci", bucket: String) { self.name = name; self.bucket = bucket }
}

public enum MergeMethod: String, Sendable { case squash, merge }

/// One review: who, APPROVED/CHANGES_REQUESTED/COMMENTED, and the commit it was given on (nil when GitHub does not say).
public struct PRReview: Equatable, Sendable {
    public var author: String
    public var state: String
    public var commit: String?
    public init(author: String, state: String, commit: String? = nil) { self.author = author; self.state = state; self.commit = commit }
}

/// What a wait on a PR reads: its reviews, head and whether it merges cleanly (MERGEABLE, CONFLICTING or UNKNOWN).
public struct PRReviews: Equatable, Sendable {
    public var state: String
    public var headSha: String
    public var mergeable: String
    public var reviews: [PRReview]
    public init(state: String = "OPEN", headSha: String = "", mergeable: String = "UNKNOWN", reviews: [PRReview] = []) {
        self.state = state; self.headSha = headSha; self.mergeable = mergeable; self.reviews = reviews
    }
}

public protocol GitHubPRs: Sendable {
    func pr(_ url: String) async throws -> PRInfo
    /// The required checks only, or every check on the PR (mergeOnGreen repos gate on all of them).
    func checks(_ url: String, requiredOnly: Bool) async throws -> [PRCheck]
    /// Merges the PR at this head commit, so a newer push is never merged unseen.
    func merge(_ url: String, head: String, method: MergeMethod) async throws
    func reviews(_ url: String) async throws -> PRReviews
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
