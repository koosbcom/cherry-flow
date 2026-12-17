import Foundation

// CF-381: the Node dispatcher's lib/riskHook.mjs behind a scorer protocol. cherry-risk rates a PR's head; the engine merges only
// when the rating says merge, the gate confirms it for that exact head, and that head is still the PR's head. While a rating says
// eligible-waiting the card waits quietly, rated again at most every 5 minutes or when the head moves, and after six such waits
// the owner is asked. Without the cherry-risk binary the engine logs one line and merges by dispatcher.json's auto-merge rules,
// as the Node dispatcher did before the hook. Text written here goes to cards and logs and stays English.

/// What cherry-risk said about one commit of a PR, from the JSON line it prints.
public struct RiskVerdict: Codable, Equatable, Sendable {
    /// The commit it rated.
    public var head: String
    /// eligible, eligible-waiting, not-eligible, merged...
    public var decision: String
    /// merge or updatedBranch when cherry-risk wants the dispatcher to act; nil otherwise.
    public var action: String?
    /// The line for the card: why it merges, waits or is not eligible.
    public var cardText: String
    public init(head: String, decision: String, action: String? = nil, cardText: String = "") {
        self.head = head; self.decision = decision; self.action = action; self.cardText = cardText
    }
}

/// What cherry-risk needs besides the PR and head: the card, the kind of PR and whether the owner rule lets the repo auto-merge.
public struct RiskTarget: Equatable, Sendable {
    public var pr: String
    public var card: String
    /// task, feature, stage or promote.
    public var kind: String
    public var allowed: Bool
    public var worktree: String?
    /// The verifier pick as provider:model[:effort].
    public var judge: String?
    public init(pr: String, card: String, kind: String = "task", allowed: Bool = false, worktree: String? = nil, judge: String? = nil) {
        self.pr = pr; self.card = card; self.kind = kind; self.allowed = allowed; self.worktree = worktree; self.judge = judge
    }
}

public protocol RiskScorer: Sendable {
    /// Rates the PR at `head` and returns the verdict, with the commit it actually rated.
    func refresh(pr: String, head: String) async throws -> RiskVerdict
    /// True only when cherry-risk says merge for this exact head.
    func gate(pr: String, head: String) async throws -> Bool
    /// Tells cherry-risk the PR merged at the head last gated. Its errors are its own: they never stop the card.
    func merged(pr: String) async
    /// The card context for a PR, given before every call about it.
    func target(_ target: RiskTarget)
}

public extension RiskScorer {
    func target(_ target: RiskTarget) {}
}

public enum RiskScorerError: Error, Equatable, CustomStringConvertible {
    case failed(String)
    public var description: String { switch self { case .failed(let why): why } }
}

/// cherry-risk run through a CommandRunner. It reads the context of each PR from `target(_:)`.
public final class CherryRiskCLI: RiskScorer, @unchecked Sendable {
    /// Where the installed app keeps it.
    public static var defaultBinary: URL {
        defaultHome.appendingPathComponent("Applications/Cherry Flow.app/Contents/MacOS/cherry-risk")
    }
    public static let fallbackJudge = "claude:claude-sonnet-5-5"

    public let binary: URL
    public let dir: URL
    let runner: any CommandRunner
    private let lock = NSLock()
    private var targets: [String: RiskTarget] = [:]
    private var gated: [String: String] = [:]

    public init(binary: URL = CherryRiskCLI.defaultBinary, dir: URL, runner: any CommandRunner) {
        self.binary = binary; self.dir = dir; self.runner = runner
    }

    /// The CLI when its binary exists, else nil.
    public static func installed(binary: URL = CherryRiskCLI.defaultBinary, dir: URL, runner: any CommandRunner) -> CherryRiskCLI? {
        FileManager.default.isExecutableFile(atPath: binary.path) ? CherryRiskCLI(binary: binary, dir: dir, runner: runner) : nil
    }

    public func target(_ target: RiskTarget) { lock.withLock { targets[target.pr] = target } }

    func args(_ mode: String, pr: String, head: String) -> [String] {
        let t = lock.withLock { targets[pr] } ?? RiskTarget(pr: pr, card: "")
        var a = [binary.path, mode, "--dir", dir.path, "--card", t.card, "--pr", pr, "--kind", t.kind]
        if let j = t.judge { a += ["--judge", j] }
        a += ["--fallback-judge", Self.fallbackJudge]
        if let w = t.worktree { a += ["--worktree", w] }
        if !head.isEmpty { a += ["--verified-head", head] }
        if mode == "gate" { a += ["--allowed", String(t.allowed)] }
        return a
    }

    /// Runs cherry-risk and returns its last JSON line; throws with its own error text.
    func call(_ args: [String]) throws -> [String: Any] {
        let r = runner.run(args, in: dir)
        let last = r.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? ""
        let json = (try? JSONSerialization.jsonObject(with: Data(last.utf8))) as? [String: Any]
        if r.status != 0 || json == nil || json?["error"] != nil {
            let why = (json?["error"] as? String) ?? r.err.split(separator: "\n").first.map(String.init) ?? "exit \(r.status)"
            throw RiskScorerError.failed("cherry-risk \(args.dropFirst().first ?? "") failed: \(why.isEmpty ? "exit \(r.status)" : why)")
        }
        return json ?? [:]
    }

    static func verdict(_ json: [String: Any], head: String) -> RiskVerdict {
        RiskVerdict(head: json["head"] as? String ?? head, decision: json["decision"] as? String ?? "",
                    action: json["action"] as? String, cardText: json["cardText"] as? String ?? "")
    }

    public func refresh(pr: String, head: String) async throws -> RiskVerdict {
        Self.verdict(try call(args("refresh", pr: pr, head: head)), head: head)
    }

    public func gate(pr: String, head: String) async throws -> Bool {
        let v = Self.verdict(try call(args("gate", pr: pr, head: head)), head: head)
        guard v.action == "merge", v.head == head else { return false }
        lock.withLock { gated[pr] = head }
        return true
    }

    public func merged(pr: String) async {
        guard let head = lock.withLock({ gated.removeValue(forKey: pr) }) else { return }
        let card = lock.withLock { targets[pr]?.card } ?? ""
        // gh merge gives no merge commit back; cherry-risk takes the head, as the Node hook does then.
        _ = try? call([binary.path, "merged", "--dir", dir.path, "--card", card, "--pr", pr, "--head", head, "--merge-sha", head])
    }
}

/// What the engine keeps of the last rating of a card's PR.
public struct DispatcherRiskMemo: Codable, Equatable, Sendable {
    public var verdict: RiskVerdict
    public var at: Date
    /// The card's verified head when it was rated: a new one is rated again at once.
    public var verifiedHead: String?
    /// eligible-waiting ratings in a row.
    public var waits: Int
    /// The gate step already acted on this rating, so it is not counted or gated again.
    public var used: Bool
}

/// What the gate step leaves the caller to do.
enum RiskOutcome: Equatable {
    case merged, waiting
    /// Ask the owner, with this text after the ask.
    case ask(String)
}

extension DispatcherEngine {
    /// eligible-waiting ratings that wait quietly before the owner is asked (decided 2026-12-16 for the Node hook).
    static let maxQuietWaits = 6
    static let riskRefreshMinutes = 5.0

    /// Attaches cherry-risk when its binary exists. When it is missing: one log line, and merges follow dispatcher.json.
    public mutating func attachRisk(binary: URL = CherryRiskCLI.defaultBinary, dir: URL, runner: any CommandRunner) {
        risk = CherryRiskCLI.installed(binary: binary, dir: dir, runner: runner)
        if risk == nil {
            emit(DispatcherEvent(t: now, warn: "cherry-risk not found at \(binary.path); merging by dispatcher.json's auto-merge rules"))
        }
    }

    /// Dry runs never call cherry-risk: refresh writes PR comments.
    var riskScorer: (any RiskScorer)? { dry ? nil : risk }

    func riskTarget(_ id: String, _ s: DispatcherCardRecord) -> RiskTarget {
        let rc = repoSettings(of: s)
        let kind = s.base?.hasPrefix("feature/") == true ? "feature" : s.stage != nil ? "stage" : s.promote != nil ? "promote" : "task"
        // What the owner rule is asked about: the most permissive setting a repo could have.
        let allowed = DispatcherCore.autoMergeAllowed(s.repo, DispatcherRepoRules(level: .a, autoMerge: true, mergeOnGreen: false), policy: config.autoMergePolicy)
        let judge = rc.verifier.map { [$0.provider, $0.model, $0.effort].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":") }
        let worktree = s.worktree ?? rc.localPath.map { "\($0)-dsp-\(s.shortLink)" }
        return RiskTarget(pr: s.pr ?? "", card: id, kind: kind, allowed: allowed, worktree: worktree, judge: judge)
    }

    func riskDue(_ memo: DispatcherRiskMemo?, verifiedHead: String?) -> Bool {
        guard let memo else { return true }
        return minutes(since: memo.at) >= Self.riskRefreshMinutes || memo.verifiedHead != verifiedHead
    }

    func rate(_ scorer: any RiskScorer, _ s: inout DispatcherCardRecord, head: String) async throws {
        let v = try await scorer.refresh(pr: s.pr ?? "", head: head)
        s.risk = DispatcherRiskMemo(verdict: v, at: now, verifiedHead: s.verifiedHead, waits: s.risk?.waits ?? 0, used: false)
    }

    /// Node's riskHook.tick: keeps the rating of every open PR fresh, at most every 5 minutes, sooner on a new verified head.
    mutating func riskTick() async {
        guard let scorer = riskScorer else { return }
        for id in state.cards.keys.sorted() {
            guard var s = state.cards[id], s.pr != nil, s.phase != .done, s.phase != .stopped,
                  riskDue(s.risk, verifiedHead: s.verifiedHead) else { continue }
            scorer.target(riskTarget(id, s))
            do { try await rate(scorer, &s, head: s.verifiedHead ?? s.head ?? "") }
            catch { emit(DispatcherEvent(t: now, card: s.shortLink, warn: "risk refresh failed: \(Self.message(error))")); continue }
            state.cards[id] = s
        }
    }

    /// Node's gateAndMerge. A rating of another commit than the PR's head never merges; the next call rates the head again.
    func riskGate(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ pr: PRInfo, _ scorer: any RiskScorer) async throws -> RiskOutcome {
        let url = s.pr ?? "", head = pr.headSha
        scorer.target(riskTarget(card.id, s))
        if s.risk?.verdict.head != head || riskDue(s.risk, verifiedHead: s.verifiedHead) {
            do { try await rate(scorer, &s, head: head) } catch {
                s.risk?.waits = 0
                let why = Self.message(error)
                emit(DispatcherEvent(t: now, card: s.shortLink, warn: "risk refresh failed: \(why)"))
                return .ask("\nNot eligible: \(why)")
            }
        }
        guard var memo = s.risk else { return .waiting }
        let v = memo.verdict
        if memo.used { return v.decision == "eligible-waiting" || v.head != head ? .waiting : .ask("\n" + v.cardText) }
        memo.used = true
        defer { if s.risk != nil { s.risk = memo } }

        if v.head != head {
            note(s.shortLink, "cherry-risk rated \(short(v.head)), the PR head is \(short(head)); rating it again")
            if memo.waits + 1 <= Self.maxQuietWaits { memo.waits += 1; return .waiting }
            memo.waits = 0
            return .ask("\nNot eligible: cherry-risk keeps rating \(short(v.head)), not the PR head \(short(head))")
        }
        if v.action == "updatedBranch" {
            memo.waits = 0
            try await say(card, "Branch updated from \(s.base ?? "the base") for auto-merge; re-verifying the new head.")
            return .waiting
        }
        if v.action == "merge" {
            memo.waits = 0
            let ok: Bool
            do { ok = try await scorer.gate(pr: url, head: head) } catch {
                let why = Self.message(error)
                emit(DispatcherEvent(t: now, card: s.shortLink, warn: "risk gate failed: \(why)"))
                return .ask("\nNot eligible: \(why)")
            }
            guard ok else { return .ask("\n" + v.cardText) }
            let method: MergeMethod = repoSettings(of: s).rules.mergeOnGreen ? .merge : .squash
            do { _ = try await act("MERGE \(url) @ \(short(head))") { try await gh.merge(url, head: head, method: method) } } catch {
                // GitHub refused (the head moved): rate the PR again, never retry at a new commit.
                let why = Self.message(error).split(separator: "\n").first.map(String.init) ?? "unknown error"
                emit(DispatcherEvent(t: now, card: s.shortLink, warn: "risk merge refused: \(why)"))
                memo.used = false
                try? await rate(scorer, &s, head: head)
                if let fresh = s.risk { memo = fresh; memo.used = true }
                return .ask("\nNot eligible: merge refused by GitHub (\(why)); head \(short(head)) no longer the rated commit")
            }
            if !dry { await scorer.merged(pr: url) }
            s.risk = nil
            try await finish(&card, &s, v.cardText.isEmpty ? "Verifier PASS; cherry-risk rated \(short(head)) eligible. Merged \(url) at \(short(head))." : v.cardText)
            return .merged
        }
        if v.decision == "eligible-waiting" {
            if memo.waits + 1 <= Self.maxQuietWaits { memo.waits += 1; return .waiting }
            memo.waits = 0
            return .ask("\n" + v.cardText)
        }
        memo.waits = 0
        return .ask("\n" + v.cardText)
    }
}
