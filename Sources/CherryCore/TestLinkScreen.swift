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
    if link == nil && !open { return nil }

    var s = TestLinkScreen(status: .none)
    if let link {
        s.url = link.url; s.expiresAt = link.expiresAt; s.timeToReady = link.timeToReady; s.cost = link.cost
        s.notes = targets.notes(for: link)
        switch link.state {
        case .building:
            s.status = .building(elapsed: max(0, now.timeIntervalSince(link.deployedAt))); s.polls = true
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

    /// Puts a link the cloud just deployed on the open dev stage, in place of the one it replaced. False once dev is decided.
    @discardableResult public mutating func recordTestLink(_ link: TestLink) -> Bool {
        guard let i = openDevIndex else { return false }
        stages[i].testLink = link
        return true
    }

    /// The expiry the cloud set after an extend, never past the link's cap. False for another id.
    @discardableResult public mutating func setTestLinkExpiry(id: String, to date: Date) -> Bool {
        guard let i = devStageIndex, let link = stages[i].testLink, link.id == id, !link.state.isGoing else { return false }
        stages[i].testLink?.expiresAt = min(date, link.maxExpiresAt)
        return true
    }

    /// A delete that could not be started: the stage shows it with the reason, and Try again starts it once more.
    @discardableResult public mutating func markTestLinkDeleteFailed(id: String, reason: String, now: Date) -> Bool {
        guard let i = devStageIndex, stages[i].testLink?.id == id else { return false }
        if stages[i].testLink?.state != .deleting { markTestLinkDeleting(now: now) }
        return updateTestLink(from: [SandboxStatus(id: id, state: .deleteFailed, failure: reason)], now: now)
    }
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

/// Approving dev deleted its test link (or the delete could not start, with AWS's sentence).
public func testLinkDeletedEvent(_ d: Deliverable, link: TestLink, failure: String?, at: Date) -> VaultEvent {
    let outcome = failure == nil ? "deleted" : "delete-failed"
    let id = "testlink/\(d.id)/\(link.id)/\(outcome)"
    let what = failure == nil ? "test link deleted on dev approval" : "test link delete failed on dev approval"
    let text = testLinkFacts(link) + (failure.map { " Delete failed: \($0)" } ?? "")
    return VaultEvent(id: id, project: d.project, message: "\(d.feature): \(what)",
                      changes: [.log(line: decisionLine(at: at, card: d.feature, what: what, text: text, id: id), id: id)], at: at)
}

// MARK: Files on this Mac

/// True once `cherry-flow env setup` wrote environment.json under `support` (~/Library/Application Support/Cherry Flow).
public func testLinkEnvironmentExists(support: URL) -> Bool {
    FileManager.default.fileExists(atPath: testLinkEnvironmentFile(support: support).path)
}

/// `<support>/test-link-emails/<project>.json`. The name is escaped, so a project never reaches outside the folder.
public func testLinkEmailsFile(support: URL, project: String) -> URL {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: " -_")
    let name = project.addingPercentEncoding(withAllowedCharacters: allowed) ?? "project"
    return support.appendingPathComponent("test-link-emails", isDirectory: true).appendingPathComponent(name + ".json")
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
