import Foundation

// CF-374: the Swift dispatcher's engine, port of the first half of the Node dispatcher's lib/engine.mjs: groom, builder start,
// CI wait and nudges, plus the part of the ask that hands an answer back (an answer, an exact "retry", a PR into another base
// that was merged by hand). One tick reads the board, moves every tracked card one step, grooms To Do and starts Ready cards up
// to each business's WIP.
// CF-379 adds verify, send-back, the decider, override, merge and the provider switch as `extension DispatcherEngine` in
// DispatcherEngine+Verify.swift, +Merge.swift and +Providers.swift; their phases are in `DispatcherEngine.steps`. Names follow the Node ones. No business, repo or person
// is named here: title prefixes, WIP, picks and the owner's name all come from dispatcher.json.

/// A card's place in the dispatcher's flow. A struct, not an enum, so later parts can add phases in their own files.
public struct DispatcherPhase: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ raw: String) { rawValue = raw }
    public var description: String { rawValue }

    public static let starting = Self("starting"), building = Self("building"), ci = Self("ci"), verifying = Self("verifying")
    public static let deciding = Self("deciding"), asking = Self("asking"), waiting = Self("waiting"), approval = Self("approval")
    public static let done = Self("done"), stopped = Self("stopped")
    /// Set by a step that ends tracking without a trace (a start retried by the owner): the tick drops the record.
    static let forgotten = Self("forgotten")
    /// The phases that take one of the business's WIP slots.
    public static let active: Set<DispatcherPhase> = [.starting, .building, .ci, .verifying, .deciding]
}

/// Where an answer goes once the owner (or later the decider) gives it.
public struct DispatcherResume: Codable, Equatable, Sendable {
    public var to: DispatcherPhase
    /// A thread's open request the answer is for.
    public var thread: String?
    public var requestId: String?
    /// A PR into another base than the repo's: the card closes once it shows merged (CF-336).
    public var baseWatch: String?
    /// The ask came from a CI that stayed red.
    public var ci: Bool?
    /// The decider's one last round after the send-back cap: its answer leaves the builder one more send-back.
    public var extraRound: Bool?
    /// CF-380: the ask is about a review ledger (converge): "drop F<n>" in the answer drops findings.
    public var review: Bool?
    public init(to: DispatcherPhase, thread: String? = nil, requestId: String? = nil, baseWatch: String? = nil, ci: Bool? = nil, extraRound: Bool? = nil,
                review: Bool? = nil) {
        self.to = to; self.thread = thread; self.requestId = requestId; self.baseWatch = baseWatch; self.ci = ci; self.extraRound = extraRound
        self.review = review
    }
}

/// A decider thread at work on one question: what it was asked and where its answer goes.
public struct DispatcherDecision: Codable, Equatable, Sendable {
    public var thread: String
    public var ask: String
    public var resume: DispatcherResume
    /// question, stuck or ci-stuck.
    public var kind: String
    public var findings: String
}

/// A builder thread being moved to another provider after its own ran out. `done`: T3 took the switch.
public struct DispatcherSwitch: Codable, Equatable, Sendable {
    public var thread: String
    public var from: String
    public var provider: String
    public var model: String
    public var effort: String?
    public var done: Bool?
}

/// A dependency block the dispatcher checks itself: a PR merged, mergeable, or approved by someone on its current head.
public struct DispatcherWait: Codable, Equatable, Sendable {
    public var pr: String
    /// merged, approved or mergeable.
    public var needs: String
    public var by: String?
    public var since: Date
    public var checkedAt: Date
    public var text: String
    public var nudged = false
    /// A wait on a merge only the owner can do.
    public var own = false
}

/// What the dispatcher keeps for a card it started. Saved before the builder starts, so a crash never starts a second one.
public struct DispatcherCardRecord: Codable, Equatable, Sendable {
    public var shortLink: String
    public var business: String?
    public var repo: String
    public var startedAt: Date
    /// Empty until the record enters its first phase.
    public var phase = DispatcherPhase("")
    public var phaseAt: Date
    public var agedAt: Date?
    public var nudges = 0
    public var sendBacks = 0
    public var blocked = 0
    public var ciFixes = 0
    public var errors = 0
    /// Providers that wrote code on this card; kept only when fallbacks are on.
    public var authors: Array<String>?
    /// The feature branch the card's PR goes into, from its `Base:` line.
    public var base: String?
    public var stage: String?
    public var promote: String?
    /// The builder's worktree, kept when the card must build a code graph there.
    public var worktree: String?
    /// What the card froze from the overrides when it started.
    public var settings: JSONObject = [:]
    public var builder: String?
    public var verifier: String?
    public var pr: String?
    public var head: String?
    public var verifiedHead: String?
    public var resume: DispatcherResume?
    public var askAt: Date?
    public var wait: DispatcherWait?
    /// Threads whose failed first turn was already sent again once.
    public var firstTurnRetried: [String: Bool] = [:]
    public var limitNoted = false
    public var reviewerNoted = false
    public var graphifyNudged = false
    public var decisions: Int?
    public var ciAction: String?
    public var decidedAt: Date?
    public var overrideSeen: Date?
    public var doneAt: Date?
    // CF-379. Optional, so states saved before it still load.
    /// The decider thread at work, while the card is deciding.
    public var decision: DispatcherDecision?
    public var extraRoundUsed: Bool?
    public var reverifies: Int?
    /// The risk level of the last PASS.
    public var level: RiskLevel?
    public var switching: DispatcherSwitch?
    public var switchedAt: Date?
    public var switchFails: Int?
    /// An unknown reset first seen on a thread, so the wait for it ends.
    public var limit: LimitMemory?
    // CF-380, review loops that converge (DispatcherEngine+Review.swift). Optional, so older states still load.
    /// Findings with stable ids (F1, F2, ...).
    public var ledger: Array<DispatcherFinding>?
    /// Reviews read so far: the round number of the last one.
    public var reviews: Int?
    /// fail, pass or override: what came before the builder's next PR report.
    public var lastVerdict: String?
    /// The next review is a confirm review: nothing open, no new finding may block.
    public var confirm: Bool?
    /// The running review is a confirm review.
    public var confirmRun: Bool?
    public var drifts: Int?
    /// Decider rulings on the ledger, capped apart from `decisions`.
    public var rulings: Int?
    /// The builder's F<n> lines, for the next review.
    public var replies: String?
    /// The owner's latest answer on the ledger, binding on the next review.
    public var ownerAnswer: String?
    public var pushNudged: Bool?
    public var followups: Array<String>?
    // CF-380, stage and promote cards (DispatcherEngine+Stages.swift).
    /// The commits the owner approved on this stage.
    public var approvedPins: Array<String>?
    /// The commits a prod stage was given to deploy.
    public var givenPins: Array<String>?
    public var pinsAsk: DispatcherPinsAsk?
    public var shipAnyway: DispatcherShipAnyway?
    /// The card that merges the base into the feature branch, made when the promote PR conflicts.
    public var mergeCard: String?
    /// CF-381: the last cherry-risk rating of the card's PR.
    public var risk: DispatcherRiskMemo?

    public init(shortLink: String, business: String?, repo: String, startedAt: Date) {
        self.shortLink = shortLink; self.business = business; self.repo = repo; self.startedAt = startedAt; phaseAt = startedAt
    }
}

/// One open question the groomer was asked, with the card line it replaces once decided.
public struct DispatcherGroomQuestion: Codable, Equatable, Sendable {
    public var line: String
    public var question: String
}

/// A To Do card on its way to Ready: a groomer thread deciding its questions, an escalation, or a wait on deps or access.
public struct DispatcherGroomRecord: Codable, Equatable, Sendable {
    /// deciding or escalated; nil while the card only waits.
    public var phase: String?
    public var thread: String?
    public var questions: Array<DispatcherGroomQuestion>?
    public var phaseAt: Date?
    public var retried = false
    public var failedAt: Date?
    /// The owner was told there is no decider for this repo.
    public var noted = false
    /// The unmet dependencies last logged.
    public var waiting: String?
    /// The missing access last logged, as the digest card lists it.
    public var access: String?
    public var name: String?
    public var askAt: Date?
    public var escalated: Array<DispatcherGroomQuestion>?
    public init() {}
}

/// The day the access digest was last posted, and what it said.
public struct DispatcherAccessDigest: Codable, Equatable, Sendable {
    public var day: String
    public var body: String
}

/// Everything the dispatcher saves between ticks.
public struct DispatcherState: Codable, Equatable, Sendable {
    public var cards: [String: DispatcherCardRecord] = [:]
    public var groom: [String: DispatcherGroomRecord] = [:]
    public var accessDigest: DispatcherAccessDigest?
    /// Provider -> until when it is out of usage.
    public var depleted: [String: Date] = [:]
    /// CF-380: the T3 version the self-test refused, once the owner was told; nil while T3 is supported.
    public var t3Unsupported: String?
    public init() {}

    static func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .millisecondsSince1970; return d }
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
}

/// One line of the event log, with the keys the Node dispatcher's events.jsonl uses: `{t, card, from, to}` for a phase change,
/// `{t, act, dry}` for an action, `{t, card, note}`, `{t, card, warn}`, `{t, error}`.
public struct DispatcherEvent: Equatable, Sendable {
    public var t: Date
    public var card: String?
    public var from: String?
    public var to: String?
    public var act: String?
    public var dry: Bool?
    public var note: String?
    public var graphify: String?
    public var warn: String?
    public var error: String?
    public init(t: Date, card: String? = nil, from: String? = nil, to: String? = nil, act: String? = nil, dry: Bool? = nil,
                note: String? = nil, graphify: String? = nil, warn: String? = nil, error: String? = nil) {
        self.t = t; self.card = card; self.from = from; self.to = to; self.act = act; self.dry = dry
        self.note = note; self.graphify = graphify; self.warn = warn; self.error = error
    }

    /// The event as one JSON line, keys in the order Node writes them.
    public var jsonLine: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func q(_ s: String) -> String {
            let e = JSONEncoder(); e.outputFormatting = [.withoutEscapingSlashes]
            return (try? e.encode(s)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        }
        var parts = ["\"t\":\(q(f.string(from: t)))"]
        let fields: KeyValuePairs<String, String?> = ["card": card, "from": from, "to": to, "act": act]
        for (k, v) in fields { if let v { parts.append("\"\(k)\":\(q(v))") } }
        if let dry { parts.append("\"dry\":\(dry)") }
        let rest: KeyValuePairs<String, String?> = ["note": note, "graphify": graphify, "warn": warn, "error": error]
        for (k, v) in rest { if let v { parts.append("\"\(k)\":\(q(v))") } }
        return "{" + parts.joined(separator: ",") + "}"
    }
}

/// The prompts the engine fills: the owner's files when they exist, else the neutral defaults (CF-362).
public struct DispatcherPromptBook: Sendable {
    public var overridesDir: URL?
    public init(overridesDir: URL? = nil) { self.overridesDir = overridesDir }
    public func text(_ role: String, _ vars: [String: String]) throws -> String {
        try DispatcherPrompts.prompt(role: role, vars: vars, overridesDir: overridesDir)
    }
}

public enum DispatcherEngineError: Error, Equatable, CustomStringConvertible {
    /// The config must not run.
    case config(String)
    /// The saved state could not be read.
    case state(String)
    public var description: String {
        switch self {
        case .config(let why): "dispatcher.json refused: \(why)"
        case .state(let why): "dispatcher state unreadable: \(why)"
        }
    }
}

/// A repo's settings as one card uses them: config with what the card froze on top (Node's `rcOf`), or what a card would use
/// now (`rcFor`).
struct CardRepo {
    var t3Project: String?
    var baseBranch: String?
    var localPath: String?
    var worktree: String?
    var builder: DispatcherPick?
    var verifier: DispatcherPick?
    var decider: DispatcherPick?
    var requireCi: JSONValue?
    var rules: DispatcherRepoRules
    var mergeGate: String?
    var maxReverifies: Int?
    var maxRulings: Int
    var converge: Bool
    var repoRules: String?
    var verifierRules: String?
    var graphify: Bool
    var fallbacks: FallbackSettings?

    init(_ rc: JSONObject, waitMinutes: Int) {
        func pick(_ v: JSONValue?) -> DispatcherPick? {
            guard let v, v.truthy, let p = v["provider"]?.string else { return nil }
            return DispatcherPick(provider: p, model: v["model"]?.string ?? "", effort: v["effort"]?.string, authority: v["authority"]?.string)
        }
        func picks(_ v: JSONValue?) -> Array<T3Pick> {
            guard case .array(let a)? = v else { return [] }
            return a.compactMap { pick($0)?.t3 }
        }
        t3Project = rc["t3Project"]?.string; baseBranch = rc["baseBranch"]?.string; localPath = rc["localPath"]?.string
        worktree = rc["worktree"]?.string
        builder = pick(rc["builder"]); verifier = pick(rc["verifier"]); decider = pick(rc["decider"])
        requireCi = rc["requireCi"]
        rules = DispatcherRepoRules(level: rc["level"]?.string.flatMap(RiskLevel.init(rawValue:)), autoMerge: rc["autoMerge"] == .bool(true),
                                    mergeOnGreen: rc["mergeOnGreen"] == .bool(true))
        mergeGate = rc["mergeGate"]?.string
        if case .number(let n)? = rc["maxReverifies"] { maxReverifies = Int(n) }
        if case .number(let n)? = rc["maxRulings"] { maxRulings = Int(n) } else { maxRulings = 4 }
        converge = rc["converge"]?.truthy ?? false
        repoRules = rc["repoRules"]?.string; verifierRules = rc["verifierRules"]?.string
        graphify = rc["graphify"]?.truthy ?? false
        if let f = rc["fallbacks"], f.truthy {
            fallbacks = FallbackSettings(waitMinutes: waitMinutes, builder: picks(f["builder"]), verifier: picks(f["verifier"]), decider: picks(f["decider"]))
        }
    }

    /// The picks providers choose from; nil without a builder and a verifier.
    var roles: ProviderRoles? {
        guard let builder, let verifier else { return nil }
        return ProviderRoles(builder: builder.t3, verifier: verifier.t3, decider: decider?.t3, fallbacks: fallbacks)
    }
}

public struct DispatcherEngine: Sendable {
    /// One phase's work on a tick. The record is the card's own copy; the tick writes it back.
    public typealias Step = @Sendable (inout DispatcherEngine, inout BoardCard, inout DispatcherCardRecord) async throws -> Void

    /// What each phase does on a tick. A later part adds its phases here, each calling a method of its own extension;
    /// a phase with no step yet waits.
    static let steps: [DispatcherPhase: Step] = [
        .starting: { e, c, s in try await e.starting(&c, &s) },
        .building: { e, c, s in try await e.building(&c, &s) },
        .ci: { e, c, s in try await e.ci(&c, &s) },
        .asking: { e, c, s in try await e.asking(&c, &s) },
        .waiting: { e, c, s in try await e.waiting(&c, &s) },
        .verifying: { e, c, s in try await e.verifying(&c, &s) },
        .deciding: { e, c, s in try await e.deciding(&c, &s) },
        .approval: { e, c, s in try await e.approval(&c, &s) },
    ]

    public let board: any DispatcherBoard
    public let t3: any T3Threads
    public let gh: any GitHubPRs
    public let access: any AccessCheck
    public let config: DispatcherConfig
    public let store: any StateStore
    public let prompts: DispatcherPromptBook
    public let clock: any Clock
    public let log: @Sendable (DispatcherEvent) -> Void
    /// CF-380: values that never reach an event or a card comment (tokens, Keychain item names); each becomes `••••`.
    public let secrets: Array<String>
    /// CF-380: tells the owner something outside the board, once per cause (an untested T3 version).
    public let notify: @Sendable (String) -> Void
    /// CF-380: set by the tick while T3's self-test refuses its version: no new thread starts.
    var startsStopped: String?
    public internal(set) var state: DispatcherState
    /// cherry-risk (CF-381); nil without the binary: merges then follow dispatcher.json's auto-merge rules. See `attachRisk`.
    public var risk: (any RiskScorer)?
    /// The config in the shape the settings merge reads.
    let shape: JSONObject

    /// Refuses a config that must not run, a repo whose builder and verifier would share a provider among them.
    public init(board: any DispatcherBoard, t3: any T3Threads, gh: any GitHubPRs, access: any AccessCheck, config: DispatcherConfig,
                state: any StateStore, prompts: DispatcherPromptBook, clock: any Clock, log: @escaping @Sendable (DispatcherEvent) -> Void,
                secrets: Array<String> = [], notify: @escaping @Sendable (String) -> Void = { _ in }) throws {
        if let why = config.problem() { throw DispatcherEngineError.config(why) }
        for repo in config.repos.keys.sorted() {
            for business in Array<String?>([nil]) + config.businesses.keys.sorted().map(Optional.some) {
                let s = config.settings(repo: repo, business: business)
                if let b = s.builder["provider"]?.string, b == s.verifier["provider"]?.string {
                    throw DispatcherEngineError.config("\(repo): builder and verifier must use different providers (both \(b))")
                }
            }
        }
        self.board = board; self.t3 = t3; self.gh = gh; self.access = access; self.config = config; self.store = state
        self.prompts = prompts; self.clock = clock; self.log = log
        self.secrets = secrets.filter { !$0.isEmpty }; self.notify = notify
        shape = config.nodeShape
        do {
            if let data = try state.load() { self.state = try DispatcherState.decoder().decode(DispatcherState.self, from: data) } else { self.state = DispatcherState() }
        } catch { throw DispatcherEngineError.state(Self.message(error)) }
    }

    /// CF-380: what the engine must never write out: the values of the environment's tokens (GH_TOKEN, GITHUB_TOKEN and any
    /// *_TOKEN, *_SECRET, *_PASSWORD or *_API_KEY), plus `extra` (the T3 token, Keychain item names). Values under 4 characters
    /// are left out, so a stray "1" never masks every digit.
    public static func secrets(environment: [String: String], extra: Array<String> = []) -> Array<String> {
        let named = JSRegex(#"(^|_)(TOKEN|SECRET|PASSWORD|API_KEY)$"#, "i")
        let fromEnv = environment.filter { named.test($0.key) }.map(\.value)
        return Array(Set((fromEnv + extra).filter { $0.count >= 4 })).sorted()
    }

    // MARK: Basics

    var now: Date { clock.now }
    /// Shadow mode and dryRun log every action and write nothing.
    var dry: Bool { config.dryRun == true || config.mode == .shadow }
    /// The person cards wait on, as asks and comments name them.
    var owner: String { config.owner ?? "Owner" }
    var maxBlocked: Int { config.maxBlocked ?? 3 }
    var maxCiFixes: Int { config.maxCiFixes ?? 3 }
    var maxErrors: Int { config.maxErrors ?? 3 }
    var maxSendBacks: Int { config.maxSendBacks ?? 2 }
    var maxDecisions: Int { config.maxDecisions ?? 3 }
    var maxPhaseMinutes: Int { config.maxPhaseMinutes ?? 120 }
    var ciWaitMinutes: Int { config.ciWaitMinutes ?? 60 }
    var waitCheckMinutes: Int { config.waitCheckMinutes ?? 30 }
    var staleWaitBusinessDays: Int { config.staleWaitBusinessDays ?? 3 }
    var today: String { let f = ISO8601DateFormatter(); f.formatOptions = [.withFullDate]; return f.string(from: now) }

    static func message(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return String(describing: error)
    }
    func minutes(since d: Date?) -> Double { now.timeIntervalSince(d ?? .distantPast) / 60 }
    func short(_ s: String?) -> String { String((s ?? "").prefix(7)) }
    func cardURL(_ id: String) -> String { "cherryflow://card/\(id)" }

    func emit(_ e: DispatcherEvent) { log(secrets.isEmpty ? e : masked(e)) }

    /// CF-380: the text with every secret replaced by `••••`.
    func mask(_ text: String) -> String { secrets.isEmpty ? text : SecretMasker.mask(text, secrets: secrets) }
    func masked(_ e: DispatcherEvent) -> DispatcherEvent {
        var e = e
        let m: (String?) -> String? = { $0.map(mask) }
        e.card = m(e.card); e.from = m(e.from); e.to = m(e.to); e.act = m(e.act); e.note = m(e.note)
        e.graphify = m(e.graphify); e.warn = m(e.warn); e.error = m(e.error)
        return e
    }
    func note(_ card: String, _ text: String) { emit(DispatcherEvent(t: now, card: card, note: text)) }

    mutating func save() {
        do { try store.save(try DispatcherState.encoder().encode(state)) } catch { emit(DispatcherEvent(t: now, error: "save: \(Self.message(error))")) }
    }

    /// Every outside write goes through here: always logged, skipped in dry runs (nil then).
    func act<T>(_ what: String, _ fn: () async throws -> T) async throws -> T? {
        emit(DispatcherEvent(t: now, act: what, dry: dry))
        if dry { return nil }
        return try await fn()
    }

    func say(_ card: BoardCard, _ text: String) async throws {
        let text = mask(text)
        _ = try await act("comment \(card.id): \(text.jsSlice(120))") { try await board.comment(card.id, "Dispatcher | \(text)") }
    }

    func moveTo(_ card: inout BoardCard, _ list: ListKind) async throws {
        if card.list == list { return }
        let id = card.id
        _ = try await act("move \(id) -> \(list.rawValue)") { try await board.move(id, to: list) }
        card.list = list
    }

    /// Labels are cosmetic: a failed one never stops the card.
    func label(_ card: BoardCard, _ name: String) async {
        do { _ = try await act("label \(card.id) \(name)") { try await board.label(card.id, name) } }
        catch { emit(DispatcherEvent(t: now, card: card.id, warn: "label failed: \(Self.message(error))")) }
    }

    func enter(_ s: inout DispatcherCardRecord, _ phase: DispatcherPhase) {
        emit(DispatcherEvent(t: now, card: s.shortLink, from: s.phase.rawValue.isEmpty ? nil : s.phase.rawValue, to: phase.rawValue))
        s.phase = phase; s.phaseAt = now; s.agedAt = nil; s.nudges = 0
    }

    // MARK: Settings and prompts

    func businessOf(_ title: String) -> String? { DispatcherCore.businessOf(title, businesses: config.titleMatchers) }

    /// A card is the dispatcher's when its repo is configured, its title names a business, and the repo takes that business.
    func claimable(_ repo: String?, _ business: String?) -> Bool {
        guard let repo, let business, let rc = config.repos[repo] else { return false }
        return rc.business == nil || rc.business == business
    }

    /// What a new card of this repo and business would use now.
    func repoSettings(_ repo: String, _ business: String?) -> CardRepo {
        var rc = shape["repos"]?[repo]?.object ?? [:]
        for (k, v) in config.settings(repo: repo, business: business).effective.object ?? [:] { rc[k] = v }
        return CardRepo(rc, waitMinutes: config.fallback?.waitMinutes ?? 15)
    }

    /// What a started card uses: config as it is now, with what the card froze on top.
    /// CF-380: a card keeps the repo entry it started with (`settings.added`), used once the repo is gone from dispatcher.json
    /// (Add project… removed it); while the repo is there, the card follows it, as cards of config.json's repos did in Node.
    func repoSettings(of s: DispatcherCardRecord) -> CardRepo {
        var snap = s.settings
        if config.repos[s.repo] != nil { snap["added"] = nil }
        return CardRepo(OverridesMerge.cardRc(shape, s.repo, snap), waitMinutes: config.fallback?.waitMinutes ?? 15)
    }

    func providers() -> DispatcherProviders {
        DispatcherProviders(fallback: config.fallback?.settings, t3: t3, clock: clock, depleted: state.depleted)
    }

    /// A filled prompt; `owner` and `business` are always there for the templates that name them.
    func prompt(_ role: String, _ vars: [String: String] = [:], business: String? = nil) throws -> String {
        var v = vars
        if v["owner"] == nil { v["owner"] = owner }
        if v["business"] == nil { v["business"] = business ?? "" }
        return try prompts.text(role, v)
    }

    /// A repo's own rules, appended to builder and groomer prompts. Repos without them get the template as it is.
    func withRules(_ rc: CardRepo, _ prompt: String) -> String {
        guard let rules = rc.repoRules else { return prompt }
        return "\(prompt)\n\nRules for this repo (they win over the card; if one blocks you, stop and say so in the final line asked for above):\n\(rules)\n"
    }

    func authorityText(_ rc: CardRepo) throws -> String {
        // The decider's `authority` names a prompt: "full" reads authorityFull. Unknown or missing: technical.
        let a = rc.decider?.authority ?? "", named = "authority" + a.prefix(1).uppercased() + a.dropFirst()
        let role = !a.isEmpty && DispatcherPrompts.roles.contains(named) ? named : "authorityTechnical"
        return try prompt(role)
    }

    func vaultLine(_ business: String?) -> String {
        guard let b = business, let vault = config.vaults[b] else { return "" }
        return "\nProject vault: \(vault). Read INDEX.md first and open the notes that bear on this card; they record decisions already made. Do not write to it.\n"
    }

    func graphifyBuild(_ worktree: String, _ on: Bool) -> String {
        guard on, let g = config.graphify else { return "" }
        return "\nCode graph: right after the worktree exists, and again after your last commit, run `\(g.script) \(worktree)` (it builds a local graph of the code, with no model calls). Before grepping or reading files to find your way, ask the graph: `graphify explain <name>`, `graphify callers <name>`, `graphify callees <name>`, `graphify tests <name>`, `graphify path <a> <b>`, run in the worktree. Use it, never install it: never run `graphify claude install`, `graphify codex install`, `graphify hook install` or the hosted graphify MCP, and never commit `graphify-out/`. If the script says graphify is missing or not version \(g.version), end with `RESULT: BLOCKED access: graphify \(g.version)`.\n"
    }

    func graphifyVerify(_ worktree: String, _ on: Bool) -> String {
        guard on, let g = config.graphify else { return "" }
        return "\nCode graph: once the PR is checked out, run `\(g.script) \(worktree)`, then use `graphify callers <name>` and `graphify tests <name>` on what the diff changes to find what it can break. Never install graphify hooks or skills.\n"
    }

    func graphifyOn(_ s: DispatcherCardRecord) -> Bool { config.graphify != nil && repoSettings(of: s).graphify }
    func worktreeOf(_ rc: CardRepo, _ id: String) -> String { "\(rc.localPath ?? "")-dsp-\(id)" }

    /// Decisions already on the card (the owner's comments and decider decisions), so every new thread honours them.
    func decisionsOf(_ card: BoardCard) async -> String {
        guard let all = try? await board.comments(card.id) else { return "unavailable" }
        let lines = all.sorted { $0.date < $1.date }.map(\.text)
            .filter { t in (!JSRegex(#"^\s*Dispatcher \|"#).test(t) && !JSRegex(#"^\s*[^|\n]{2,40} \|"#).test(t)) || JSRegex(#"^\s*Decider \|"#).test(t) }
            .filter { !JSRegex(#"^\s*(re-run|retry|go\b)"#, "i").test($0) }
            .map { "- " + $0.jsReplaceAll(#"\s+"#, with: " ").jsSlice(700) }
        return lines.isEmpty ? "none" : lines.joined(separator: "\n")
    }

    // MARK: The tick

    public mutating func tick() async {
        if config.mode == .off { return }
        await riskTick()
        var cards: Array<BoardCard>
        do { cards = try await board.openCards() } catch {
            emit(DispatcherEvent(t: now, error: "tick: \(Self.message(error))")); return
        }
        await selfTest()

        let order = state.cards.sorted { ($0.value.startedAt, $0.key) < ($1.value.startedAt, $1.key) }.map(\.key)
        for id in order {
            guard var s = state.cards[id] else { continue }
            let at = cards.firstIndex { $0.id == id }
            if s.phase == .stopped, let at, cards[at].list == .ready { state.cards[id] = nil; continue } // moved back to Ready by hand: start fresh
            if s.phase == .done || s.phase == .stopped { continue }
            guard let i = at else {
                note(s.shortLink, "card archived or gone; stop tracking"); enter(&s, .stopped); state.cards[id] = s; save(); continue
            }
            var card = cards[i]
            if card.list == .done || card.list == .discarded {
                note(s.shortLink, "moved to \(card.list.rawValue) by hand; stop tracking"); enter(&s, .stopped); state.cards[id] = s; save(); continue
            }
            do {
                if !(try await override(&card, &s)), let step = Self.steps[s.phase] { try await step(&self, &card, &s) }
                s.errors = 0
            } catch {
                s.errors += 1
                let why = Self.message(error)
                emit(DispatcherEvent(t: now, card: s.shortLink, error: why))
                let waitingOnOwner = s.phase == .asking || s.phase == .approval
                // Asking and approval keep retrying: escalating them would replace the ask that waits. One heads-up comment.
                if s.errors == maxErrors && waitingOnOwner {
                    try? await say(card, "Dispatcher error \(s.errors)x while waiting: \(why.jsSlice(300)). Still retrying.")
                } else if s.errors >= maxErrors && !waitingOnOwner {
                    let to: DispatcherPhase = s.phase == .verifying ? .ci : s.phase == .deciding ? (s.decision?.resume.to ?? .building) : s.phase
                    do { try await needOwner(&card, &s, "Dispatcher error \(s.errors)x in \(s.phase): \(why.jsSlice(300)). Reply anything to retry.", DispatcherResume(to: to)) }
                    catch { emit(DispatcherEvent(t: now, card: s.shortLink, error: "escalate: \(Self.message(error))")) }
                }
            }
            cards[i] = card
            state.cards[id] = s.phase == .forgotten ? nil : s
            save()
        }

        do { try await groom(&cards) } catch { emit(DispatcherEvent(t: now, error: "groom: \(Self.message(error))")) }
        save()

        for i in cards.indices where startsStopped == nil && cards[i].list == .ready && state.cards[cards[i].id] == nil
            && claimable(DispatcherCore.repoOf(cards[i].desc), businessOf(cards[i].title)) {
            let b = businessOf(cards[i].title)
            let running = state.cards.values.filter { $0.business == b && DispatcherPhase.active.contains($0.phase) }.count
            if running >= (b.flatMap { config.businesses[$0]?.wip } ?? 0) { continue }
            do { try await startCard(&cards[i]) } catch { emit(DispatcherEvent(t: now, card: cards[i].id, error: "start: \(Self.message(error))")) }
            save()
        }
    }

    // MARK: Asks, blocks and waits

    /// Moves the card to the owner's list with the ask; their next comment resumes it where `resume` says.
    func needOwner(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ ask: String, _ resume: DispatcherResume = DispatcherResume(to: .building)) async throws {
        try await moveTo(&card, .needsYou)
        try await say(card, "\(owner) ask: \(ask)\nReply with a comment on this card; I pass it on and resume.")
        s.resume = resume; s.askAt = now; enter(&s, .asking)
    }

    func blocked(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ reason: String, _ text: String) async throws {
        s.blocked += 1
        await label(card, "blocked:\(reason)")
        // A dependency never reaches the owner: it waits, or goes to Backlog.
        if reason == "dependency" { s.blocked -= 1; return try await park(&card, &s, text) }
        if s.blocked >= maxBlocked { return try await needOwner(&card, &s, "Stopped after \(s.blocked) blocks. Builder is blocked (\(reason)): \(text)") }
        if reason == "decision" || reason == "spec-gap" { return try await decide(&card, &s, "Builder is blocked (\(reason)): \(text)", DispatcherResume(to: .building)) }
        if reason == "access" { return try await needOwner(&card, &s, "Builder is blocked (\(reason)): \(text)") }
        let builder = s.builder ?? "", retry = try prompt("retry", ["reason": reason, "text": text], business: s.business)
        _ = try await act("retry builder \(s.shortLink)") { try await t3.send(builder, retry) }
        enter(&s, .building)
    }

    /// A checkable dependency (a PR merged, or approved by someone) parks the card in Ready until it is met; anything else goes
    /// to Backlog with the reason.
    func park(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ text: String) async throws {
        guard let cond = DispatcherCore.waitCondition(text, repo: s.repo) else {
            return try await toBacklog(&card, &s, "Waiting on something outside the dispatcher's reach: \(text.jsSlice(600))\nMove the card back to Ready when that is done.")
        }
        s.wait = DispatcherWait(pr: cond.pr, needs: cond.needs, by: cond.by, since: now, checkedAt: now, text: text.jsSlice(600))
        if ownMerge(s, s.wait!) { return try await askMerge(&card, &s) }
        enter(&s, .waiting); try await moveTo(&card, .ready)
        let until = cond.needs == "approved" ? "approved by \(cond.by ?? "") on its current head" : "merged"
        try await say(card, "Parked: waiting until \(cond.pr) is \(until). I check every \(waitCheckMinutes) min and resume the builder by myself.")
    }

    func toBacklog(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ why: String) async throws {
        try await moveTo(&card, .backlog)
        try await say(card, why)
        for t in [s.builder, s.verifier].compactMap({ $0 }) { _ = try await act("settle \(t)") { try await t3.settle(t) } }
        enter(&s, .stopped)
    }

    func finish(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ how: String) async throws {
        try await moveTo(&card, .done)
        try await say(card, how)
        for t in [s.builder, s.verifier].compactMap({ $0 }) { _ = try await act("settle \(t)") { try await t3.settle(t) } }
        s.doneAt = now; enter(&s, .done)
    }

    /// Flags a phase that runs long once, and hands it to the owner after three times the limit.
    func aged(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        let max = maxPhaseMinutes
        if minutes(since: s.phaseAt) >= Double(3 * max) {
            return try await needOwner(&card, &s, "No progress in \(s.phase) for \(3 * max) min. Reply anything to resume.", DispatcherResume(to: s.phase == .verifying ? .ci : s.phase))
        }
        if s.agedAt != nil || minutes(since: s.phaseAt) < Double(max) { return }
        s.agedAt = now
        await label(card, "aging")
        try await say(card, "In \(s.phase) for over \(max) min. Still running; flagging for visibility.")
    }

    /// A limit, an open request or a failed run on the thread. True when it was dealt with.
    /// With fallbacks on, a provider that ran out moves the work to another one (DispatcherEngine+Providers.swift); without, a limit
    /// waits for its reset.
    mutating func threadTrouble(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ tid: String, _ st: T3Status, _ role: String) async throws -> Bool {
        if try await providerRanOut(&card, &s, tid, st, role) { return true }
        if DispatcherCore.isLimit(st) {
            if !s.limitNoted { s.limitNoted = true; try await say(card, "\(role) hit a provider usage limit; T3 resumes it after reset.") }
            return true
        }
        s.limitNoted = false
        if case .waiting = st {
            let q = try await t3.pending(tid).first
            let text = q?.text ?? "open request"
            let resume = DispatcherResume(to: s.phase, thread: tid, requestId: q?.id)
            if role == "Builder" { try await decide(&card, &s, "Builder asks: \(text)", resume) }
            else { try await needOwner(&card, &s, "\(role) asks: \(text)", resume) }
            return true
        }
        if case .failed(let error) = st {
            // T3 often fails a new thread's first turn with a generic error; one resend recovers it, and is not a block.
            if s.firstTurnRetried[tid] != true {
                s.firstTurnRetried[tid] = true
                let again = try role == "Verifier" ? prompt("verifyRetry") : prompt("retry", ["reason": "launch", "text": "the first turn failed to start"], business: s.business)
                _ = try await act("first-turn resend \(role) \(s.shortLink)") { try await t3.send(tid, again) }
                s.phaseAt = now
                return true
            }
            if role == "Verifier" {
                try await needOwner(&card, &s, "Verifier run failed: \(error.isEmpty ? "error" : error). Reply anything to re-run verification.", DispatcherResume(to: .ci))
            } else {
                try await blocked(&card, &s, "agent-error", error.isEmpty ? "run failed" : error)
            }
            return true
        }
        return false
    }

    /// The PR must be in the card's repo and target the card's base. Anything else goes to the owner.
    func prGuard(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ pr: PRInfo) async throws -> Bool {
        let url = s.pr ?? ""
        if DispatcherCore.prRepo(url) != s.repo.lowercased() {
            try await needOwner(&card, &s, "Builder reported \(url), which is not in \(s.repo). Not reviewing or merging it."); return false
        }
        let want = s.base ?? repoSettings(of: s).baseBranch ?? "main"
        if pr.baseRef != want {
            // CF-336: the card remembers the PR, so the ask can close it once the owner merges it.
            try await needOwner(&card, &s, "\(url) targets \(pr.baseRef), not \(want). Not reviewing or merging it.", DispatcherResume(to: .building, baseWatch: url))
            return false
        }
        return true
    }

    /// A PR merged or closed outside the dispatcher.
    func prClosed(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ pr: PRInfo) async throws -> Bool {
        if pr.state == "MERGED" { try await finish(&card, &s, "PR merged: \(s.pr ?? "")."); return true }
        if pr.state == "CLOSED" { try await say(card, "PR closed without merge: \(s.pr ?? ""). Stopping."); enter(&s, .stopped); return true }
        return false
    }

    /// CF-336: the newest owner ask posted by the ask time is the wrong-base guard for this PR.
    func wrongBaseAsk(_ comments: Array<CardComment>, _ askAt: Date?, _ pr: String) -> Bool {
        let prefix = "Dispatcher | \(owner) ask: "
        let asks = comments.filter { $0.text.hasPrefix(prefix) && (askAt == nil || $0.date <= askAt!.addingTimeInterval(60)) }.sorted { $0.date < $1.date }
        let last = asks.last?.text ?? ""
        return last.hasPrefix("\(prefix)\(pr) targets ") && JSRegex(#", not \S+\. Not reviewing or merging it\."#).test(last)
    }

    func waitMet(_ w: DispatcherWait) async throws -> Bool {
        let pr = try await gh.reviews(w.pr)
        if w.needs == "mergeable" { return pr.state == "MERGED" || pr.mergeable == "MERGEABLE" }
        if w.needs == "merged" { return pr.state == "MERGED" }
        if pr.state == "MERGED" { return true }
        let by = (w.by ?? "").lowercased()
        return pr.reviews.contains { $0.state == "APPROVED" && $0.author.lowercased() == by && ($0.commit == nil || $0.commit == pr.headSha) }
    }

    /// Hands an answer (the owner's, later the decider's) to the thread that waits, then resumes.
    func deliver(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ answer: String, _ r: DispatcherResume, who: String) async throws {
        if r.to == .waiting {
            s.wait?.since = now; s.wait?.checkedAt = .distantPast; s.wait?.nudged = false
            enter(&s, .waiting); return try await moveTo(&card, .ready)
        }
        if let request = r.requestId {
            let thread = r.thread ?? s.builder ?? ""
            _ = try await act("answer \(thread) \(request)") { try await t3.answer(thread, request: request, text: answer) }
        } else if r.to == .building {
            let builder = s.builder ?? "", text = try prompt("answer", ["answer": answer, "who": who], business: s.business)
            _ = try await act("send answer \(s.shortLink)") { try await t3.send(builder, text) }
        }
        if r.to == .building && r.requestId == nil { s.blocked = 0 }
        if r.extraRound == true { s.sendBacks = max(0, maxSendBacks - 1) }
        if who != owner { s.decidedAt = now; s.overrideSeen = now }
        enter(&s, r.to)
        try await moveTo(&card, r.to == .verifying || r.to == .ci ? .verifying : .building)
    }

    // MARK: Phases

    /// Only reached after a crash between saving the start and getting a thread id.
    func starting(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        try await needOwner(&card, &s, "The dispatcher stopped while starting this card. Check T3 for an orphan \"DSP \(s.shortLink) build\" thread, then reply \"retry\".", DispatcherResume(to: .starting))
    }

    mutating func building(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        let builder = s.builder ?? ""
        let st = try await t3.status(builder)
        if try await threadTrouble(&card, &s, builder, st, "Builder") { return }
        if !DispatcherCore.threadFinished(st, since: s.phaseAt) { return try await aged(&card, &s) }
        let reply = try await t3.read(builder)
        if let note = DispatcherCore.cardNote(reply) {
            let id = card.id
            _ = try await act("comment \(id): builder note") { try await board.comment(id, "Builder | \(note.jsSlice(3000))") }
        }
        if try await stageReply(&card, &s, reply) { return }
        let r = DispatcherCore.parseResult(reply)
        if case .pr = r, graphifyOn(s), let worktree = s.worktree, let g = config.graphify {
            let ok = FileManager.default.fileExists(atPath: DispatcherCore.expandHome("\(worktree)/graphify-out/.cherry-graphify.json"))
            emit(DispatcherEvent(t: now, card: s.shortLink, graphify: ok ? "ok" : "missing"))
            if !ok && !s.graphifyNudged {
                s.graphifyNudged = true; s.phaseAt = now
                let text = try prompt("nudgeGraphify", ["script": g.script, "worktree": worktree], business: s.business)
                _ = try await act("nudge graphify \(s.shortLink)") { try await t3.send(builder, text) }
                return
            }
        }
        switch r {
        case .pr(let url):
            s.pr = url
            if DispatcherCore.prRepo(url) != s.repo.lowercased() {
                return try await needOwner(&card, &s, "Builder reported \(url), which is not in \(s.repo). Not reviewing or merging it.")
            }
            if conv(s), try await convergeReturn(&card, &s, reply) { return }
            enter(&s, .ci)
            try await moveTo(&card, .verifying)
            try await say(card, "PR ready: \(url). Waiting for required CI.")
        case .blocked(let reason, let text):
            // A promote PR that conflicts with the base gets a card that merges the base into the feature branch.
            if s.promote != nil, JSRegex("conflict", "i").test(text) { return try await mergeBase(&card, &s, text) }
            try await blocked(&card, &s, reason, text)
        case .question(let text):
            try await decide(&card, &s, "Builder asks: \(text)", DispatcherResume(to: .building))
        case .none:
            if s.nudges >= 1 { return try await blocked(&card, &s, "no-result", "builder ended twice without a RESULT line") }
            s.nudges += 1; s.phaseAt = now
            let nudge = try prompt("nudge", business: s.business)
            _ = try await act("nudge builder \(s.shortLink)") { try await t3.send(builder, nudge) }
        }
    }

    /// Waits for the required checks: green starts the verifier, red goes back to the builder, capped.
    func ci(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        let url = s.pr ?? ""
        let pr = try await gh.pr(url)
        if try await prClosed(&card, &s, pr) { return }
        if !(try await prGuard(&card, &s, pr)) { return }
        s.head = pr.headSha
        let rc = repoSettings(of: s)
        let c = DispatcherCore.ciState(try await gh.checks(url, requiredOnly: true))
        if c == .pass || (c == .none && rc.requireCi == .bool(false)) {
            var pc = ProviderCard(builder: s.builder ?? "", authors: s.authors)
            let reviewer = try await rc.roles.asyncMap { try await providers().reviewer(&pc, $0) } ?? nil
            if providers().on { s.authors = pc.authors }
            guard let reviewer else {
                if !s.reviewerNoted {
                    s.reviewerNoted = true
                    try await say(card, "The review waits: every provider that did not write this code ran out of usage. It starts by itself after a reset.")
                }
                s.phaseAt = now; return
            }
            s.reviewerNoted = false
            let decisions = await decisionsOf(card)
            let lp = rc.localPath ?? ""
            let vars = ["card_url": cardURL(card.id), "card_title": card.title, "card_desc": card.desc, "pr_url": url, "head": s.head ?? "", "repo": s.repo,
                        "base": s.base ?? rc.baseBranch ?? "main", "local_path": lp, "card_id": s.shortLink, "decisions": decisions,
                        "repo_rules": rc.verifierRules ?? "none", "step8": vaultLine(s.business) + graphifyVerify("\(lp)-verify-\(s.shortLink)", graphifyOn(s))]
            if startsStopped != nil { return }
            let (text, confirm) = try verifierPrompt(s, rc, vars)
            let start = T3Start(project: rc.t3Project ?? "", title: "DSP \(s.shortLink) verify", prompt: text,
                                pick: reviewer, worktree: rc.worktree ?? rc.baseBranch)
            guard let tid = try await act("start verifier \(s.shortLink)", { try await t3.start(start) }) else { return }
            s.verifier = tid; s.verifiedHead = s.head
            if rc.converge { s.confirmRun = confirm; s.confirm = false }
            enter(&s, .verifying)
            return try await say(card, "\(c == .pass ? "Required CI green" : "No required CI check") on \(short(s.head)). Verifier started: T3 thread \(tid) (\(reviewer.model.isEmpty ? "default model" : reviewer.model)).")
        }
        if c == .fail {
            if s.ciFixes >= maxCiFixes {
                if s.ciAction == "rerun" {
                    return try await toBacklog(&card, &s, "CI still red on \(url) after a rerun of the failed jobs: treated as a broken check, not this card. Parked in Backlog; move it back to Ready when the check is fixed.")
                }
                if rc.decider != nil && s.ciAction == nil {
                    return try await decide(&card, &s, "CI still red after \(maxCiFixes) fix rounds on \(url).", DispatcherResume(to: .building, ci: true), kind: "ci-stuck")
                }
                return try await needOwner(&card, &s, "CI still red after \(maxCiFixes) fix rounds and a decider round on \(url).")
            }
            let builder = s.builder ?? "", fix = try prompt("ciFix", ["pr_url": url, "head": s.head ?? ""], business: s.business)
            _ = try await act("ci fix \(s.shortLink)") { try await t3.send(builder, fix) }
            s.ciFixes += 1
            enter(&s, .building); try await moveTo(&card, .building)
            return try await say(card, "Required CI red on \(short(s.head)); sent back to builder (fix \(s.ciFixes)/\(maxCiFixes)).")
        }
        if minutes(since: s.phaseAt) > Double(ciWaitMinutes) {
            try await needOwner(&card, &s, "No green required CI on \(url) after \(ciWaitMinutes) min (state: \(c.rawValue)).", DispatcherResume(to: .ci))
        }
    }

    /// The owner's reply to an ask. Stage, merge, pins and review-ledger answers come with their own parts.
    func asking(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        if s.resume?.to == .merge, s.wait != nil, try await checkMerge(&card, &s) { return }
        let all = try await board.comments(card.id)
        // CF-336: a PR into another branch than the base is never reviewed or merged here, but once it shows merged the card is
        // done and its dependents are free. Cards asked without baseWatch are found by the ask text on the card.
        let watch = s.resume?.baseWatch ?? (s.pr.map { wrongBaseAsk(all, s.askAt, $0) ? $0 : nil } ?? nil)
        if let watch {
            let pr = try await gh.pr(watch)
            if pr.state == "MERGED" {
                return try await finish(&card, &s, "PR merged: \(watch) (into \(pr.baseRef)). Merged outside the dispatcher; closing the card.")
            }
        }
        guard let last = DispatcherCore.humanComments(all, since: s.askAt ?? .distantPast).last else { return }
        let answer = last.text, r = s.resume ?? DispatcherResume(to: .building)
        s.askAt = now
        if r.to == .starting {
            if !JSRegex(#"^\s*retry\s*$"#, "i").test(answer) {
                return try await say(card, "To restart, reply exactly \"retry\" after checking T3 for an orphan \"DSP \(s.shortLink) build\" thread.")
            }
            s.phase = .forgotten
            try await moveTo(&card, .ready)
            return try await say(card, "Retrying the start.")
        }
        if try await stageAsk(&card, &s, answer, r) { return }
        if r.review == true, conv(s) { return try await reviewAnswer(&card, &s, answer) }
        try await deliver(&card, &s, answer, r, who: owner)
        try await say(card, "Got \(owner)'s answer; resuming \(r.to).")
    }

    /// A parked card: checks its PR every `waitCheckMinutes` and resumes the builder once the wait is met.
    func waiting(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        guard var w = s.wait else { return }
        if ownMerge(s, w) { return try await askMerge(&card, &s) } // a wait parked before the merge ask existed
        if minutes(since: w.checkedAt) < Double(waitCheckMinutes) { return }
        w.checkedAt = now; s.wait = w
        if try await waitMet(w) {
            if w.own && s.promote != nil {
                s.pr = s.pr ?? w.pr; s.wait = nil
                return try await finish(&card, &s, "\(w.pr) merged by \(owner).")
            }
            let builder = s.builder ?? ""
            let what = w.needs == "mergeable" ? "The conflicts are resolved: \(w.pr) is mergeable now. Continue the card: report the PR and end with the RESULT line as usual."
                : "The dependency is met: \(w.pr) is \(w.needs == "approved" ? "approved by \(w.by ?? "")" : "merged"). Continue the card from where you stopped."
            let text = try prompt("answer", ["answer": what, "who": "the dispatcher"], business: s.business)
            _ = try await act("send answer \(s.shortLink)") { try await t3.send(builder, text) }
            s.wait = nil; s.blocked = 0
            enter(&s, .building); try await moveTo(&card, .building)
            return try await say(card, w.needs == "mergeable" ? "\(w.pr) is mergeable; builder resumed." : "Dependency met (\(w.pr)); builder resumed.")
        }
        if !w.own && !w.nudged && DispatcherCore.businessDaysBetween(w.since, now) >= staleWaitBusinessDays {
            s.wait?.nudged = true
            let what = w.needs == "approved" ? "approved by \(w.by ?? "")" : "merged"
            try await needOwner(&card, &s, "Still waiting after \(staleWaitBusinessDays) business days: \(w.pr) is not \(what). Nudge them? Reply anything and I keep waiting.", DispatcherResume(to: .waiting))
        }
    }

    // MARK: Builder start

    mutating func startCard(_ c: inout BoardCard) async throws {
        guard let repo = DispatcherCore.repoOf(c.desc) else { return }
        if startsStopped != nil { return }
        let id = c.id, business = businessOf(c.title)
        var settings = OverridesMerge.freeze(shape, repo, business)
        // The repo entry as it is now, so the card keeps running if Add project… later removes its repo.
        if settings["added"] == nil, let entry = shape["repos"]?[repo] { settings["added"] = entry }
        let rc = CardRepo(OverridesMerge.cardRc(shape, repo, settings), waitMinutes: config.fallback?.waitMinutes ?? 15)
        let providers = providers()
        guard let builder = rc.roles.flatMap({ providers.pick(.builder, $0) }) ?? (providers.on ? nil : rc.builder?.t3) else { return } // all out: stays in Ready
        let stage = DispatcherCore.stageOf(c.desc), promote = DispatcherCore.promoteOf(c.desc)
        let feature = DispatcherCore.baseOf(c.desc), baseBranch = rc.baseBranch ?? "main", base = feature ?? baseBranch
        let lp = rc.localPath ?? "", worktree = worktreeOf(rc, id)
        let baseNote = feature.map { f in
            "\nThis card's pull request goes into the feature branch `\(f)`, not `\(baseBranch)`: build on it and open the PR with `--base \(f)`. If `origin/\(f)` does not exist yet, create it first from the base: `git -C \(lp) fetch origin && git -C \(lp) push origin origin/\(baseBranch):refs/heads/\(f)`.\n"
        } ?? ""
        let promoteNote = promote.map { p in
            "\nThis card promotes `\(p)` into `\(baseBranch)`: change no code. Open one PR from `\(p)` with `gh pr create --repo \(repo) --base \(baseBranch) --head \(p)`, with the feature's cards listed in its body, and report it. If the branch holds nothing that is not in `\(baseBranch)`, end with `RESULT: BLOCKED spec-gap: nothing to promote`. If the PR conflicts with `\(baseBranch)`, change nothing (no merge, no rebase) and end with `RESULT: BLOCKED dependency: <PR url> conflicts with \(baseBranch)`: the dispatcher has the conflicts resolved on the feature branch by another card.\n"
        } ?? ""
        let graph = config.graphify != nil && rc.graphify
        // A prod stage deploys only the pins approved before it; nil when GitHub could not be read (the card stays in Ready).
        var pins: Array<String> = []
        if stage == "prod" { guard let p = await approvedPins(c.desc) else { return }; pins = p }
        let text: String
        if let stage {
            text = withRules(rc, try prompt("stage", [
                "card_url": cardURL(id), "card_title": c.title, "card_desc": c.desc, "stage": stage, "feature": DispatcherCore.topicOf(c.desc),
                "local_path": lp, "card_id": id, "step8": vaultLine(business),
                "approved_pins": stage == "prod" ? (pins.isEmpty ? "none found: end with RESULT: BLOCKED decision: no approved pins" : pins.joined(separator: "\n")) : "not needed for this stage",
            ], business: business))
        } else {
            let existing = try DispatcherCore.existingPr(c.desc).map { try prompt("existingPr", ["pr_url": $0, "local_path": lp, "card_id": id], business: business) } ?? ""
            text = withRules(rc, try prompt("builder", [
                "card_url": cardURL(id), "card_title": c.title, "card_desc": c.desc, "repo": repo, "base": base, "local_path": lp, "card_id": id,
                "existing_pr": existing, "step8": baseNote + promoteNote + vaultLine(business) + graphifyBuild(worktree, graph),
            ], business: business))
        }
        let start = T3Start(project: rc.t3Project ?? "", title: "DSP \(id) \(stage == nil ? "build" : "stage")", prompt: text, pick: builder, worktree: rc.worktree ?? rc.baseBranch)
        if dry { emit(DispatcherEvent(t: now, act: "start builder \(id) on \(repo)", dry: true)); return }

        // Save the start before launching, so a crash or a timeout can never launch a second builder for the same card.
        var s = DispatcherCardRecord(shortLink: id, business: business, repo: repo, startedAt: now)
        s.settings = settings
        if providers.on { s.authors = [builder.provider] }
        s.base = feature; s.stage = stage; s.promote = promote
        if stage == "prod" { s.givenPins = pins }
        if graph && stage == nil { s.worktree = worktree }
        enter(&s, .starting); state.cards[id] = s; save()
        let tid: String
        do { tid = try await act("start builder \(id) on \(repo)") { try await t3.start(start) } ?? "" }
        catch {
            try await needOwner(&c, &s, "Could not start the builder: \(Self.message(error).jsSlice(300)). Check T3 for an orphan \"DSP \(id) build\" thread, then reply \"retry\".", DispatcherResume(to: .starting))
            state.cards[id] = s; return
        }
        s.builder = tid; enter(&s, .building); state.cards[id] = s; save()
        try await moveTo(&c, .building)
        try await say(c, "Builder started: T3 thread \(tid) (\(builder.model.isEmpty ? "default model" : builder.model)).")
    }

    // MARK: Groom

    /// Makes To Do cards Ready with no one: worker questions are resolved here, other open questions go to a groomer thread
    /// that records each decision on the card, dependencies must be Done and named access must exist.
    mutating func groom(_ cards: inout Array<BoardCard>) async throws {
        var depCache: [String: String] = [:]
        var launched = 0
        for i in cards.indices where cards[i].list == .toDo && state.cards[cards[i].id] == nil
            && claimable(DispatcherCore.repoOf(cards[i].desc), businessOf(cards[i].title)) {
            var c = cards[i], g = state.groom[c.id] ?? DispatcherGroomRecord(), keep = true
            do { keep = try await groomOne(&c, &g, &launched, &depCache) } catch {
                emit(DispatcherEvent(t: now, card: c.id, error: "groom: \(Self.message(error))")); g.failedAt = now
            }
            state.groom[c.id] = keep ? g : nil
            cards[i] = c
        }
        try await accessDigest(&cards)
        // Escalated readiness questions: the owner's comment becomes the decision, then the card goes back to To Do.
        for id in state.groom.keys.sorted() {
            guard let g = state.groom[id], g.phase == "escalated" else { continue }
            guard let i = cards.firstIndex(where: { $0.id == id }) else { state.groom[id] = nil; continue }
            guard let last = DispatcherCore.humanComments(try await board.comments(id), since: g.askAt ?? .distantPast).last else { continue }
            var d = cards[i].desc
            for q in g.escalated ?? [] {
                d = d.replacingFirst(q.line, with: "- Decided (\(owner), \(today)): \(q.question): \(last.text.jsReplaceAll(#"\s+"#, with: " ").jsSlice(600))")
            }
            let desc = d
            _ = try await act("record \(owner) decisions \(id)") { try await board.setDesc(id, desc) }
            cards[i].desc = d
            try await moveTo(&cards[i], .toDo)
            try await say(cards[i], "Recorded \(owner)'s answer in Open questions; back to To Do.")
            state.groom[id] = nil
        }
    }

    /// One To Do card's groom step. False when its groom record is done with.
    mutating func groomOne(_ c: inout BoardCard, _ g: inout DispatcherGroomRecord, _ launched: inout Int, _ depCache: inout [String: String]) async throws -> Bool {
        let id = c.id
        if g.phase == "deciding" { return try await groomStep(&c, &g) }
        if let f = g.failedAt, minutes(since: f) < 60 { return true }
        let owners = config.owner.map { [$0] } ?? []
        var qs = DispatcherCore.openQuestions(c.desc) + DispatcherCore.signQuestions(c.desc, owners: owners)
        if qs.contains(where: \.worker) {
            var d = c.desc
            for q in qs where q.worker { d = d.replacingFirst(q.line, with: "- Resolved: the dispatcher assigns the builder.") }
            let desc = d
            _ = try await act("resolve worker question \(id)") { try await board.setDesc(id, desc) }
            c.desc = d
            qs = DispatcherCore.openQuestions(d) + DispatcherCore.signQuestions(d, owners: owners)
        }
        let repo = DispatcherCore.repoOf(c.desc) ?? ""
        let rc = repoSettings(repo, businessOf(c.title))
        if !qs.isEmpty {
            guard rc.decider != nil else {
                if !g.noted {
                    g.noted = true
                    try await moveTo(&c, .needsYou)
                    try await say(c, "\(owner) ask: \(qs.count) open question(s) on this card and no decider is configured for \(repo).")
                }
                return true
            }
            if launched >= (config.groomPerTick ?? 1) { return true }
            launched += 1
            try await groomStart(&c, &g, qs, rc)
            return true
        }
        let deps = DispatcherCore.depsOf(c.desc)
        var unmet: Array<String> = []
        for d in deps {
            if depCache[d] == nil { depCache[d] = (try? await board.card(d))?.list.rawValue ?? "unknown" }
            if depCache[d] != ListKind.done.rawValue { unmet.append("\(d) (\(depCache[d]!))") }
        }
        if !unmet.isEmpty {
            let k = unmet.joined(separator: ", ")
            if g.waiting != k { g.waiting = k; note(id, "waiting on \(k)") }
            return true
        }
        // Access preflight: every named profile or Keychain item must exist (never read) before Ready; missing ones go to a digest.
        var missing: Array<String> = []
        for need in DispatcherCore.accessNeeds(c.desc) where !(await access.has(need)) {
            switch need {
            case .aws(let name): missing.append("aws profile \(name)")
            case .keychain(let name, let account): missing.append("Keychain \(name)\(account.map { "/\($0)" } ?? "")")
            }
        }
        if !missing.isEmpty {
            let k = missing.joined(separator: ", ")
            if g.access != k { g.access = k; note(id, "missing access: \(k)") }
            g.name = c.title
            return true
        }
        g.access = nil
        try await moveTo(&c, .ready)
        try await say(c, "Ready: no open questions\(deps.isEmpty ? "" : ", dependencies Done (\(deps.joined(separator: ", ")))").")
        return false
    }

    /// One card in the owner's list names every missing access, posted at most once a day.
    mutating func accessDigest(_ cards: inout Array<BoardCard>) async throws {
        let need = state.groom.compactMap { id, g -> String? in
            guard let a = g.access, let c = cards.first(where: { $0.id == id }), c.list == .toDo else { return nil }
            return "- \(c.title.jsSlice(90)) (\(cardURL(id))): \(a)"
        }
        let name = "Dispatcher: access needed"
        let at = cards.firstIndex { $0.title == name && $0.list != .done }
        if need.isEmpty {
            if let at { try await say(cards[at], "Nothing missing any more."); try await moveTo(&cards[at], .done) }
            return
        }
        let body = need.sorted().joined(separator: "\n")
        if state.accessDigest?.day == today && at != nil { return }
        var card: BoardCard
        if let at {
            card = cards[at]
            try await moveTo(&card, .needsYou)
            cards[at] = card
        } else {
            let made = try await act("create access digest card") {
                try await board.createCard(title: name, desc: "The dispatcher keeps cards in To Do until the access they name exists. Add it, then nothing else is needed: the next tick moves them on.", list: .needsYou)
            }
            guard let made = made.flatMap({ $0 }) else { return }
            card = made; card.list = .needsYou
            cards.append(card)
        }
        try await say(card, "\(owner) ask: these cards wait in To Do for access that does not exist on this Mac yet:\n\(body)")
        state.accessDigest = DispatcherAccessDigest(day: today, body: body)
    }

    func groomStart(_ c: inout BoardCard, _ g: inout DispatcherGroomRecord, _ qs: Array<DispatcherCore.OpenQuestion>, _ rc: CardRepo) async throws {
        if startsStopped != nil { return }
        guard let who = rc.roles.flatMap({ providers().pick(.decider, $0) }) ?? rc.decider?.t3 else { return }
        let decisions = await decisionsOf(c)
        let list = qs.enumerated().map { i, q in "Q\(i + 1): \(q.question)\(q.defaultAnswer.map { " (card default: \($0))" } ?? "")" }.joined(separator: "\n")
        let business = businessOf(c.title), id = c.id
        let text = withRules(rc, try prompt("groom", [
            "card_url": cardURL(id), "card_title": c.title, "card_desc": c.desc, "repo": DispatcherCore.repoOf(c.desc) ?? "", "questions": list,
            "n": String(qs.count), "decisions": decisions, "authority": try authorityText(rc),
        ], business: business))
        let start = T3Start(project: rc.t3Project ?? "", title: "DSP \(id) groom", prompt: text, pick: who)
        guard let tid = try await act("start groomer \(id)", { try await t3.start(start) }) else { return }
        g.phase = "deciding"; g.thread = tid; g.questions = qs.map { DispatcherGroomQuestion(line: $0.line, question: $0.question) }
        g.phaseAt = now; g.retried = false
        note(id, "groomer started on \(qs.count) question(s)")
    }

    /// Reads the groomer's DECISIONS block once it finished. False when the card has nothing left to groom here.
    func groomStep(_ c: inout BoardCard, _ g: inout DispatcherGroomRecord) async throws -> Bool {
        let id = c.id, thread = g.thread ?? ""
        let st = try await t3.status(thread)
        if case .failed = st, !g.retried {
            g.retried = true; g.phaseAt = now
            let again = try prompt("decideRetry")
            _ = try await act("first-turn resend groomer \(id)") { try await t3.send(thread, again) }
            return true
        }
        func fail(_ why: String) async throws -> Bool {
            emit(DispatcherEvent(t: now, card: id, warn: "groomer: \(why)"))
            _ = try await act("settle \(thread)") { try await t3.settle(thread) }
            g = DispatcherGroomRecord(); g.failedAt = now
            return true
        }
        switch st {
        case .failed(let e): return try await fail(e.isEmpty ? "error" : e)
        case .waiting: return try await fail("waiting")
        case .limit: return try await fail("limit")
        default: break
        }
        if !DispatcherCore.threadFinished(st, since: g.phaseAt ?? .distantPast) {
            if minutes(since: g.phaseAt) > Double(maxPhaseMinutes) { return try await fail("timed out") }
            return true
        }
        let questions = g.questions ?? []
        let out = DispatcherCore.parseGroom(try await t3.read(thread), questions.count)
        _ = try await act("settle groomer \(thread)") { try await t3.settle(thread) }
        guard let out else { return try await fail("no usable DECISIONS block") }
        var d = c.desc, decided: Array<String> = [], escalated: Array<(DispatcherGroomQuestion, String)> = []
        for (i, q) in questions.enumerated() {
            guard let r = out[i + 1] else { continue }
            if r.escalate { escalated.append((q, r.text)) } else {
                d = d.replacingFirst(q.line, with: "- Decided (decider, \(today)): \(q.question): \(r.text.jsSlice(600))")
                decided.append("\(q.question): \(r.text.jsSlice(200))")
            }
        }
        if !decided.isEmpty {
            let desc = d
            _ = try await act("record decider decisions \(id)") { try await board.setDesc(id, desc) }
            c.desc = d
            let comment = "Decider | Readiness: decided \(decided.count) open question(s), recorded in Open questions:\n- \(decided.joined(separator: "\n- "))\n\(owner): change any of them by editing the card or commenting \"override: ...\"."
            _ = try await act("comment \(id): readiness decisions") { try await board.comment(id, comment) }
        }
        if !escalated.isEmpty {
            try await moveTo(&c, .needsYou)
            let lines = escalated.map { q, why in "- \(q.question) (why: \(why.jsSlice(300)))" }.joined(separator: "\n")
            try await say(c, "\(owner) ask: the decider escalated \(escalated.count) readiness question(s):\n\(lines)\nAnswer in one comment; I record it on the card and move it back to To Do.")
            g = DispatcherGroomRecord(); g.phase = "escalated"; g.askAt = now; g.escalated = escalated.map(\.0)
            return true
        }
        return false
    }
}

extension Optional {
    /// `map` for an async transform.
    func asyncMap<U>(_ f: (Wrapped) async throws -> U) async rethrows -> U? {
        guard let w = self else { return nil }
        return try await f(w)
    }
}

extension String {
    /// JavaScript's `replace` with a string pattern: the first occurrence only.
    func replacingFirst(_ target: String, with replacement: String) -> String {
        guard !target.isEmpty, let r = range(of: target) else { return self }
        return replacingCharacters(in: r, with: replacement)
    }
}
