import Foundation

// CF-622: the dev stage's test link, a sandbox deploy of the pinned commits behind a link on his own domain.
// This file only keeps the record and its rules; deploying, listing and deleting sandboxes live elsewhere.

/// Who may open the link: anyone holding it, or the e-mails on a list (kept out of the link and the repo).
public enum TestLinkMode: String, Codable, Sendable { case link, emails }

public enum TestLinkState: String, Codable, Sendable {
    case building, ready, failed, deleting, deleted, deleteFailed
    /// The sandbox may still hold resources that approving the dev stage must remove.
    public var isLive: Bool { self == .building || self == .ready || self == .failed }
    /// Deleting has started or ended: the link is not extended, and an older status never brings it back.
    public var isGoing: Bool { self == .deleting || self == .deleted || self == .deleteFailed }
}

/// What the sandbox cost, in US dollars. Billing data arrives hours late, so it stays pending or estimated for a while.
public enum TestLinkCost: Codable, Equatable, Sendable {
    case pending, estimated(Double), final(Double)
    public var usd: Double? {
        switch self { case .pending: nil; case .estimated(let v), .final(let v): v }
    }
    /// Pending, then estimated, then final: a later status never takes it back a step.
    var rank: Int {
        switch self { case .pending: 0; case .estimated: 1; case .final: 2 }
    }
}

/// The lengths he can pick when he deploys or extends.
public enum TestLinkExpiry: String, Codable, CaseIterable, Sendable {
    case h1, h24, h48, d7
    public static let `default` = TestLinkExpiry.h48
    public var seconds: TimeInterval {
        switch self { case .h1: 3600; case .h24: 24 * 3600; case .h48: 48 * 3600; case .d7: 7 * 24 * 3600 }
    }
}

public struct TestLink: Codable, Equatable, Sendable {
    /// Longest a link lives, counted from its creation.
    public static let maxLifetime: TimeInterval = TestLinkExpiry.d7.seconds

    /// Random and long: whoever holds the link can open it.
    public var id: String
    public var url: String
    public var mode: TestLinkMode
    /// How many e-mails may open it, when `mode` is `.emails`. The addresses themselves are never stored here.
    public var emailCount: Int
    /// `owner/repo@sha` deployed.
    public var pins: [String]
    /// When this link (id and URL) was first deployed. A redeploy under the same id keeps it, and with it the 7-day cap.
    public var createdAt: Date
    /// Which deploy of this link the record follows, from 1. A status from another deploy is ignored.
    public var deploy: Int
    /// When the current deploy started; time to ready counts from here.
    public var deployedAt: Date
    /// When the newest read that showed the current deploy began. Only a complete read begun after it can prove the link gone.
    public var listedAt: Date?
    /// When deleting last began. A read begun before it cannot show the deletion.
    public var deletingAt: Date?
    /// CF-632: when the app saw it reach deleted. The 3 days its late cost is still followed count from here.
    public var deletedAt: Date?
    /// Deleted only because it was missing from a complete list: an explicit deletion result still overrides it.
    public var deletionInferred: Bool
    public var expiresAt: Date
    public var maxExpiresAt: Date
    public var state: TestLinkState
    public var readyAt: Date?
    public var failure: String?
    public var cost: TestLinkCost

    public init(id: String, url: String, mode: TestLinkMode, emailCount: Int = 0, pins: [String], createdAt: Date, expiry: TestLinkExpiry = .default) {
        self.id = id; self.url = url; self.mode = mode; self.emailCount = emailCount; self.pins = pins
        self.createdAt = createdAt; deploy = 1; deployedAt = createdAt; deletionInferred = false
        maxExpiresAt = createdAt.addingTimeInterval(Self.maxLifetime)
        expiresAt = min(createdAt.addingTimeInterval(expiry.seconds), maxExpiresAt)
        state = .building; cost = .pending
    }

    /// From the start of the current deploy until it was ready. Nil until then.
    public var timeToReady: TimeInterval? { readyAt.map { $0.timeIntervalSince(deployedAt) } }

    /// The same link deployed again with other commits: id, URL, creation and cap stay; the deploy's own facts start over.
    mutating func redeploy(url: String, mode: TestLinkMode, emailCount: Int, pins: [String], now: Date, expiry: TestLinkExpiry) {
        self.url = url; self.mode = mode; self.emailCount = emailCount; self.pins = pins
        deploy += 1; deployedAt = now; listedAt = nil; deletingAt = nil; deletionInferred = false
        expiresAt = min(now.addingTimeInterval(expiry.seconds), maxExpiresAt)
        state = .building; readyAt = nil; failure = nil; cost = .pending
    }

    /// Pushes the expiry `by` past the later of the current expiry and now, never past `maxExpiresAt` and never earlier.
    /// False, changing nothing, once deleting has started or when the expiry would not move.
    @discardableResult public mutating func extend(by: TestLinkExpiry, now: Date) -> Bool {
        guard !state.isGoing else { return false }
        let to = min(max(expiresAt, now).addingTimeInterval(by.seconds), maxExpiresAt)
        guard to > expiresAt else { return false }
        expiresAt = to
        return true
    }

    /// True when the commits pinned now are not the ones deployed. Order does not matter.
    public func isStale(currentPins: [String]) -> Bool { pins.sorted() != currentPins.sorted() }
}

private let base32Alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")

/// 26 lowercase base32 characters (130 random bits), a valid DNS label.
public func newTestLinkID() -> String {
    var rng = SystemRandomNumberGenerator()
    return String((0..<26).map { _ in base32Alphabet[Int(rng.next(upperBound: UInt32(base32Alphabet.count)))] })
}

/// `https://<id>.<domain>`. Spaces, a trailing or leading dot and capitals in the domain are tidied.
public func testLinkURL(id: String, domain: String) -> String {
    let host = domain.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
    return "https://\(id).\(host)"
}

/// SHA-256 of each e-mail, lowercased and trimmed, once each, sorted so the list's order is not kept either.
/// Text that is not an e-mail is dropped.
public func emailHashes(_ emails: [String]) -> [String] {
    let clean = Set(emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter(isEmail))
    return clean.map(judgeSHA256Hex).sorted()
}

/// A plain address, already lowercased: dot-separated atoms before the @ (RFC 5322 atext, `/` included), and a host name of letter-digit-hyphen labels
/// (no leading or trailing hyphen) ending in a letters-only top-level label. Quoted local parts and IP literals are refused.
private func isEmail(_ s: String) -> Bool {
    s.wholeMatch(of: #/[a-z0-9!#$%&'*+\/=?^_`{|}~-]+(\.[a-z0-9!#$%&'*+\/=?^_`{|}~-]+)*@([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}/#) != nil
}

/// What the sandbox list says about one deploy of a link.
public struct SandboxStatus: Codable, Equatable, Sendable {
    public var id: String
    /// The deploy that produced this status (`TestLink.deploy`).
    public var deploy: Int
    public var state: TestLinkState
    public var readyAt: Date?
    public var failure: String?
    public var cost: TestLinkCost?
    public init(id: String, deploy: Int = 1, state: TestLinkState, readyAt: Date? = nil, failure: String? = nil, cost: TestLinkCost? = nil) {
        self.id = id; self.deploy = deploy; self.state = state; self.readyAt = readyAt; self.failure = failure; self.cost = cost
    }
}

/// One read of the sandbox list. `complete` only when every page was read: only then does a missing link prove anything.
/// `readAt` is when the read began; a read that arrives late still says only what was true then.
public struct SandboxList: Codable, Equatable, Sendable {
    public var statuses: [SandboxStatus]
    public var complete: Bool
    public var readAt: Date
    public init(statuses: [SandboxStatus], complete: Bool, readAt: Date) {
        self.statuses = statuses; self.complete = complete; self.readAt = readAt
    }
}

extension TestLink {
    /// Takes in the sandbox list. True when anything other than the time it was last listed changed.
    mutating func update(from list: SandboxList, now: Date) -> Bool {
        var before = self
        let mine = list.statuses.filter { $0.id == id }
        if let s = mine.first(where: { $0.deploy == deploy }) {
            listedAt = max(listedAt ?? list.readAt, list.readAt)
            if before.listedAt != nil { before.listedAt = listedAt }
            apply(s, now: now, observedAt: list.readAt)
        } else if mine.isEmpty, list.complete, state != .deleted, listedAt.map({ list.readAt > $0 }) ?? true {
            // Missing from a complete list begun after the last read that showed it: gone if that read also began after
            // deleting did, or after it expired (the sandbox removes itself, even with the Mac off). A deploy never
            // listed may simply not have shown up yet, and an older read that arrives late proves nothing.
            let deletedSince = state == .deleting && listedAt != nil && deletingAt.map { list.readAt >= $0 } == true
            if deletedSince || list.readAt >= expiresAt { state = .deleted; deletionInferred = true }
        }
        return self != before
    }

    private mutating func apply(_ s: SandboxStatus, now: Date, observedAt: Date) {
        // Once deleting started only a deletion result counts, so an older status never brings the link back.
        // An explicit deletion is final; one only inferred from a missing entry gives way to the real result.
        let accepted: Bool
        switch state {
        case .deleted: accepted = deletionInferred && s.state.isGoing
        case .deleting, .deleteFailed: accepted = s.state.isGoing
        default: accepted = true
        }
        if accepted {
            // The sandbox itself started deleting: the deletion clock starts at this read, as it would from markTestLinkDeleting.
            if s.state == .deleting, state != .deleting, deletingAt == nil { deletingAt = observedAt }
            state = s.state
            deletionInferred = false
            if s.state == .failed || s.state == .deleteFailed, let f = s.failure { failure = f }
        }
        // Readiness and cost belong to the deploy whatever its state now; a ready time before the deploy started is not believed.
        if readyAt == nil {
            if let r = s.readyAt, r >= deployedAt { readyAt = r } else if s.state == .ready && accepted { readyAt = now }
        }
        // An estimate may be revised; a final cost is not.
        if let c = s.cost, c.rank > cost.rank || (c.rank == 1 && cost.rank == 1) { cost = c }
    }
}

/// CF-622: targets for the test link. Going over one is written down and never fails the stage.
public struct TestLinkTargets: Equatable, Sendable {
    public var readyMinutes: Int
    public var costUSD: Double
    public static let standard = TestLinkTargets(readyMinutes: 20, costUSD: 10)
    public init(readyMinutes: Int, costUSD: Double) { self.readyMinutes = readyMinutes; self.costUSD = costUSD }

    public enum Note: Equatable, Sendable {
        case slowToReady(minutes: Int, target: Int)
        case overCost(usd: Double, target: Double)
        /// English, as written on the stage card.
        public var text: String {
            switch self {
            case let .slowToReady(m, t): "Test link took \(m) min to be ready (target \(t) min)."
            case let .overCost(c, t): "Test link cost US$ \(String(format: "%.2f", c)) (target US$ \(String(format: "%.2f", t)))."
            }
        }
    }

    /// Notes only: nothing here touches the stage or whether it passed.
    public func notes(for link: TestLink) -> [Note] {
        var out: [Note] = []
        if let t = link.timeToReady, t > TimeInterval(readyMinutes * 60) { out.append(.slowToReady(minutes: Int(t / 60), target: readyMinutes)) }
        if let c = link.cost.usd, c > costUSD { out.append(.overCost(usd: c, target: costUSD)) }
        return out
    }
}

extension Deliverable {
    private var devIndex: Int? { stages.firstIndex { $0.kind == .dev && $0.decided != .skipped } }

    /// Puts a building link on the dev stage. Refused with no dev stage, once it is decided, while its link builds or is
    /// being deleted, or when a live link under another id would be left running. The same id redeploys it, keeping its
    /// creation and 7-day cap; past that cap it is refused, and a new id makes a new link.
    @discardableResult public mutating func startTestLink(id: String, url: String, mode: TestLinkMode, emailCount: Int, pins: [String],
                                                          now: Date, expiry: TestLinkExpiry = .default) -> Bool {
        guard let i = devIndex, stages[i].decided == nil else { return false }
        if let old = stages[i].testLink {
            if old.state == .building || old.state == .deleting { return false }
            if old.state.isLive || old.state == .deleteFailed, old.id != id { return false }
            if old.id == id {
                guard now < old.maxExpiresAt else { return false }
                stages[i].testLink?.redeploy(url: url, mode: mode, emailCount: emailCount, pins: pins, now: now, expiry: expiry)
                return true
            }
        }
        stages[i].testLink = TestLink(id: id, url: url, mode: mode, emailCount: emailCount, pins: pins, createdAt: now, expiry: expiry)
        return true
    }

    /// Takes in the sandbox list for the dev stage's link. True when it changed.
    @discardableResult public mutating func updateTestLink(from list: SandboxList, now: Date) -> Bool {
        // The link is always written back, so a newer listing time is kept even when nothing else moved.
        guard let i = devIndex, var l = stages[i].testLink else { return false }
        let changed = l.update(from: list, now: now)
        stages[i].testLink = l
        return changed
    }
    /// Statuses from a read that may be partial: they update the link, and a missing link proves nothing.
    @discardableResult public mutating func updateTestLink(from statuses: [SandboxStatus], now: Date) -> Bool {
        updateTestLink(from: SandboxList(statuses: statuses, complete: false, readAt: now), now: now)
    }

    /// Starts deleting the dev stage's link: a live one, or one whose delete failed before. True when it changed.
    @discardableResult public mutating func markTestLinkDeleting(now: Date) -> Bool {
        guard let i = devIndex, let l = stages[i].testLink, l.state.isLive || l.state == .deleteFailed else { return false }
        stages[i].testLink?.state = .deleting
        stages[i].testLink?.deletingAt = now
        return true
    }
}
