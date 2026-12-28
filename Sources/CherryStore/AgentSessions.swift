import Foundation
import CherryCore

public struct AgentSessionStatus: Codable, Equatable, Sendable {
    public let state: String
    public let lastError: String?
    public let lastReplyAt: String?
    public let queued: Int
    public let pendingRequests: Int
    public let settled: Bool
    public let model: String

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(state, forKey: .state)
        try values.encode(lastError, forKey: .lastError)
        try values.encodeIfPresent(lastReplyAt, forKey: .lastReplyAt)
        try values.encode(queued, forKey: .queued)
        try values.encode(pendingRequests, forKey: .pendingRequests)
        try values.encode(settled, forKey: .settled)
        try values.encode(model, forKey: .model)
    }
}

public struct AgentPendingRequest: Codable, Equatable, Sendable {
    public struct Question: Codable, Equatable, Sendable {
        public let question: String
        public let options: [String]
    }

    public struct Approval: Codable, Equatable, Sendable {
        public let prompt: String
    }

    public let requestId: String
    public let questions: [Question]
    public let approval: Approval?
    public let kind: String
}

public struct AgentSessionLimit: Codable, Equatable, Sendable {
    public let id: String
    public let provider: String
    public let resetAt: String
}

public struct AgentSessionSummary: Codable, Equatable, Sendable {
    public let id: String
    public let card: String
    public let role: String
    public let title: String
    public let provider: String
    public let status: AgentSessionStatus
}

public struct AgentSessionEvent: Codable, Equatable, Sendable {
    public let seq: Int64
    public let type: String
    public let text: String?
    public let json: String
}

public enum AgentSessionError: LocalizedError, Equatable, Sendable {
    case notFound, settled, busy, waiting, paused, requestNotFound, sameProvider, noProviderID

    public var errorDescription: String? {
        switch self {
        case .notFound: "agent session not found"
        case .settled: "agent session is settled"
        case .busy: "agent session command in progress"
        case .waiting: "agent session is waiting for an answer"
        case .paused: "agent session is paused by a usage limit"
        case .requestNotFound: "agent request not found"
        case .sameProvider: "agent session already uses this provider"
        case .noProviderID: "agent session has no provider id"
        }
    }
}

/// Owns a separate SQLite connection so driver tasks never share the router's transactions.
public actor AgentSessions {
    public typealias DriverFactory = @Sendable (AgentProvider) -> any AgentDriver
    public typealias SleepUntil = @Sendable (Date) async throws -> Void

    public static let retention: TimeInterval = 30 * 24 * 60 * 60
    private static let quotaDelays: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60, 120 * 60]
    private static let continuationPrompt = "Continue where you stopped."
    private static let saveRetryDelays: [TimeInterval] = [1, 2, 5, 15, 30, 60]

    private struct Live {
        let driver: any AgentDriver
        let generation: UUID
        let reader: Task<Void, Never>
    }

    private struct Retry {
        let generation: UUID
        let task: Task<Void, Never>
    }

    /// A driver write SQLite refused, kept in memory so the session's end is not lost.
    private enum HeldWrite {
        case event(AgentEvent, at: Date)
        case streamEnded

        var name: String {
            switch self {
            case .event(let event, let date): SessionEventPayload.driver(event, at: date, paused: false).type
            case .streamEnded: "stream end"
            }
        }
    }

    /// Writes waiting, in order, for the database to accept them again.
    private struct Backlog {
        let token = UUID()
        var writes: [HeldWrite]
        var attempt = 0
        var lastError: (any Error)?
        var task: Task<Void, Never>?
    }

    private let storage: SessionStorage
    private let factory: DriverFactory
    private let now: @Sendable () -> Date
    private let sleepUntil: SleepUntil
    private let log: @Sendable (String) -> Void
    private var live: [String: Live] = [:]
    /// Deliveries the provider accepted whose acceptance the database could not record (CF-645).
    private var accepted: [String: Set<String>] = [:]
    private var retries: [String: Retry] = [:]
    private var busy: Set<String> = []
    private var backlogs: [String: Backlog] = [:]
    private var quota = QuotaRouter()

    public var depletedUntil: [String: Date] { quota.depletedUntil }

    public init(
        databasePath: String, driver: @escaping DriverFactory = agentDriver(for:),
        now: @escaping @Sendable () -> Date = Date.init, sleepUntil: SleepUntil? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) throws {
        storage = try SessionStorage(path: databasePath)
        factory = driver
        self.now = now
        self.sleepUntil = sleepUntil ?? Self.waitUntil
        self.log = log
    }

    deinit {
        for entry in live.values { entry.reader.cancel() }
        for retry in retries.values { retry.task.cancel() }
        for backlog in backlogs.values { backlog.task?.cancel() }
    }

    private static func waitUntil(_ deadline: Date) async throws {
        while deadline.timeIntervalSinceNow > 0 {
            try await Task.sleep(for: .seconds(max(0, min(60, deadline.timeIntervalSinceNow))))
        }
    }

    @discardableResult
    public func start(
        card: String, role: String, title: String, provider: AgentProvider, model: String, effort: Effort,
        cwd: URL, access: AgentAccess, prompt: String
    ) async throws -> String {
        let id = "cf-\(UUID().uuidString.lowercased())"
        let config = SessionConfig(id: id, card: card, role: role, title: title, cwd: cwd, access: access)
        let row = SessionRow(config: config, provider: provider, model: model, effort: effort)
        try storage.insert(row, prompt: prompt, now: now())
        try beginCommand(id)
        defer { busy.remove(id) }
        _ = try await connect(row, prompt: prompt)
        return id
    }

    /// A `delivery` ID makes the message idempotent (CF-645). The user event saved before delivery holds the ID marked
    /// pending, and only a provider that accepted the message clears the mark. A session that has an accepted user event
    /// with the ID returns without sending anything. A refused send needs no write to stay retryable: its event keeps the
    /// pending mark, so the same ID is sent again even when the database failed during the refusal, or after a restart.
    public func send(_ id: String, text: String, cwd: URL? = nil, delivery: String? = nil) async throws {
        guard let delivery else { return try await send(id, text: text, cwd: cwd, saving: nil) }
        if accepted[id]?.contains(delivery) == true { return }
        if try storage.hasDelivery(id, delivery) { return }
        try await send(id, text: text, cwd: cwd, saving: delivery)
        do { try storage.acceptDelivery(id, delivery) } catch {
            // The provider has the message: this process remembers that even if the database could not record it.
            accepted[id, default: []].insert(delivery)
            log("agent session \(id): delivery \(delivery) was accepted but could not be recorded: \(error)")
        }
    }

    private func send(_ id: String, text: String, cwd: URL?, saving delivery: String?) async throws {
        let moved = try cwd.map { $0.path != (try storage.read(id)).config.cwd.path } ?? false
        // On the same connection the message must not jump ahead of, or replace, what the agent already said.
        // This is the last save attempt before the message is routed, so a held question is seen below.
        if !moved, live[id] != nil { try requireSaved(id) } else { flushBacklog(id) }
        // No screen shows a helper's own question, so the app's next message is the only answer it can get.
        let open = try storage.read(id)
        if open.config.access == .readOnly, live[id] != nil, cwd == nil, let asked = open.pending.first {
            return try await reply(id, requestId: asked.requestId, text: text, event: .user(text, pendingDelivery: delivery))
        }
        try beginCommand(id)
        defer { busy.remove(id) }
        var row = try storage.read(id)
        try row.requireOpen()
        guard row.resetsAt == nil else { throw AgentSessionError.paused }
        // After a restart the driver no longer holds a helper's question, so the message goes in as a new turn.
        if row.config.access == .readOnly, live[id] == nil { row.pending = [] }
        guard row.pending.isEmpty else { throw AgentSessionError.waiting }
        if let cwd, moved {
            guard row.state != .running else { throw AgentSessionError.busy }
            row.config.cwd = cwd
        }
        row.run()
        try save(row, event: .user(text, pendingDelivery: delivery))
        if moved { await disconnect(id) }
        if live[id] == nil, row.providerID == nil {
            _ = try await connect(row, prompt: text)
        } else {
            try await deliver(id) {
                try prepareHelperDirectory(row)
                let driver = try await connected(row)
                try await driver.send(text)
            }
        }
    }

    public func answer(_ id: String, requestId: String, text: String) async throws {
        try await reply(id, requestId: requestId, text: text, event: .answer(requestId: requestId, text: text))
    }

    private func reply(_ id: String, requestId: String, text: String, event: SessionEventPayload) async throws {
        try beginCommand(id)
        defer { busy.remove(id) }
        if live[id] != nil { try requireSaved(id) } else { flushBacklog(id) }
        var row = try storage.read(id)
        try row.requireOpen()
        guard row.resetsAt == nil else { throw AgentSessionError.paused }
        guard let request = row.pending.first(where: { $0.requestId == requestId }) else { throw AgentSessionError.requestNotFound }
        guard live[id] != nil || row.providerID != nil else { throw AgentSessionError.noProviderID }
        let keepsConnection = live[id] != nil
        let driver = try await connected(row)
        if keepsConnection { try requireSaved(id) }
        row = try storage.read(id)
        guard row.resetsAt == nil else { throw AgentSessionError.paused }
        // Writes saved just now may have closed the question.
        guard row.pending.contains(where: { $0.requestId == requestId }) else { throw AgentSessionError.requestNotFound }
        row.pending.removeAll { $0.requestId == requestId }
        row.state = row.pending.isEmpty ? .running : .waiting
        row.lastError = nil
        try save(row, event: event)
        do {
            try await driver.answer(requestId: requestId, text: text)
        } catch {
            // The connection stays, so writes it held while the answer was sent stay queued too.
            flushBacklog(id)
            var current = try storage.read(id)
            if current.resetsAt == nil, current.state == .running || current.state == .waiting {
                current.state = .waiting
                current.lastError = "agent answer failed"
                if !current.pending.contains(where: { $0.requestId == requestId }) { current.pending.append(request) }
                try storage.write(current, now: now())
            }
            throw error
        }
    }

    public func stop(_ id: String) async throws {
        try await end(id, settle: false)
    }

    public func settle(_ id: String) async throws {
        try await end(id, settle: true)
    }

    private func end(_ id: String, settle: Bool) async throws {
        try beginCommand(id)
        defer { busy.remove(id) }
        flushBacklog(id)
        var row = try storage.read(id)
        guard row.settledAt == nil else { return }
        let date = now()
        row.state = .idle
        row.lastError = nil
        row.pending = []
        row.resetsAt = nil
        row.quotaAttempt = 0
        if settle { row.settledAt = date }
        try save(row, now: date)
        await disconnect(id)
        removeHelperDirectory(row)
    }

    public func switchProvider(_ id: String, provider: AgentProvider, model: String, effort: Effort) async throws {
        try beginCommand(id)
        defer { busy.remove(id) }
        flushBacklog(id)
        var row = try storage.read(id)
        try row.requireOpen()
        guard row.provider != provider else { throw AgentSessionError.sameProvider }
        let prompt = try handoff(id)
        row.provider = provider
        row.model = model
        row.effort = effort
        row.providerID = nil
        row.pending = []
        row.quotaAttempt = 0
        row.run()
        try save(row)
        await disconnect(id)
        _ = try await connect(row, prompt: prompt)
    }

    func injectWriteFault(_ fault: (@Sendable () throws -> Void)?) {
        storage.fault = fault
    }

    public func status(_ id: String) throws -> AgentSessionStatus {
        let row = try storage.read(id)
        return row.status(lastReplyAt: row.state == .idle ? try storage.lastReplyAt(id) : nil)
    }
    public func pending(_ id: String) throws -> [AgentPendingRequest] { try storage.read(id).pending }

    public func events(_ id: String, since: Int64) throws -> [AgentSessionEvent] {
        _ = try storage.read(id)
        return try storage.events(id, since: since)
    }

    public func last(_ id: String, assistantOnly: Bool = false, currentTurn: Bool = false) throws -> AgentSessionEvent? {
        _ = try storage.read(id)
        return try storage.last(id, assistantOnly: assistantOnly, currentTurn: currentTurn)
    }

    func modelSelection(_ id: String) throws -> [String: String] {
        let row = try storage.read(id)
        let provider = row.provider.rawValue
        return ["instanceId": provider, "provider": provider, "model": row.model]
    }

    public func limits() throws -> [AgentSessionLimit] {
        try storage.paused().compactMap { row in
            row.resetsAt.map { AgentSessionLimit(id: row.config.id, provider: row.provider.rawValue, resetAt: sessionISO($0)) }
        }
    }

    public func sessions(card: String) throws -> [AgentSessionSummary] {
        try storage.sessions(card: card).map { row in
            let config = row.config
            return AgentSessionSummary(id: config.id, card: config.card, role: config.role, title: config.title,
                                       provider: row.provider.rawValue, status: row.status())
        }
    }

    func activity() throws -> [NativeSessionActivity] {
        try storage.activity()
    }

    public func cleanUp() throws {
        try storage.prune(settledBy: now() - Self.retention)
    }

    /// Restores quota timers and sets the sessions that were running when the process exited to work again.
    public func recover() async throws {
        for row in try storage.paused() {
            guard let reset = row.resetsAt else { continue }
            quota.markDepleted(row.provider.rawValue, until: reset)
            if retries[row.config.id] == nil { scheduleRetry(row.config.id, at: reset) }
        }
        let ids = try storage.running().map(\.config.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await self.recoverRunning(id) } }
        }
    }

    private func recoverRunning(_ id: String) async {
        guard live[id] == nil, !busy.contains(id) else { return }
        do {
            let row = try storage.read(id)
            guard row.state == .running else { return }
            try beginCommand(id)
            defer { busy.remove(id) }
            if row.providerID != nil {
                // The turn died with the old process. Reopening the conversation alone would leave it "running" with nobody at work.
                try await continueWork(row)
            } else {
                try fail(id, message: "agent restarted")
            }
        } catch {
            log("agent session recovery failed")
        }
    }

    private func beginCommand(_ id: String) throws {
        guard busy.insert(id).inserted else { throw AgentSessionError.busy }
    }

    private func handoff(_ id: String) throws -> String {
        let messages = try storage.recentMessages(id).map { event in
            let speaker = ["user", "answer"].contains(event.type) ? "User" : "Agent"
            return "\(speaker): \(event.text?.suffix(2_000) ?? "")"
        }
        return (["Continue the work using this conversation history:"] + messages).joined(separator: "\n")
    }

    private func connected(_ row: SessionRow) async throws -> any AgentDriver {
        if let current = live[row.config.id] { return current.driver }
        return try await connect(row)
    }

    private func connect(_ row: SessionRow, prompt: String? = nil) async throws -> any AgentDriver {
        let id = row.config.id
        let driver = factory(row.provider)
        let stream: AsyncStream<AgentEvent>
        do {
            let config = row.config
            try prepareHelperDirectory(row)
            if let prompt {
                stream = try await driver.start(prompt: prompt, cwd: config.cwd, model: row.model, effort: row.effort, access: config.access)
            } else if let providerID = row.providerID {
                stream = try await driver.resume(sessionID: providerID, cwd: config.cwd, model: row.model, effort: row.effort, access: config.access)
            } else {
                throw AgentSessionError.noProviderID
            }
        } catch {
            await driver.interrupt()
            if row.state != .waiting { try fail(id, message: "agent connection failed") }
            throw error
        }
        let generation = UUID()
        let reader = Task { [weak self] in
            for await event in stream {
                await self?.receive(event, for: id, generation: generation)
            }
            await self?.streamEnded(id, generation: generation)
        }
        live[id] = Live(driver: driver, generation: generation, reader: reader)
        // Writes held from an earlier connection describe a turn this one replaced.
        dropBacklog(id)
        return driver
    }

    private func deliver(_ id: String, _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
        } catch {
            // The connection stays, so writes it held while the message was sent stay queued and keep their order.
            flushBacklog(id)
            let row = try storage.read(id)
            if row.resetsAt == nil, row.state == .running { try markFailed(id, message: "agent send failed", superseding: false) }
            throw error
        }
    }

    private func disconnect(_ id: String) async {
        retries.removeValue(forKey: id)?.task.cancel()
        dropBacklog(id)
        if let current = live.removeValue(forKey: id) {
            // A driver closes once nobody reads its events, and a closed driver has no turn left to interrupt.
            await current.driver.interrupt()
            current.reader.cancel()
        }
    }

    // A turn can restart after its previous one released the temporary directory.
    private func prepareHelperDirectory(_ row: SessionRow) throws {
        let cwd = row.config.cwd
        guard row.config.access == .readOnly, HelperSessionDirectory.owns(cwd) else { return }
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func removeHelperDirectory(_ row: SessionRow) {
        let cwd = row.config.cwd
        guard row.config.access == .readOnly, HelperSessionDirectory.owns(cwd) else { return }
        do { try FileManager.default.removeItem(at: cwd) }
        catch CocoaError.fileNoSuchFile { }
        catch { log("temporary helper directory could not be removed") }
    }

    private func fail(_ id: String, message: String) throws {
        try markFailed(id, message: message, superseding: true)
    }

    private func markFailed(_ id: String, message: String, superseding: Bool) throws {
        var row = try storage.read(id)
        row.state = .error
        row.lastError = message
        row.pending = []
        if superseding { try save(row) } else { try storage.write(row, now: now()) }
        removeHelperDirectory(row)
    }

    /// A command's own write wins over driver writes still held from before it.
    private func save(_ row: SessionRow, event: SessionEventPayload? = nil, now date: Date? = nil) throws {
        try storage.write(row, event: event, now: date ?? now())
        dropBacklog(row.config.id)
    }

    private func receive(_ event: AgentEvent, for id: String, generation: UUID) {
        guard live[id]?.generation == generation else { return }
        hold(.event(event, at: now()), for: id)
    }

    private func streamEnded(_ id: String, generation: UUID) {
        guard live[id]?.generation == generation else { return }
        live[id] = nil
        hold(.streamEnded, for: id)
    }

    /// Writes now, or keeps the write in memory behind earlier ones SQLite refused, so none is lost or reordered.
    private func hold(_ write: HeldWrite, for id: String) {
        if let backlog = backlogs[id] {
            backlogs[id]?.writes.append(write)
            log("agent session \(id) holds \(write.name) behind \(backlog.writes.count) unsaved writes")
            return
        }
        do {
            try apply(write, for: id)
        } catch {
            backlogs[id] = Backlog(writes: [write])
            scheduleFlush(id)
            log("agent session \(id) could not save \(write.name), retrying: \(Self.describe(error))")
        }
    }

    private func apply(_ write: HeldWrite, for id: String) throws {
        switch write {
        case .event(let event, let date):
            var row = try storage.read(id)
            let wasActive = row.state == .running || row.state == .waiting
            let paused = row.resetsAt != nil
            let reset = row.apply(event, now: date, delays: Self.quotaDelays)
            try storage.write(row, event: .driver(event, at: date, paused: paused), now: date)
            if wasActive, row.state == .idle || row.state == .error { removeHelperDirectory(row) }
            if let reset, !paused {
                quota.markDepleted(row.provider.rawValue, until: reset)
                scheduleRetry(id, at: reset)
            }
        case .streamEnded:
            let row = try storage.read(id)
            if row.state == .running { try markFailed(id, message: "agent event stream ended", superseding: false) }
        }
    }

    /// Saves the held writes in order and stops at the first one SQLite still refuses.
    @discardableResult
    private func flushBacklog(_ id: String) -> Bool {
        guard var backlog = backlogs[id] else { return true }
        let count = backlog.writes.count
        while let write = backlog.writes.first {
            do {
                try apply(write, for: id)
            } catch {
                backlog.attempt += 1
                backlog.lastError = error
                backlogs[id] = backlog
                return false
            }
            backlog.writes.removeFirst()
        }
        backlog.task?.cancel()
        backlogs[id] = nil
        log("agent session \(id) saved \(count) held writes after \(backlog.attempt + 1) attempts")
        return true
    }

    private func requireSaved(_ id: String) throws {
        guard flushBacklog(id) else { throw backlogs[id]?.lastError ?? StoreError.sqlite("held agent session writes not saved") }
    }

    private func scheduleFlush(_ id: String) {
        guard let backlog = backlogs[id] else { return }
        let token = backlog.token
        let deadline = now() + Self.saveRetryDelays[min(backlog.attempt, Self.saveRetryDelays.count - 1)]
        backlogs[id]?.task = Task { [weak self, sleepUntil] in
            do { try await sleepUntil(deadline) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.retryBacklog(id, token: token)
        }
    }

    private func retryBacklog(_ id: String, token: UUID) {
        guard backlogs[id]?.token == token else { return }
        if !flushBacklog(id) { scheduleFlush(id) }
    }

    private func dropBacklog(_ id: String) {
        guard let backlog = backlogs.removeValue(forKey: id) else { return }
        backlog.task?.cancel()
        log("agent session \(id) dropped \(backlog.writes.count) held writes replaced by a later command or connection")
    }

    private static func describe(_ error: any Error) -> String {
        (error as? StoreError)?.message ?? String(describing: error)
    }

    private func scheduleRetry(_ id: String, at deadline: Date) {
        retries[id]?.task.cancel()
        let generation = UUID()
        let task = Task { [weak self, sleepUntil] in
            do {
                try await sleepUntil(deadline)
                try Task.checkCancellation()
                await self?.retryQuota(id, generation: generation)
            } catch is CancellationError {
            } catch {
                self?.log("agent quota timer failed")
            }
        }
        retries[id] = Retry(generation: generation, task: task)
    }

    private func retryQuota(_ id: String, generation: UUID) async {
        guard retries[id]?.generation == generation else { return }
        retries[id] = nil
        do {
            let row = try storage.read(id)
            guard let reset = row.resetsAt, row.settledAt == nil else { return }
            if busy.contains(id) || now() < reset {
                scheduleRetry(id, at: max(reset, now() + 1))
                return
            }
            try beginCommand(id)
            defer { busy.remove(id) }
            try await continueWork(row)
        } catch {
            log("agent quota resume failed")
        }
    }

    private func continueWork(_ paused: SessionRow) async throws {
        let id = paused.config.id
        // Held writes may carry the provider id, so the row is read again even when only some of them were saved.
        flushBacklog(id)
        var row = try storage.read(id)
        let prompt = try row.providerID == nil ? "\(Self.continuationPrompt)\n\n\(handoff(id))" : nil
        row.run()
        try save(row, event: .user(Self.continuationPrompt))
        await disconnect(id)
        let driver = try await connect(row, prompt: prompt)
        if prompt == nil { try await deliver(id) { try await driver.send(Self.continuationPrompt) } }
    }
}

private func sessionISO(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

private enum SessionState: String {
    case running, idle, waiting, error
}

private struct SessionConfig {
    let id: String
    let card: String
    let role: String
    let title: String
    var cwd: URL
    let access: AgentAccess
}

private struct SessionRow {
    var config: SessionConfig
    var provider: AgentProvider
    var model: String
    var effort: Effort
    var providerID: String?
    var state: SessionState = .running
    var lastError: String?
    var resetsAt: Date?
    var quotaAttempt = 0
    var pending: [AgentPendingRequest] = []
    var settledAt: Date?

    func status(lastReplyAt: String? = nil) -> AgentSessionStatus {
        AgentSessionStatus(state: state.rawValue, lastError: lastError, lastReplyAt: lastReplyAt, queued: 0,
                           pendingRequests: pending.count, settled: settledAt != nil, model: model)
    }

    func requireOpen() throws {
        guard settledAt == nil else { throw AgentSessionError.settled }
    }

    mutating func run() {
        state = .running
        lastError = nil
        resetsAt = nil
    }

    mutating func apply(_ event: AgentEvent, now: Date, delays: [TimeInterval]) -> Date? {
        if case .sessionID(let id) = event, !id.isEmpty { providerID = id }
        // Drivers may emit a turn-end or error after reporting a quota limit.
        guard resetsAt == nil else { return nil }
        switch event {
        case .question(let id, let text, let options):
            let question = AgentPendingRequest.Question(question: text, options: options)
            pending.removeAll { $0.requestId == id }
            pending.append(AgentPendingRequest(requestId: id, questions: [question], approval: nil, kind: "question"))
            state = .waiting
            lastError = nil
        case .turnEnded(let isError, _):
            if isError {
                state = .error
                lastError = "agent turn failed"
                pending = []
            } else {
                state = pending.isEmpty ? .idle : .waiting
                lastError = nil
                quotaAttempt = 0
            }
        case .quota(let reset):
            let deadline = reset ?? now + delays[quotaAttempt]
            quotaAttempt = reset == nil ? min(quotaAttempt + 1, delays.count - 1) : 0
            state = .error
            lastError = "usage limit reached, resumes at \(sessionISO(deadline))"
            resetsAt = deadline
            pending = []
            return deadline
        case .error:
            state = .error
            lastError = "agent driver failed"
            pending = []
        case .sessionID, .text, .tool:
            break
        }
        return nil
    }
}

private struct SessionEventPayload: Encodable {
    let type: String
    var text: String?
    var sessionId: String?
    var requestId: String?
    var options: [String]?
    var name: String?
    var isError: Bool?
    var resetsAt: String?
    var completedAt: String?
    var delivery: String?
    /// True until the provider accepts the message; a user event still pending does not count as delivered.
    var deliveryPending: Bool?

    static func user(_ text: String, pendingDelivery delivery: String? = nil) -> Self {
        Self(type: "user", text: text, delivery: delivery, deliveryPending: delivery == nil ? nil : true)
    }

    static func answer(requestId: String, text: String) -> Self {
        Self(type: "answer", text: text, requestId: requestId)
    }

    static func driver(_ event: AgentEvent, at date: Date, paused: Bool) -> Self {
        switch event {
        case .sessionID(let id): Self(type: "sessionID", sessionId: id)
        case .text(let text): Self(type: "text", text: text)
        case .question(let id, let text, let options):
            Self(type: "question", text: text, requestId: id, options: options)
        case .tool(let name, let summary): Self(type: "tool", text: summary, name: name)
        case .turnEnded(let isError, let text):
            Self(type: "turnEnded", text: text, isError: isError,
                 completedAt: isError || paused ? nil : date.ISO8601Format(.init(includingFractionalSeconds: true)))
        case .quota(let resetsAt): Self(type: "quota", resetsAt: resetsAt.map(sessionISO))
        case .error(let text): Self(type: "error", text: text)
        }
    }
}

private final class SessionStorage {
    private let db: DB
    /// Tests make SQLite writes fail through this, the way a full disk does.
    var fault: (@Sendable () throws -> Void)?
    private static let sessionColumns = """
        SELECT id, card, role, title, cwd, access, provider, model, effort, provider_id, state, last_error,
               resets_at, quota_attempt, pending, settled_at
        FROM agent_sessions
        """

    init(path: String) throws {
        db = try DB(path: path)
        try Store.migrateAgentSessions(db)
    }

    func insert(_ row: SessionRow, prompt: String, now: Date) throws {
        let config = row.config
        let date = Value.real(now.timeIntervalSince1970)
        try db.transaction {
            try db.run("""
                INSERT INTO agent_sessions(id, card, role, title, cwd, access, provider, model, effort, state, created_at, updated_at, last_event_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [
                    .text(config.id), .text(config.card), .text(config.role), .text(config.title),
                    .text(config.cwd.path), .text(config.access == .full ? "full" : "readOnly"),
                    .text(row.provider.rawValue), .text(row.model), .text(row.effort.rawValue), .text(row.state.rawValue), date, date, date
                ])
            try append(.user(prompt), to: config.id)
        }
    }

    func write(_ row: SessionRow, event: SessionEventPayload? = nil, now: Date) throws {
        try fault?()
        let pending = String(decoding: try JSONEncoder().encode(row.pending), as: UTF8.self)
        try db.transaction {
            try db.run("""
                UPDATE agent_sessions
                SET provider = ?, model = ?, effort = ?, provider_id = ?, state = ?, last_error = ?, resets_at = ?,
                    quota_attempt = ?, pending = ?, settled = ?, settled_at = ?, updated_at = ?, cwd = ?,
                    last_event_at = COALESCE(?, last_event_at)
                WHERE id = ?
                """, [
                    .text(row.provider.rawValue), .text(row.model), .text(row.effort.rawValue), row.providerID.map(Value.text) ?? .null,
                    .text(row.state.rawValue), row.lastError.map(Value.text) ?? .null, Self.date(row.resetsAt),
                    .int(Int64(row.quotaAttempt)), .text(pending), .int(row.settledAt == nil ? 0 : 1),
                    Self.date(row.settledAt), Self.date(now), .text(row.config.cwd.path),
                    Self.date(event.map { _ in now }), .text(row.config.id)
                ])
            if let event { try append(event, to: row.config.id) }
        }
    }

    private static func date(_ value: Date?) -> Value {
        value.map { .real($0.timeIntervalSince1970) } ?? .null
    }

    private func append(_ event: SessionEventPayload, to id: String) throws {
        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        try db.run("""
            INSERT INTO agent_events(session, seq, type, text, json)
            VALUES (?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM agent_events WHERE session = ?), ?, ?, ?)
            """, [.text(id), .text(id), .text(event.type), event.text.map(Value.text) ?? .null, .text(json)])
    }

    func read(_ id: String) throws -> SessionRow {
        guard let row = try db.query(Self.sessionColumns + " WHERE id = ?", [.text(id)]).first else {
            throw AgentSessionError.notFound
        }
        return try decode(row)
    }

    func running() throws -> [SessionRow] {
        try db.query(Self.sessionColumns + " WHERE state = 'running' AND settled = 0").map(decode)
    }

    func paused() throws -> [SessionRow] {
        try db.query(Self.sessionColumns + " WHERE resets_at IS NOT NULL AND settled = 0 ORDER BY resets_at, id").map(decode)
    }

    func sessions(card: String) throws -> [SessionRow] {
        try db.query(Self.sessionColumns + " WHERE card = ? ORDER BY created_at, id", [.text(card)]).map(decode)
    }

    func activity() throws -> [NativeSessionActivity] {
        try db.query("SELECT id, state, COALESCE(last_event_at, updated_at) FROM agent_sessions WHERE settled = 0 ORDER BY created_at, id").map { row in
            guard let id = row[0].text, let state = row[1].text, let timestamp = row[2].real else {
                throw StoreError.sqlite("invalid agent session activity")
            }
            let at = Date(timeIntervalSince1970: timestamp)
            return NativeSessionActivity(id: id, state: state, lastEventAt: at.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
    }

    private func decode(_ row: [Value]) throws -> SessionRow {
        guard let id = row[0].text, let card = row[1].text, let role = row[2].text, let title = row[3].text,
              let cwd = row[4].text, let access = row[5].text, let provider = row[6].text.flatMap(AgentProvider.init(rawValue:)),
              let model = row[7].text, let effort = row[8].text.flatMap(Effort.init(rawValue:)),
              let state = row[10].text.flatMap(SessionState.init(rawValue:)), let attempt = row[13].int, let pending = row[14].text else {
            throw StoreError.sqlite("invalid agent session")
        }
        let config = SessionConfig(id: id, card: card, role: role, title: title,
                                   cwd: URL(fileURLWithPath: cwd), access: access == "full" ? .full : .readOnly)
        return SessionRow(config: config, provider: provider, model: model, effort: effort, providerID: row[9].text,
                          state: state, lastError: row[11].text, resetsAt: row[12].real.map(Date.init(timeIntervalSince1970:)),
                          quotaAttempt: Int(attempt), pending: try JSONDecoder().decode([AgentPendingRequest].self, from: Data(pending.utf8)),
                          settledAt: row[15].real.map(Date.init(timeIntervalSince1970:)))
    }

    func events(_ id: String, since: Int64) throws -> [AgentSessionEvent] {
        try db.query("""
            SELECT seq, type, text, json FROM agent_events WHERE session = ? AND seq > ? ORDER BY seq
            """, [.text(id), .int(since)]).map(decodeEvent)
    }

    func last(_ id: String, assistantOnly: Bool, currentTurn: Bool) throws -> AgentSessionEvent? {
        let assistant = assistantOnly ? """
            AND text <> '' AND (type = 'text' OR (type = 'turnEnded' AND json_extract(json, '$.isError') = 0))
            """ : ""
        let current = currentTurn ? """
            AND seq > COALESCE((SELECT MAX(seq) FROM agent_events WHERE session = ?1 AND type = 'user'), 0)
            """ : ""
        return try db.query("""
            SELECT seq, type, text, json FROM agent_events WHERE session = ?1 \(assistant) \(current) ORDER BY seq DESC LIMIT 1
            """, [.text(id)]).first.map(decodeEvent)
    }

    func hasDelivery(_ id: String, _ delivery: String) throws -> Bool {
        try !db.query("""
            SELECT 1 FROM agent_events WHERE session = ? AND type = 'user' AND json_extract(json, '$.delivery') = ?
            AND json_extract(json, '$.deliveryPending') IS NULL LIMIT 1
            """, [.text(id), .text(delivery)]).isEmpty
    }

    /// The provider accepted the send: its pending user event now counts as delivered.
    func acceptDelivery(_ id: String, _ delivery: String) throws {
        try db.run("""
            UPDATE agent_events SET json = json_remove(json, '$.deliveryPending')
            WHERE session = ?1 AND seq = (SELECT max(seq) FROM agent_events WHERE session = ?1 AND type = 'user'
                AND json_extract(json, '$.delivery') = ?2 AND json_extract(json, '$.deliveryPending') IS NOT NULL)
            """, [.text(id), .text(delivery)])
    }

    func lastReplyAt(_ id: String) throws -> String? {
        // A later user message or answer makes the previous reply stale.
        try db.query("""
            SELECT json_extract(json, '$.completedAt') FROM agent_events
            WHERE session = ? AND type IN ('turnEnded', 'user', 'answer') ORDER BY seq DESC LIMIT 1
            """, [.text(id)]).first?.first?.text
    }

    func recentMessages(_ id: String) throws -> [AgentSessionEvent] {
        try db.query("""
            SELECT seq, type, text, json FROM agent_events WHERE session = ? AND type IN ('user', 'answer', 'text', 'turnEnded', 'question')
                AND text <> '' ORDER BY seq DESC LIMIT 20
            """, [.text(id)]).map(decodeEvent).reversed()
    }

    private func decodeEvent(_ row: [Value]) throws -> AgentSessionEvent {
        guard let seq = row[0].int, let type = row[1].text, let json = row[3].text else {
            throw StoreError.sqlite("invalid agent event")
        }
        return AgentSessionEvent(seq: seq, type: type, text: row[2].text, json: json)
    }

    func prune(settledBy: Date) throws {
        try db.run("""
            DELETE FROM agent_events WHERE session IN (
                SELECT id FROM agent_sessions
                WHERE id GLOB 'cf-*' AND settled = 1 AND settled_at <= ? AND state = 'idle' AND resets_at IS NULL
            )
            """, [Self.date(settledBy)])
    }
}
