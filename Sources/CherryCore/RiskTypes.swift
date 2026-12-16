import Foundation

// Shared types of the PR risk evaluation and its state files in the dispatcher folder:
// risk-state.json (written by the CLI), auto-merge-locks.json (written by the dispatcher kit)
// and risk-log.jsonl (one RiskLogLine per decision). Kept in one file so later cards reuse them.

/// Bumped whenever the rules that rate a diff change, so log lines say which rules judged them.
public let RISK_RULES_VERSION = "1"

/// Writes dates as `2026-12-08T12:00:00Z` (no fraction) and keeps each value on one line, as risk-log.jsonl needs.
public func riskJSONEncoder() -> JSONEncoder {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return e
}

/// Reads dates with or without a fraction, the forms `isoDate` accepts.
public func riskJSONDecoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .custom { decoder in
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        guard let date = isoDate(s) else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not an ISO-8601 UTC date: \(s)") }
        return date
    }
    return d
}

public enum RiskLanguage: String, Codable, Equatable, Sendable, CaseIterable {
    case en
    case ptBR = "pt-BR"
}

/// How far a merge reaches once it lands on the base branch.
public enum MergeReach: String, Codable, Equatable, Sendable, CaseIterable {
    case nothing, dev, prod
}

public enum FileKind: String, Codable, Equatable, Sendable, CaseIterable {
    case ci, governance, secrets, deps, infra, migration, build, schema, test, docs, runtime

    /// A change to a file of this kind always blocks auto-merge.
    public var isHardBlock: Bool {
        switch self {
        case .ci, .governance, .secrets, .deps, .infra, .migration, .build: return true
        case .schema, .test, .docs, .runtime: return false
        }
    }
}

public enum Radius: String, Codable, Equatable, Sendable, CaseIterable, Comparable {
    case small, medium, large
    private var rank: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (a: Radius, b: Radius) -> Bool { a.rank < b.rank }
}

public enum Door: String, Codable, Equatable, Sendable, CaseIterable, Comparable {
    case twoWay = "two-way"
    case hardToUndo = "hard-to-undo"
    case oneWay = "one-way"
    private var rank: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (a: Door, b: Door) -> Bool { a.rank < b.rank }
}

/// A rating plus the plain reasons that produced it.
public struct Rated<T: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var value: T
    public var why: [String]
    public init(_ value: T, why: [String] = []) { self.value = value; self.why = why }
}

public struct DiffEffort: Codable, Equatable, Sendable {
    public var nonTestLines: Int
    public var files: Int
    public init(nonTestLines: Int = 0, files: Int = 0) { self.nonTestLines = nonTestLines; self.files = files }
}

/// What the rules found in a diff. Every list holds short findings, usually `"<what>: <path>"`.
public struct RiskSignals: Codable, Equatable, Sendable {
    public var kinds: [String: FileKind]
    /// `"<kind>: <path>"` for each file whose kind is a hard block.
    public var hardBlocks: [String]
    public var destructiveSql: [String]
    public var renameSql: [String]
    public var testWeakened: [String]
    public var suppressionBlock: [String]
    public var suppressionListed: [String]
    public var removedResource: [String]
    public var releaseVersion: [String]
    public var removedKey: [String]
    public var schemaRemovals: [String]
    public var effort: DiffEffort

    public init(kinds: [String: FileKind] = [:], hardBlocks: [String] = [], destructiveSql: [String] = [], renameSql: [String] = [],
                testWeakened: [String] = [], suppressionBlock: [String] = [], suppressionListed: [String] = [], removedResource: [String] = [],
                releaseVersion: [String] = [], removedKey: [String] = [], schemaRemovals: [String] = [], effort: DiffEffort = DiffEffort()) {
        self.kinds = kinds; self.hardBlocks = hardBlocks; self.destructiveSql = destructiveSql; self.renameSql = renameSql
        self.testWeakened = testWeakened; self.suppressionBlock = suppressionBlock; self.suppressionListed = suppressionListed
        self.removedResource = removedResource; self.releaseVersion = releaseVersion; self.removedKey = removedKey
        self.schemaRemovals = schemaRemovals; self.effort = effort
    }
}

public struct ImporterCount: Codable, Equatable, Sendable {
    public enum Method: String, Codable, Equatable, Sendable, CaseIterable { case graph, approx, unknown }
    public var direct: Int
    public var total: Int
    public var method: Method
    public init(direct: Int, total: Int, method: Method) { self.direct = direct; self.total = total; self.method = method }
}

public enum RiskPRKind: String, Codable, Equatable, Sendable, CaseIterable {
    case task, featureBranch, stage, promote, single
}

public struct JudgeEvidence: Codable, Equatable, Sendable {
    public var file: String
    public var line: Int
    public var note: String
    public init(file: String, line: Int, note: String) { self.file = file; self.line = line; self.note = note }
}

public struct JudgeVerdict: Codable, Equatable, Sendable {
    public var blastRadius: Radius
    public var door: Door
    public var why: String
    public var evidence: [JudgeEvidence]
    public init(blastRadius: Radius, door: Door, why: String, evidence: [JudgeEvidence] = []) {
        self.blastRadius = blastRadius; self.door = door; self.why = why; self.evidence = evidence
    }
}

/// Encoded as `{"status":"ok","verdict":{…}}`, `{"status":"failed","error":"…"}`, `{"status":"pending"}` or `{"status":"partial"}`.
public enum JudgeStatus: Codable, Equatable, Sendable {
    case ok(JudgeVerdict)
    case pending
    case failed(String)
    case partial

    private enum Keys: String, CodingKey { case status, verdict, error }

    public var status: String {
        switch self {
        case .ok: return "ok"
        case .pending: return "pending"
        case .failed: return "failed"
        case .partial: return "partial"
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "ok": self = .ok(try c.decode(JudgeVerdict.self, forKey: .verdict))
        case "pending": self = .pending
        case "failed": self = .failed(try c.decodeIfPresent(String.self, forKey: .error) ?? "")
        case "partial": self = .partial
        case let other: throw DecodingError.dataCorruptedError(forKey: .status, in: c, debugDescription: "Unknown judge status \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(status, forKey: .status)
        switch self {
        case .ok(let v): try c.encode(v, forKey: .verdict)
        case .failed(let e): try c.encode(e, forKey: .error)
        case .pending, .partial: break
        }
    }
}

public struct PRCheck: Codable, Equatable, Sendable {
    public enum Bucket: String, Codable, Equatable, Sendable, CaseIterable { case pass, fail, pending, skipping, cancel }
    public var name: String
    public var bucket: Bucket
    public init(name: String, bucket: Bucket) { self.name = name; self.bucket = bucket }
}

public struct MergedPR: Codable, Equatable, Sendable {
    public var number: Int
    public var title: String
    public var body: String
    public var mergedAt: Date
    public init(number: Int, title: String, body: String, mergedAt: Date) {
        self.number = number; self.title = title; self.body = body; self.mergedAt = mergedAt
    }
}

/// The auto-merge line shown for one PR. Encoded as `{"state":"eligible","missing":[…]}` and so on.
public enum AutoMergeRow: Codable, Equatable, Sendable {
    case off
    case eligible(missing: [String])
    case notEligible([String])
    case merged(sha: String)
    case paused(revertPr: Int)
    case notForThisPR(RiskPRKind)

    private enum Keys: String, CodingKey { case state, missing, reasons, sha, revertPr, kind }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .state) {
        case "off": self = .off
        case "eligible": self = .eligible(missing: try c.decodeIfPresent([String].self, forKey: .missing) ?? [])
        case "notEligible": self = .notEligible(try c.decodeIfPresent([String].self, forKey: .reasons) ?? [])
        case "merged": self = .merged(sha: try c.decode(String.self, forKey: .sha))
        case "paused": self = .paused(revertPr: try c.decode(Int.self, forKey: .revertPr))
        case "notForThisPR": self = .notForThisPR(try c.decode(RiskPRKind.self, forKey: .kind))
        case let other: throw DecodingError.dataCorruptedError(forKey: .state, in: c, debugDescription: "Unknown auto-merge state \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .off: try c.encode("off", forKey: .state)
        case .eligible(let missing): try c.encode("eligible", forKey: .state); try c.encode(missing, forKey: .missing)
        case .notEligible(let reasons): try c.encode("notEligible", forKey: .state); try c.encode(reasons, forKey: .reasons)
        case .merged(let sha): try c.encode("merged", forKey: .state); try c.encode(sha, forKey: .sha)
        case .paused(let pr): try c.encode("paused", forKey: .state); try c.encode(pr, forKey: .revertPr)
        case .notForThisPR(let kind): try c.encode("notForThisPR", forKey: .state); try c.encode(kind, forKey: .kind)
        }
    }
}

public enum RiskDecision: String, Codable, Equatable, Sendable, CaseIterable {
    case merged
    case eligibleWaiting = "eligible-waiting"
    case notEligible = "not-eligible"
    case off
    case paused
    case notApplicable = "not-applicable"
}

/// A blast radius and a door, each with its reasons.
public struct RiskRating: Codable, Equatable, Sendable {
    public var radius: Rated<Radius>
    public var door: Rated<Door>
    public init(radius: Rated<Radius>, door: Rated<Door>) { self.radius = radius; self.door = door }
}

/// Everything known about one PR at one head commit.
public struct RiskEvaluation: Codable, Equatable, Sendable {
    public var repo: String
    public var pr: Int
    public var head: String
    public var base: String
    public var signals: RiskSignals
    public var importers: ImporterCount
    public var rule: RiskRating
    public var judge: JudgeStatus
    public var final: RiskRating
    public var mergeReaches: MergeReach
    public var autoMerge: AutoMergeRow

    public init(repo: String, pr: Int, head: String, base: String, signals: RiskSignals, importers: ImporterCount,
                rule: RiskRating, judge: JudgeStatus, final: RiskRating, mergeReaches: MergeReach, autoMerge: AutoMergeRow) {
        self.repo = repo; self.pr = pr; self.head = head; self.base = base; self.signals = signals; self.importers = importers
        self.rule = rule; self.judge = judge; self.final = final; self.mergeReaches = mergeReaches; self.autoMerge = autoMerge
    }
}

/// Rounds up to a whole second, since the state files keep whole seconds. Rounding up keeps a pause
/// from starting earlier than it did, so a resume that came before it stays before it.
func wholeSecondUp(_ d: Date) -> Date { Date(timeIntervalSince1970: d.timeIntervalSince1970.rounded(.up)) }

/// Auto-merge paused for a repo after PR `pr` was reverted by `revertPr`.
/// `at` keeps whole seconds so a pause reads back from risk-state.json exactly as it was saved.
public struct RiskPause: Codable, Equatable, Sendable {
    public var at: Date { didSet { if at != wholeSecondUp(at) { at = wholeSecondUp(at) } } }
    public var pr: Int
    public var revertPr: Int
    public init(at: Date, pr: Int, revertPr: Int) { self.at = wholeSecondUp(at); self.pr = pr; self.revertPr = revertPr }

    private enum Keys: String, CodingKey { case at, pr, revertPr }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(at: try c.decode(Date.self, forKey: .at), pr: try c.decode(Int.self, forKey: .pr), revertPr: try c.decode(Int.self, forKey: .revertPr))
    }
}

/// A pause holds until someone resumes after it started. `at` is already whole seconds,
/// so the answer is the same before and after the state is saved and read back.
public func pauseActive(_ p: RiskPause?, resumedAt: Date?) -> Bool {
    guard let p else { return false }
    guard let resumedAt else { return true }
    return resumedAt < p.at
}

/// The risk comment posted on a PR, so it is edited rather than posted again.
public struct RiskComment: Codable, Equatable, Sendable {
    public var id: Int
    public var bodyHash: String
    public var head: String
    public init(id: Int, bodyHash: String, head: String) { self.id = id; self.bodyHash = bodyHash; self.head = head }
}

/// risk-state.json. Every field is optional on disk so `{}` reads as an empty state.
public struct RiskState: Codable, Equatable, Sendable {
    /// Repo → pause.
    public var pauses: [String: RiskPause]
    /// PR URL → the comment posted on it.
    public var comments: [String: RiskComment]
    /// Judge cache key → result.
    public var judgeCache: [String: JudgeStatus]
    /// PR URL → head commit after the branch was last updated from its base.
    public var branchUpdated: [String: String]

    public init(pauses: [String: RiskPause] = [:], comments: [String: RiskComment] = [:],
                judgeCache: [String: JudgeStatus] = [:], branchUpdated: [String: String] = [:]) {
        self.pauses = pauses; self.comments = comments; self.judgeCache = judgeCache; self.branchUpdated = branchUpdated
    }

    private enum Keys: String, CodingKey { case pauses, comments, judgeCache, branchUpdated }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        pauses = try c.decodeIfPresent([String: RiskPause].self, forKey: .pauses) ?? [:]
        comments = try c.decodeIfPresent([String: RiskComment].self, forKey: .comments) ?? [:]
        judgeCache = try c.decodeIfPresent([String: JudgeStatus].self, forKey: .judgeCache) ?? [:]
        branchUpdated = try c.decodeIfPresent([String: String].self, forKey: .branchUpdated) ?? [:]
    }
}

/// auto-merge-locks.json: repo → why auto-merge is locked there.
public typealias AutoMergeLocks = [String: String]

/// A radius and door without reasons, as a log line keeps them.
public struct RiskLogRating: Codable, Equatable, Sendable {
    public var radius: Radius
    public var door: Door
    public init(radius: Radius, door: Door) { self.radius = radius; self.door = door }
}

public struct RiskLogJudge: Codable, Equatable, Sendable {
    public var status: String
    public var provider: String?
    public var model: String?
    public var radius: Radius?
    public var door: Door?
    public var cacheHit: Bool
    public init(status: String, provider: String? = nil, model: String? = nil, radius: Radius? = nil, door: Door? = nil, cacheHit: Bool = false) {
        self.status = status; self.provider = provider; self.model = model; self.radius = radius; self.door = door; self.cacheHit = cacheHit
    }
}

public struct RiskLogChecks: Codable, Equatable, Sendable {
    public var count: Int
    public var state: String
    public init(count: Int, state: String) { self.count = count; self.state = state }
}

/// One line of risk-log.jsonl: one decision about one PR at one head.
public struct RiskLogLine: Codable, Equatable, Sendable {
    public var at: Date
    public var card: String
    public var repo: String
    public var pr: Int
    public var title: String
    public var head: String
    public var base: String
    public var rulesVersion: String
    public var kinds: [FileKind]
    public var hardBlocks: [String]
    public var rule: RiskLogRating
    public var judge: RiskLogJudge
    public var final: RiskLogRating
    public var reviewEffort: DiffEffort
    public var mergeReaches: MergeReach
    public var checks: RiskLogChecks
    public var decision: RiskDecision
    public var reasons: [String]
    public var mergeSha: String?

    public init(at: Date, card: String, repo: String, pr: Int, title: String, head: String, base: String,
                rulesVersion: String = RISK_RULES_VERSION, kinds: [FileKind], hardBlocks: [String], rule: RiskLogRating,
                judge: RiskLogJudge, final: RiskLogRating, reviewEffort: DiffEffort, mergeReaches: MergeReach,
                checks: RiskLogChecks, decision: RiskDecision, reasons: [String], mergeSha: String? = nil) {
        self.at = at; self.card = card; self.repo = repo; self.pr = pr; self.title = title; self.head = head; self.base = base
        self.rulesVersion = rulesVersion; self.kinds = kinds; self.hardBlocks = hardBlocks; self.rule = rule; self.judge = judge
        self.final = final; self.reviewEffort = reviewEffort; self.mergeReaches = mergeReaches; self.checks = checks
        self.decision = decision; self.reasons = reasons; self.mergeSha = mergeSha
    }
}
