import Foundation

// CF-383: what `cherry-agent serve` runs beside its socket. Each tick reads dispatcher.json again (the D4 checks: a rejected file
// keeps the config before it), builds the ports for its mode and runs one DispatcherEngine tick. The engine is the same in every
// mode; in shadow its outside writes go to recorders that log them, and its state goes to a file of its own, so the cards
// database is only read while the Node dispatcher still owns it. Events go to events.jsonl (live) or shadow-events.jsonl
// (shadow) in the agent's data folder, one masked JSON line each, with the keys Node's events.jsonl uses.

extension DispatcherConfig {
    /// Node's config.json ships `pollSeconds: 30`; a dispatcher.json without one waits as long.
    public static let defaultPollSeconds = 30
    /// The wait between ticks, in seconds: at least one.
    public var pollInterval: Int { max(1, pollSeconds ?? Self.defaultPollSeconds) }
}

/// Full paths of the tools the real GitHub and access ports run. Nil: not installed.
public struct DispatcherTools: Equatable, Sendable {
    public var gh: String?
    public var aws: String?
    public var security: String?
    public init(gh: String?, aws: String?, security: String? = "/usr/bin/security") { self.gh = gh; self.aws = aws; self.security = security }
    /// gh and aws from the folders ToolPaths looks in; security from the system.
    public init(_ tools: ToolPaths) {
        self.init(gh: tools.gh, aws: ToolPaths.locate("aws", in: tools.roots), security: "/usr/bin/security")
    }
}

/// Appends events to one file, one JSON line each, with every secret masked. The file is made on the first event.
public final class DispatcherEventFile: @unchecked Sendable {
    public let url: URL
    let secrets: [String]
    private let lock = NSLock()
    public init(url: URL, secrets: [String]) { self.url = url; self.secrets = secrets.filter { !$0.isEmpty } }

    public func append(_ event: DispatcherEvent) {
        var line = event.jsonLine
        if !secrets.isEmpty { line = SecretMasker.mask(line, secrets: secrets) }
        let data = Data((line + "\n").utf8)
        lock.withLock {
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil)
            }
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        }
    }
}

/// The shadow's own state, in a file beside its events: the cards database is never written in shadow.
public struct DispatcherFileState: StateStore {
    public let url: URL
    public init(url: URL) { self.url = url }
    public func load() throws -> Data? { FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil }
    public func save(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: Shadow recorders

/// Shadow's board: reads go to the real one, writes are logged as `{t, act, dry: true}` and never reach it.
public struct ShadowBoard: DispatcherBoard {
    let real: any DispatcherBoard
    let record: @Sendable (String) -> Void
    public init(_ real: any DispatcherBoard, record: @escaping @Sendable (String) -> Void) { self.real = real; self.record = record }
    public func openCards() async throws -> [BoardCard] { try await real.openCards() }
    public func card(_ id: String) async throws -> BoardCard? { try await real.card(id) }
    public func comments(_ id: String) async throws -> [CardComment] { try await real.comments(id) }
    public func move(_ id: String, to list: ListKind) async throws { record("move \(id) -> \(list.rawValue)") }
    public func setDesc(_ id: String, _ desc: String) async throws { record("set desc \(id)") }
    public func comment(_ id: String, _ text: String) async throws { record("comment \(id): \(text.jsSlice(120))") }
    public func createCard(title: String, desc: String, list: ListKind) async throws -> BoardCard? { record("create card \(title) in \(list.rawValue)"); return nil }
    public func label(_ id: String, _ label: String) async throws { record("label \(id) \(label)") }
}

/// Shadow's T3: every read is a real call, every start, send, answer, stop, settle and switch is only logged.
public struct ShadowT3: T3Threads {
    let real: any T3Threads
    let record: @Sendable (String) -> Void
    public init(_ real: any T3Threads, record: @escaping @Sendable (String) -> Void) { self.real = real; self.record = record }
    public func start(_ start: T3Start) async throws -> String { record("start thread \(start.title) on \(start.project)"); return "shadow" }
    public func send(_ thread: String, _ prompt: String) async throws { record("send \(thread)") }
    public func status(_ thread: String) async throws -> T3Status { try await real.status(thread) }
    public func read(_ thread: String) async throws -> String { try await real.read(thread) }
    public func pending(_ thread: String) async throws -> [T3Pending] { try await real.pending(thread) }
    public func answer(_ thread: String, request: String, text: String) async throws { record("answer \(thread) \(request)") }
    public func stop(_ thread: String) async throws { record("stop \(thread)") }
    public func stop(_ thread: String, reason: String) async throws { record("stop \(thread)") }
    public func status(thread: String) async throws -> T3ThreadStatus { try await real.status(thread: thread) }
    public func settle(_ thread: String) async throws { record("settle \(thread)") }
    public func limits() async throws -> [T3Limit] { try await real.limits() }
    public func switchModel(_ thread: String, to pick: T3Pick) async throws { record("switch \(thread) -> \(pick.provider)") }
    public func models(_ thread: String) async throws -> T3Pick { try await real.models(thread) }
    public func projects() async throws -> [T3Project] { try await real.projects() }
    public func availableModels() async throws -> [String: [String]] { try await real.availableModels() }
    public func selfTest() async -> T3Health { await real.selfTest() }
}

/// Shadow's GitHub: PRs, checks and reviews are read for real; merges and reruns are only logged.
public struct ShadowGitHub: GitHubPRs {
    let real: any GitHubPRs
    let record: @Sendable (String) -> Void
    public init(_ real: any GitHubPRs, record: @escaping @Sendable (String) -> Void) { self.real = real; self.record = record }
    public func pr(_ url: String) async throws -> PRInfo { try await real.pr(url) }
    public func checks(_ url: String, requiredOnly: Bool) async throws -> [PRCheck] { try await real.checks(url, requiredOnly: requiredOnly) }
    public func reviews(_ url: String) async throws -> PRReviews { try await real.reviews(url) }
    public func merge(_ url: String, head: String, method: MergeMethod) async throws { record("MERGE \(url) @ \(head.prefix(7))") }
    public func rerunFailed(_ url: String) async throws -> Int { record("rerun failed checks \(url)"); return 0 }
}

// MARK: The loop

public final class DispatcherLoop: @unchecked Sendable {
    public let configURL: URL
    public let dataFolder: URL
    let board: any DispatcherBoard
    let state: any StateStore
    let t3: @Sendable () throws -> any T3Threads
    let runner: CommandRunner
    let tools: DispatcherTools
    let github: (any GitHubPRs)?
    let access: (any AccessCheck)?
    let prompts: DispatcherPromptBook
    let clock: any Clock
    /// Read on each tick, so a token found after start-up (T3's) is masked too.
    let secrets: @Sendable () -> [String]
    let log: @Sendable (String) -> Void

    private let lock = NSLock()
    private var loader = DispatcherConfigLoader()
    /// The last file read, so an unchanged one is not checked and logged again every tick.
    private var lastRead: Data?

    /// `board` and `state` are the agent's own (the cards database). `t3` is called only on a tick that runs (shadow or live).
    /// `github` and `access` replace the real GHPullRequests and EnvAccessCheck (tests); nil builds them from `tools` and `runner`.
    public init(configURL: URL, dataFolder: URL, board: any DispatcherBoard, state: any StateStore, t3: @escaping @Sendable () throws -> any T3Threads,
                runner: CommandRunner, tools: DispatcherTools, github: (any GitHubPRs)? = nil, access: (any AccessCheck)? = nil,
                prompts: DispatcherPromptBook = DispatcherPromptBook(), clock: any Clock = SystemClock(), secrets: @escaping @Sendable () -> [String] = { [] },
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.configURL = configURL; self.dataFolder = dataFolder; self.board = board; self.state = state; self.t3 = t3
        self.runner = runner; self.tools = tools; self.github = github; self.access = access; self.prompts = prompts
        self.clock = clock; self.secrets = secrets; self.log = log
    }

    /// The mode of the config in use; off until a file passes the checks.
    public var mode: DispatcherMode { lock.withLock { loader.active?.mode ?? .off } }
    /// Seconds to wait after a tick, from the config in use.
    public var pollSeconds: Int { lock.withLock { loader.active?.pollInterval ?? DispatcherConfig.defaultPollSeconds } }

    /// Reads dispatcher.json again. Missing or rejected: the config before stays.
    func reload() -> DispatcherConfig? {
        guard let data = FileManager.default.contents(atPath: configURL.path) else { return lock.withLock { loader.active } }
        return lock.withLock {
            if data != lastRead {
                lastRead = data
                let before = loader.active?.mode
                if loader.reload(data, log: log), let now = loader.active?.mode, now != before { log("dispatcher mode \(now.rawValue)") }
            }
            return loader.active
        }
    }

    /// One tick in the mode dispatcher.json names. Off: nothing is built, read or written.
    public func tick() async {
        guard let config = reload(), config.mode != .off else { return }
        let now = clock
        let realT3: any T3Threads
        let made = Result { try t3() }
        let masks = secrets().filter { !$0.isEmpty }
        let file = DispatcherEventFile(url: dataFolder.appendingPathComponent(config.mode == .shadow ? "shadow-events.jsonl" : "events.jsonl"), secrets: masks)
        do { realT3 = try made.get() } catch {
            file.append(DispatcherEvent(t: now.now, error: "tick: T3: \(DispatcherEngine.message(error))")); return
        }
        let gh = github ?? GHPullRequests(gh: tools.gh, runner: runner)
        let check = access ?? EnvAccessCheck(aws: tools.aws, security: tools.security, runner: runner)
        let ports: (board: any DispatcherBoard, t3: any T3Threads, gh: any GitHubPRs, state: any StateStore)
        if config.mode == .shadow {
            let record: @Sendable (String) -> Void = { file.append(DispatcherEvent(t: now.now, act: $0, dry: true)) }
            ports = (ShadowBoard(board, record: record), ShadowT3(realT3, record: record), ShadowGitHub(gh, record: record),
                     DispatcherFileState(url: dataFolder.appendingPathComponent("shadow-state.json")))
        } else {
            ports = (board, realT3, gh, state)
        }
        do {
            var engine = try DispatcherEngine(board: ports.board, t3: ports.t3, gh: ports.gh, access: check, config: config, state: ports.state,
                                              prompts: prompts, clock: clock, log: { file.append($0) }, secrets: masks, notify: log)
            await engine.tick()
        } catch {
            file.append(DispatcherEvent(t: now.now, error: "tick: \(DispatcherEngine.message(error))"))
        }
    }

    /// Ticks for ever, `pollSeconds` apart, read again after each tick.
    public func run() async -> Never {
        while true {
            await tick()
            try? await Task.sleep(nanoseconds: UInt64(pollSeconds) * 1_000_000_000)
        }
    }
}
