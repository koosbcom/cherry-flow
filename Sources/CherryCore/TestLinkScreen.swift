import Foundation

// CF-632: what the dev stage's test link panel shows, worked out from the stage, the commits pinned now and whether
// environment.json exists. The app's panel only lays it out; the cloud calls live in AppModel+TestLink.swift.

/// A button on the panel.
public enum TestLinkAction: String, CaseIterable, Sendable {
    case deploy, copy, open, extend, delete, redeploy, retry
}

/// Why there is no Deploy button.
public enum TestLinkHint: Equatable, Sendable {
    /// No environment.json: `cherry-flow env setup` has not run on this Mac.
    case runEnvSetup
    /// The stage card names no pinned commits yet.
    case noPins
}

/// A cloud call the app is running for this link, started at `since`.
public struct TestLinkWork: Equatable, Sendable {
    public enum Kind: Sendable { case deploy, extend, delete }
    public var kind: Kind
    public var since: Date
    public init(kind: Kind, since: Date) { self.kind = kind; self.since = since }
}

public struct TestLinkScreen: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case none
        case building(elapsed: TimeInterval)
        case ready
        case failed(reason: String?)
        case deleting
        case deleted
        case deleteFailed(reason: String?)
    }
    public var status: Status
    /// Ready, but the commits pinned now are not the ones deployed.
    public var stale = false
    public var actions: [TestLinkAction] = []
    public var url: String?
    public var expiresAt: Date?
    public var timeToReady: TimeInterval?
    public var cost: TestLinkCost?
    /// Over a target: shown as information, never as an error.
    public var notes: [TestLinkTargets.Note] = []
    public var hint: TestLinkHint?
    /// Only a failed deploy or delete is shown as an error.
    public var isError = false
    /// Ask the sandbox list for news every 15 s while the panel is open.
    public var polls = false
    /// Redeploy (or Try again on a failed link) asks for the e-mail list again before it runs, so another list saved for the
    /// project never gets access unseen.
    public var redeployAsksEmails = false
    /// Earlier links still being torn down: each shows until it is deleted, with its reason and Try again when that failed.
    public var previous: [Previous] = []

    public struct Previous: Equatable, Sendable {
        public var id: String
        public var deleting: Bool
        public var failure: String?
        public init(id: String, deleting: Bool, failure: String?) { self.id = id; self.deleting = deleting; self.failure = failure }
    }
}

/// How often the open panel asks for the link's status while it builds or is being deleted.
public let testLinkPollSeconds: TimeInterval = 15

/// Nil when the stage has no panel: not dev, or dev already decided with no link to show.
/// `error` is the sentence of a deploy that failed before any link was recorded.
public func testLinkScreen(_ stage: Stage?, currentPins: [String], hasEnvironment: Bool, now: Date, work: TestLinkWork? = nil,
                           error: String? = nil, targets: TestLinkTargets = .standard) -> TestLinkScreen? {
    guard let stage, stage.kind == .dev else { return nil }
    let open = stage.decided == nil
    let link = stage.testLink
    let previous: [TestLinkScreen.Previous] = (stage.outgoingTestLinks ?? []).compactMap { l in
        switch l.state {
        case .deleteFailed: TestLinkScreen.Previous(id: l.id, deleting: false, failure: l.failure)
        case .deleted: nil
        default: TestLinkScreen.Previous(id: l.id, deleting: true, failure: nil)
        }
    }
    if link == nil && !open && previous.isEmpty { return nil }

    var s = TestLinkScreen(status: .none)
    s.previous = previous
    if let link {
        s.url = link.url; s.expiresAt = link.expiresAt; s.timeToReady = link.timeToReady; s.cost = link.cost
        s.notes = targets.notes(for: link)
        switch link.state {
        case .building:
            s.status = .building(elapsed: max(0, now.timeIntervalSince(link.deployedAt))); s.polls = true
        case .ready where now >= link.expiresAt:
            // Expired: the account removes it, so there is nothing to open or extend; it is read until it shows deleted.
            s.status = .deleting; s.polls = true
        case .ready:
            s.status = .ready
            s.actions = [.copy, .open] + (link.expiresAt < link.maxExpiresAt ? [.extend] : []) + [.delete]
            if open, !currentPins.isEmpty, link.isStale(currentPins: currentPins) { s.stale = true; s.actions.append(.redeploy) }
        case .failed:
            s.status = .failed(reason: link.failure); s.isError = true
            s.actions = open ? [.retry, .delete] : [.delete]
        case .deleting:
            s.status = .deleting; s.polls = true
        case .deleted:
            s.status = .deleted
            if open { s.actions = [.deploy] }
        case .deleteFailed:
            s.status = .deleteFailed(reason: link.failure); s.isError = true; s.actions = [.retry]
        }
    } else if open {
        s.actions = [.deploy]
    }
    // A deploy that failed before a link was recorded (or after the last one was deleted).
    if let error, link == nil || link?.state == .deleted {
        s.status = .failed(reason: error); s.isError = true; s.actions = [.retry]
    }
    if s.actions.contains(.deploy), currentPins.isEmpty { s.actions.removeAll { $0 == .deploy }; s.hint = .noPins }
    if previous.contains(where: \.deleting) { s.polls = true }
    if previous.contains(where: { !$0.deleting }) { s.isError = true }
    if let link, link.mode == .emails, s.actions.contains(.redeploy) || (link.state == .failed && s.actions.contains(.retry)) {
        s.redeployAsksEmails = true
    }

    let local: Set<TestLinkAction> = [.copy, .open]
    if !hasEnvironment {
        s.actions = s.actions.filter(local.contains); s.hint = .runEnvSetup; s.polls = false
    }
    if let work {
        if work.kind == .deploy { s.status = .building(elapsed: max(0, now.timeIntervalSince(work.since))); s.isError = false; s.stale = false }
        s.actions = s.actions.filter(local.contains)
    }
    return s
}

/// The link approving this stage must delete: the dev stage's link while it builds, is ready or failed. Nil for local and
/// prod, a stage with no link, and a link already deleting, deleted or whose delete failed.
public func testLinkToDeleteOnApproval(_ stage: Stage) -> String? {
    guard stage.kind == .dev, let link = stage.testLink, link.state.isLive else { return nil }
    return link.id
}

// MARK: The book

extension Deliverable {
    private var openDevIndex: Int? { stages.firstIndex { $0.kind == .dev && $0.decided == nil } }
    private var devStageIndex: Int? { stages.firstIndex { $0.kind == .dev && $0.decided != .skipped } }

    /// Every link of the dev stage: the current one, then those still being torn down.
    public var devTestLinks: [TestLink] {
        guard let i = devStageIndex else { return [] }
        return (stages[i].testLink.map { [$0] } ?? []) + (stages[i].outgoingTestLinks ?? [])
    }

    /// Changes the link `id`, current or outgoing. False when there is none or `body` changed nothing. With `now`, a link
    /// that reached deleted keeps when (`deletedAt`), and one that left deleted loses it.
    private mutating func changeTestLink(_ id: String, now: Date? = nil, _ body: (inout TestLink) -> Bool) -> Bool {
        func run(_ l: inout TestLink) -> Bool {
            let changed = body(&l)
            if let now {
                if l.state != .deleted { l.deletedAt = nil } else if l.deletedAt == nil { l.deletedAt = now }
            }
            return changed
        }
        guard let i = devStageIndex else { return false }
        if var l = stages[i].testLink, l.id == id {
            let changed = run(&l)
            stages[i].testLink = l
            return changed
        }
        guard var outgoing = stages[i].outgoingTestLinks, let j = outgoing.firstIndex(where: { $0.id == id }) else { return false }
        let changed = run(&outgoing[j])
        stages[i].outgoingTestLinks = outgoing
        return changed
    }

    /// Puts a link the cloud just deployed on the open dev stage. The link it replaces is followed until it is gone (a
    /// redeploy has asked the account to delete it). Once dev is decided the new link is not shown as current: it is
    /// followed as deleting, and false tells the caller to delete it.
    @discardableResult public mutating func recordTestLink(_ link: TestLink, now: Date) -> Bool {
        guard let i = devStageIndex else { return false }
        var outgoing = (stages[i].outgoingTestLinks ?? []).filter { $0.id != link.id && Self.keepsTestLink($0, now: now) }
        defer { stages[i].outgoingTestLinks = outgoing.isEmpty ? nil : outgoing }
        guard i == openDevIndex else {
            var late = link
            late.state = .deleting; late.deletingAt = now
            outgoing.append(late)
            return false
        }
        // Only a redeploy replaces a link that is not deleted, and it has asked the account to delete it (again, after a
        // failed delete): the old link shows deleting from now, and a read from before is dropped.
        if var old = stages[i].testLink, old.id != link.id {
            if old.state != .deleted, old.state != .deleting { old.state = .deleting; old.deletingAt = now; old.deletionInferred = false }
            if Self.keepsTestLink(old, now: now) { outgoing.append(old) }
        }
        stages[i].testLink = link
        return true
    }

    /// A link stays on the stage while it is not deleted, and once deleted (hidden from the panel) until its cost is final
    /// or 3 days after it reached deleted, so the cost that arrives late still finds it.
    static func keepsTestLink(_ l: TestLink, now: Date) -> Bool {
        guard l.state == .deleted else { return true }
        if case .final = l.cost { return false }
        return now < testLinkCostFollowUntil(l)
    }

    /// The expiry the cloud set after an extend, never past the link's cap. False for another id.
    @discardableResult public mutating func setTestLinkExpiry(id: String, to date: Date) -> Bool {
        guard let i = devStageIndex, let link = stages[i].testLink, link.id == id, !link.state.isGoing else { return false }
        stages[i].testLink?.expiresAt = min(date, link.maxExpiresAt)
        return true
    }

    /// One status read of link `id`, begun at `readAt`. A read begun before the latest delete started is dropped, so an
    /// old deleteFailed never undoes Try again; the status counts for the link's own deploy.
    @discardableResult public mutating func applyTestLinkStatus(_ status: SandboxStatus, readAt: Date, now: Date) -> Bool {
        changeTestLink(status.id, now: now) { l in
            if let started = l.deletingAt, readAt < started { return false }
            var s = status
            s.deploy = l.deploy
            return l.update(from: SandboxList(statuses: [s], complete: false, readAt: readAt), now: now)
        }
    }

    /// Delete, or Try again after a failed delete, on link `id`: it shows deleting from now on.
    @discardableResult public mutating func startTestLinkDelete(id: String, now: Date) -> Bool {
        changeTestLink(id, now: now) { l in
            guard l.state.isLive || l.state == .deleteFailed else { return false }
            l.state = .deleting; l.deletingAt = now; l.deletionInferred = false
            return true
        }
    }

    /// A delete that could not be started: the stage shows it with the reason, and Try again starts it once more.
    @discardableResult public mutating func markTestLinkDeleteFailed(id: String, reason: String, now: Date) -> Bool {
        if devTestLinks.first(where: { $0.id == id })?.state != .deleting { startTestLinkDelete(id: id, now: now) }
        return applyTestLinkStatus(SandboxStatus(id: id, state: .deleteFailed, failure: reason), readAt: now, now: now)
    }

    /// The account said the link is already gone.
    @discardableResult public mutating func markTestLinkDeleted(id: String, now: Date) -> Bool {
        if devTestLinks.first(where: { $0.id == id })?.state != .deleting { startTestLinkDelete(id: id, now: now) }
        return applyTestLinkStatus(SandboxStatus(id: id, state: .deleted), readAt: now, now: now)
    }

    /// The cost Cost Explorer gave: pending, then estimated, then final, never a step back.
    @discardableResult public mutating func setTestLinkCost(id: String, cost: TestLinkCost) -> Bool {
        changeTestLink(id) { l in
            guard cost.rank > l.cost.rank || (cost.rank == 1 && l.cost.rank == 1), cost != l.cost else { return false }
            l.cost = cost
            return true
        }
    }
}

/// The links that reached deleted or deleteFailed between `before` and `after`: the moments the vault hears of.
public func testLinksEnded(before: Deliverable?, after: Deliverable) -> [TestLink] {
    let was = Dictionary((before?.devTestLinks ?? []).map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
    return after.devTestLinks.filter { ($0.state == .deleted || $0.state == .deleteFailed) && was[$0.id] != $0.state }
}

/// The links whose status the open panel reads every 15 s: building, being deleted, or ready past their expiry (the
/// account removes them). `opening`: the panel just opened, so the current link is read too, whatever its state.
public func testLinksToRead(_ d: Deliverable, opening: Bool, now: Date = Date()) -> [TestLink] {
    let current = d.stages.first { $0.kind == .dev && $0.decided != .skipped }?.testLink?.id
    return d.devTestLinks.filter { l in
        l.state == .building || l.state == .deleting || (l.state == .ready && now >= l.expiresAt)
            || (opening && l.id == current && l.state != .deleted)
    }
}

/// Links that ended (deleted or deleteFailed) and whose cost moved after that: the first estimate, then the final cost.
/// The vault hears of each, since Cost Explorer often answers only after the link is gone.
public func testLinkCostsSettled(before: Deliverable?, after: Deliverable) -> [TestLink] {
    let was = Dictionary((before?.devTestLinks ?? []).map { ($0.id, $0.cost.rank) }, uniquingKeysWith: { a, _ in a })
    return after.devTestLinks.filter { l in
        (l.state == .deleted || l.state == .deleteFailed) && l.cost.rank > 0 && was[l.id].map { $0 < l.cost.rank } == true
    }
}

/// How long the cost of a link that ended is still followed.
public let testLinkCostFollowSeconds: TimeInterval = 72 * 3600

/// Until when the cost of a link that ended is followed: 3 days from when it reached deleted. Data saved before that time
/// was kept falls back to when deleting began, then to its expiry.
public func testLinkCostFollowUntil(_ l: TestLink) -> Date {
    (l.deletedAt ?? l.deletingAt ?? l.expiresAt).addingTimeInterval(testLinkCostFollowSeconds)
}

/// Status reads per deliverable: one at a time. An opening read asked while another runs is owed, and runs when it ends,
/// so the current link is always read when the panel opens.
public struct TestLinkReads: Sendable {
    public private(set) var reading: Set<String> = []
    private var owedOpening: Set<String> = []
    public init() {}

    /// True when the read may start now. Otherwise an opening read is remembered for when the running one ends.
    public mutating func begin(_ id: String, opening: Bool) -> Bool {
        guard !reading.contains(id) else {
            if opening { owedOpening.insert(id) }
            return false
        }
        reading.insert(id)
        return true
    }

    /// The read ended. True when an opening read is owed: the caller runs it now.
    public mutating func end(_ id: String) -> Bool {
        reading.remove(id)
        return owedOpening.remove(id) != nil
    }
}

/// Cost Explorer bills each request: ask at most hourly per link, once it has run (not while building), until final.
public func testLinkCostDue(_ link: TestLink, lastAsked: Date?, now: Date) -> Bool {
    if link.state == .building { return false }
    if case .final = link.cost { return false }
    return lastAsked.map { now.timeIntervalSince($0) >= 3600 } ?? true
}

// MARK: The vault

/// English, as written to the vault: access mode and count only, never an address.
public func testLinkFacts(_ link: TestLink) -> String {
    let access = link.mode == .emails ? "e-mail list (\(link.emailCount))" : "link"
    let ready = link.timeToReady.map { "\(Int($0 / 60)) min" } ?? "not ready"
    let cost: String
    switch link.cost {
    case .pending: cost = "pending"
    case .estimated(let usd): cost = "US$ \(String(format: "%.2f", usd)) (estimated)"
    case .final(let usd): cost = "US$ \(String(format: "%.2f", usd))"
    }
    return "Access: \(access). Time to ready: \(ready). Cost: \(cost)."
}

/// A test link reached its end: deleted, or its delete failed with AWS's sentence. Written once the account says so.
public func testLinkDeletedEvent(_ d: Deliverable, link: TestLink, failure: String?, at: Date) -> VaultEvent {
    let outcome = failure == nil ? "deleted" : "delete-failed"
    let id = "testlink/\(d.id)/\(link.id)/\(outcome)"
    let what = failure == nil ? "test link deleted" : "test link delete failed"
    let text = testLinkFacts(link) + (failure.map { " Delete failed: \($0)" } ?? "")
    return VaultEvent(id: id, project: d.project, message: "\(d.feature): \(what)",
                      changes: [.log(line: decisionLine(at: at, card: d.feature, what: what, text: text, id: id), id: id)], at: at)
}

/// The cost of a link that already ended, once Cost Explorer has it: the first estimate, then the final one.
public func testLinkCostEvent(_ d: Deliverable, link: TestLink, at: Date) -> VaultEvent {
    let kind: String
    switch link.cost { case .final: kind = "final"; case .estimated: kind = "estimated"; case .pending: kind = "pending" }
    let id = "testlink/\(d.id)/\(link.id)/cost/\(kind)"
    let what = "test link cost"
    return VaultEvent(id: id, project: d.project, message: "\(d.feature): \(what)",
                      changes: [.log(line: decisionLine(at: at, card: d.feature, what: what, text: testLinkFacts(link), id: id), id: id)], at: at)
}

// MARK: Files on this Mac

/// True once `cherry-flow env setup` wrote environment.json under `support` (~/Library/Application Support/Cherry Flow).
public func testLinkEnvironmentExists(support: URL) -> Bool {
    FileManager.default.fileExists(atPath: testLinkEnvironmentFile(support: support).path)
}

/// `<support>/test-link-emails/<project>.json`. Only lowercase ASCII letters, digits, `-` and `_` stay as they are; every
/// other byte (capitals, accents, `.`, `/`, `%`, spaces) becomes `%XX`. So the name never leaves the folder, and two projects
/// never share a file on a disk that ignores case or Unicode normalization.
public func testLinkEmailsFile(support: URL, project: String) -> URL {
    let plain = Set("abcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
    let name = project.utf8.map { plain.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    return support.appendingPathComponent("test-link-emails", isDirectory: true).appendingPathComponent((name.isEmpty ? "%" : name) + ".json")
}

/// Addresses split on new lines, commas, semicolons and spaces, trimmed, lowercased and kept once each, in order.
public func normalizedTestLinkEmails(_ text: String) -> [String] {
    normalizedTestLinkEmails(text.split(whereSeparator: { $0.isNewline || $0 == "," || $0 == ";" || $0.isWhitespace }).map(String.init))
}

public func normalizedTestLinkEmails(_ list: [String]) -> [String] {
    var seen = Set<String>()
    return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty && seen.insert($0).inserted }
}

/// The list saved for this project, or none when the file is missing or unreadable.
public func loadTestLinkEmails(support: URL, project: String) -> [String] {
    guard let data = try? Data(contentsOf: testLinkEmailsFile(support: support, project: project)),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let emails = object["emails"] as? [String] else { return [] }
    return normalizedTestLinkEmails(emails)
}

/// Saves `{"emails":[...]}` for this project, on this Mac only.
public func saveTestLinkEmails(_ emails: [String], support: URL, project: String) throws {
    let file = testLinkEmailsFile(support: support, project: project)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: ["emails": normalizedTestLinkEmails(emails)], options: [.sortedKeys])
    try data.write(to: file, options: .atomic)
}
