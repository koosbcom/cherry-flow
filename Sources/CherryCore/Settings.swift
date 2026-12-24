import Foundation

// Step 9: Settings. The shared shapes every part builds against (decisions: specs/step-9-settings-decisions.md).
// Global settings live in `settings.json` (Application Support), per project in `projects.json` (`ProjectSettings`),
// and what the dispatcher must know goes to `dispatcher-overrides.json`, which the step 9 kit makes it merge over
// its own config.json. No secrets in any of these files. Every setting applies to new cards only: a card keeps the
// settings it started with.

/// Who runs a model. App helpers first, then the dispatcher's thread roles.
public enum ModelRole: String, Codable, CaseIterable, Sendable {
    case interviewer, researcher, planner, refuter, question, brief, digest, newTask
    case builder, verifier, decider
    /// Thread roles the dispatcher runs. The other roles run inside the app.
    public var isDispatcher: Bool { [.builder, .verifier, .decider].contains(self) }
}

public enum Effort: String, Codable, CaseIterable, Sendable { case low, medium, high, xhigh }

/// One model choice. `model` is an alias ("opus", "sonnet", "haiku", "fable") or a full id ("gpt-6.2-sol").
public struct ModelPick: Codable, Equatable, Hashable, Sendable {
    public var provider: String
    public var model: String
    public var effort: Effort?
    public init(provider: String, model: String, effort: Effort? = nil) { self.provider = provider; self.model = model; self.effort = effort }
}

/// Switch down below `down` of quota left, come back only above `up`, and not before `coolDownMinutes` since the last switch.
public struct QuotaBand: Codable, Equatable, Sendable {
    public var down = 0.20
    public var up = 0.30
    public var coolDownMinutes = 15
    public init() {}
}

/// The model per role, plus an ordered fallback (at most 3) per role. Keys are `ModelRole.rawValue`.
public struct RoleModels: Codable, Equatable, Sendable {
    public var picks: [String: ModelPick] = [:]
    public var fallback: [String: [ModelPick]] = [:]
    public init() {}
    public subscript(role: ModelRole) -> ModelPick? {
        get { picks[role.rawValue] }
        set { picks[role.rawValue] = newValue }
    }
    // A hand-edited file naming only some roles keeps the defaults for the app's other roles.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        picks = RoleModels.defaults.picks.merging(try c.decodeIfPresent([String: ModelPick].self, forKey: .picks) ?? [:]) { _, saved in saved }
        fallback = try c.decodeIfPresent([String: [ModelPick]].self, forKey: .fallback) ?? [:]
    }
    private enum CodingKeys: String, CodingKey { case picks, fallback }
}

/// Reminders about what waits for Sergio (decisions, stage approvals). Mac notifications only.
public struct NudgeSettings: Codable, Equatable, Sendable {
    public var on = true
    public var firstAfterHours = 4.0
    public var repeatHours = 12.0
    /// Minutes after local midnight. Quiet from start to end, across midnight when start > end.
    public var quietStart = 22 * 60
    public var quietEnd = 8 * 60
    public init() {}
}

public struct VaultSyncSettings: Codable, Equatable, Sendable {
    public var pushMinutes = 5
    public var digests = true
    /// Projects whose pushes are paused (commits still happen).
    public var paused: Set<String> = []
    public init() {}
}

public struct UpkeepSettings: Codable, Equatable, Sendable {
    /// Nil: the dispatcher's config.json `t3ctl`.
    public var t3ctlPath: String?
    /// Nil: found on PATH (Homebrew, ~/.local/bin).
    public var graphifyPath: String?
    public var backupsKept = 14
    /// Drafts' attachments in feature-files/ older than this, for features created or dropped, are removed.
    public var featureFilesDays = 30
    /// Nil: the interviewer's own budget by size (4/7/10).
    public var interviewBudget: Int?
    public init() {}
}

/// Per dispatcher repo ("owner/name"). Nil keeps config.json's value.
public struct RepoSettings: Codable, Equatable, Sendable {
    public var requireCi: Bool?
    public var converge: Bool?
    public var maxReverifies: Int?
    public var maxRulings: Int?
    /// Overrides for builder, verifier, decider. Keys are `ModelRole.rawValue`.
    public var models: [String: ModelPick] = [:]
    /// Risk comment on the PR. Nil means on.
    public var riskComment: Bool?
    /// Auto-merge. Nil keeps config.json's default (off unless `autoMerge` or `mergeOnGreen`).
    public var autoMerge: Bool?
    /// How far a merge on the base branch reaches.
    public var mergeReaches: MergeReach?
    /// Language of the risk comment.
    public var riskLanguage: RiskLanguage?
    /// When Sergio lifted the last auto-merge pause; a pause that started before it no longer holds.
    public var autoMergeResumedAt: Date?
    /// True when the project's auto-merge rule turned `autoMerge` on, so turning the rule off can undo only that. Nil reads as false.
    public var autoMergeByRule: Bool?
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case requireCi, converge, maxReverifies, maxRulings, models, riskComment, autoMerge, mergeReaches, riskLanguage, autoMergeResumedAt
        case autoMergeByRule
    }

    // Old files lack the risk keys; every one of them is optional.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requireCi = try c.decodeIfPresent(Bool.self, forKey: .requireCi)
        converge = try c.decodeIfPresent(Bool.self, forKey: .converge)
        maxReverifies = try c.decodeIfPresent(Int.self, forKey: .maxReverifies)
        maxRulings = try c.decodeIfPresent(Int.self, forKey: .maxRulings)
        models = try c.decodeIfPresent([String: ModelPick].self, forKey: .models) ?? [:]
        riskComment = try c.decodeIfPresent(Bool.self, forKey: .riskComment)
        autoMerge = try c.decodeIfPresent(Bool.self, forKey: .autoMerge)
        mergeReaches = try c.decodeIfPresent(MergeReach.self, forKey: .mergeReaches)
        riskLanguage = try c.decodeIfPresent(RiskLanguage.self, forKey: .riskLanguage)
        autoMergeResumedAt = try decodeWholeSecondDate(c, .autoMergeResumedAt)
        autoMergeByRule = try c.decodeIfPresent(Bool.self, forKey: .autoMergeByRule)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(requireCi, forKey: .requireCi)
        try c.encodeIfPresent(converge, forKey: .converge)
        try c.encodeIfPresent(maxReverifies, forKey: .maxReverifies)
        try c.encodeIfPresent(maxRulings, forKey: .maxRulings)
        try c.encode(models, forKey: .models)
        try c.encodeIfPresent(riskComment, forKey: .riskComment)
        try c.encodeIfPresent(autoMerge, forKey: .autoMerge)
        try c.encodeIfPresent(mergeReaches, forKey: .mergeReaches)
        try c.encodeIfPresent(riskLanguage, forKey: .riskLanguage)
        try c.encodeIfPresent(autoMergeResumedAt.map(wholeSecondISO), forKey: .autoMergeResumedAt)
        try c.encodeIfPresent(autoMergeByRule, forKey: .autoMergeByRule)
    }
}

/// `2026-12-15T22:00:00Z`: whole seconds in UTC, whatever date strategy the encoder has.
func wholeSecondISO(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: Date(timeIntervalSince1970: d.timeIntervalSince1970.rounded(.down)))
}

/// Reads a date written by `wholeSecondISO` (a fraction is accepted and dropped).
func decodeWholeSecondDate<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) throws -> Date? {
    guard let s = try c.decodeIfPresent(String.self, forKey: key) else { return nil }
    guard let d = isoDate(s) else {
        throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "Not an ISO-8601 UTC date: \(s)")
    }
    return Date(timeIntervalSince1970: d.timeIntervalSince1970.rounded(.down))
}

/// `settings.json` in Application Support.
public struct AppSettings: Codable, Equatable, Sendable {
    public var models = RoleModels.defaults
    /// Nil until onboarding records the connected provider IDs.
    public var connectedProviders: [String]?
    /// Nil or true allows automatic picks. A manual change sets this to false.
    public var modelsAuto: Bool?
    public var quota = QuotaBand()
    public var nudges = NudgeSettings()
    public var vaultSync = VaultSyncSettings()
    public var upkeep = UpkeepSettings()
    public var repos: [String: RepoSettings] = [:]
    /// Step 11: the reviewer fixes what it finds and the builder checks the fixes. Nil keeps config.json's value (off when absent).
    /// Every repo at once; unlike other dispatcher settings it reaches running cards at their next review.
    public var reviewerFixes: Bool?
    public init() {}

    // Old or partial files decode with defaults for what they lack.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        models = try c.decodeIfPresent(RoleModels.self, forKey: .models) ?? .defaults
        connectedProviders = try c.decodeIfPresent([String].self, forKey: .connectedProviders)
        modelsAuto = try c.decodeIfPresent(Bool.self, forKey: .modelsAuto)
        quota = try c.decodeIfPresent(QuotaBand.self, forKey: .quota) ?? QuotaBand()
        nudges = try c.decodeIfPresent(NudgeSettings.self, forKey: .nudges) ?? NudgeSettings()
        vaultSync = try c.decodeIfPresent(VaultSyncSettings.self, forKey: .vaultSync) ?? VaultSyncSettings()
        upkeep = try c.decodeIfPresent(UpkeepSettings.self, forKey: .upkeep) ?? UpkeepSettings()
        repos = try c.decodeIfPresent([String: RepoSettings].self, forKey: .repos) ?? [:]
        reviewerFixes = try c.decodeIfPresent(Bool.self, forKey: .reviewerFixes)
    }
}

extension RoleModels {
    /// What the app hard-coded before step 9. Dispatcher roles have no default here: config.json keeps them.
    public static var defaults: RoleModels {
        var m = RoleModels()
        m[.interviewer] = ModelPick(provider: "claudeAgent", model: "opus")
        m[.planner] = ModelPick(provider: "claudeAgent", model: "opus")
        m[.researcher] = ModelPick(provider: "claudeAgent", model: "sonnet")
        m[.refuter] = ModelPick(provider: "claudeAgent", model: "sonnet")
        m[.question] = ModelPick(provider: "claudeAgent", model: "sonnet")
        m[.newTask] = ModelPick(provider: "claudeAgent", model: "sonnet")
        m[.brief] = ModelPick(provider: "claudeAgent", model: "haiku", effort: .low)
        m[.digest] = ModelPick(provider: "claudeAgent", model: "haiku", effort: .low)
        return m
    }
}

/// Step 9 fields of a project (added to `ProjectSettings`, all optional so old projects.json files still decode).
public struct ProjectStep9: Codable, Equatable, Sendable {
    /// Absolute path of the vault folder. Nil: ~/Documents/Cherry Flow Vaults/<project>.
    public var vaultPath: String?
    /// A plain (not security-scoped) bookmark of the folder, to follow a rename. Nil until set.
    public var vaultBookmark: Data?
    /// Nil means on (the default Sergio chose).
    public var graphify: Bool?
    /// Overrides for any role. Keys are `ModelRole.rawValue`.
    public var models: [String: ModelPick]?
    /// The dispatcher's WIP for this project's business. Nil keeps config.json.
    public var wip: Int?
    /// Nudge thresholds are multiplied by this (0.5 = twice as urgent). Nil = 1.
    public var nudgeFactor: Double?
    /// The dispatcher business that takes this project's cards, kept when a business is shown under a new name (step 5):
    /// CherryAgent keeps the business in titles, so the shown name no longer says it. Nil: found from the name.
    public var business: String?
    /// Step 10: what Add project… registered with the dispatcher (a new business and its repos). Nil: none.
    public var added: AddedProject?
    /// CF-500: local non-git folders linked to this project. Nil when none.
    public var folders: [String]?
    /// Nil until migrated. An empty list means the project has no repos.
    public var githubRepos: [String]?
    public var githubReposMigratedAt: Date?
    public var removedRepos: [String: Date]?
    public var pendingRepoRemovalNotices: [RepoRemovalNotice]?
    public init() {}
}

/// `dispatcher-overrides.json`: written only by Cherry Flow, merged by the dispatcher over config.json (step 9 kit).
/// Keys left out keep config.json's value. Business keys are the keys of config.json's `wip`.
public struct DispatcherOverrides: Codable, Equatable, Sendable {
    public var version = 1
    public var wip: [String: Int] = [:]
    /// Per business. A business missing here keeps config.json's global `graphify`.
    public var graphify: [String: Bool] = [:]
    /// Per business: the vault folder.
    public var vaults: [String: String] = [:]
    /// Per repo: requireCi, converge, maxReverifies, maxRulings, and builder/verifier/decider picks (resolved ids).
    public var repos: [String: RepoOverride] = [:]
    /// Per business, per dispatcher role ("builder", "verifier", "decider"): a project's model override. A repo override wins over it.
    public var businessModels: [String: [String: ResolvedPick]] = [:]
    /// Global fallback order per activity (resolved ids). For thread roles it replaces `fallback.<role>` in config.json.
    public var fallback: [String: [ResolvedPick]] = [:]
    /// Replaces config.json's `fallback.waitMinutes` (from `QuotaBand.coolDownMinutes`).
    public var fallbackWaitMinutes: Int?
    /// Global picks per activity (resolved ids). Thread roles can be overridden per business or repo.
    public var models: [String: ResolvedPick]?
    public var connectedProviders: [String]?
    /// Step 10: businesses and repos Add project… registered. The dispatcher adds them only where config.json has no
    /// business or repo of that name (config.json always wins). Nil (left out) when there is none.
    public var added: AddedSection?
    /// Step 11: written only when Settings sets it; absent keeps config.json's `reviewerFixes`, which is on unless false.
    public var reviewerFixes: Bool?
    public init() {}
}

public struct ResolvedPick: Codable, Equatable, Hashable, Sendable {
    public var provider: String
    /// A full model id, as t3ctl takes it.
    public var model: String
    public var effort: String?
    public init(provider: String, model: String, effort: String? = nil) { self.provider = provider; self.model = model; self.effort = effort }
}

public struct RepoOverride: Codable, Equatable, Sendable {
    public var requireCi: Bool?
    public var converge: Bool?
    public var maxReverifies: Int?
    public var maxRulings: Int?
    public var builder: ResolvedPick?
    public var verifier: ResolvedPick?
    public var decider: ResolvedPick?
    /// The risk keys, copied from `RepoSettings`. `autoMerge` is never written for a repo the owner locked.
    public var riskComment: Bool?
    public var autoMerge: Bool?
    public var mergeReaches: MergeReach?
    public var riskLanguage: RiskLanguage?
    public var autoMergeResumedAt: Date?
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case requireCi, converge, maxReverifies, maxRulings, builder, verifier, decider
        case riskComment, autoMerge, mergeReaches, riskLanguage, autoMergeResumedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requireCi = try c.decodeIfPresent(Bool.self, forKey: .requireCi)
        converge = try c.decodeIfPresent(Bool.self, forKey: .converge)
        maxReverifies = try c.decodeIfPresent(Int.self, forKey: .maxReverifies)
        maxRulings = try c.decodeIfPresent(Int.self, forKey: .maxRulings)
        builder = try c.decodeIfPresent(ResolvedPick.self, forKey: .builder)
        verifier = try c.decodeIfPresent(ResolvedPick.self, forKey: .verifier)
        decider = try c.decodeIfPresent(ResolvedPick.self, forKey: .decider)
        riskComment = try c.decodeIfPresent(Bool.self, forKey: .riskComment)
        autoMerge = try c.decodeIfPresent(Bool.self, forKey: .autoMerge)
        mergeReaches = try c.decodeIfPresent(MergeReach.self, forKey: .mergeReaches)
        riskLanguage = try c.decodeIfPresent(RiskLanguage.self, forKey: .riskLanguage)
        autoMergeResumedAt = try decodeWholeSecondDate(c, .autoMergeResumedAt)
    }

    // Nil stays out of the file, as the synthesized encoding did.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(requireCi, forKey: .requireCi)
        try c.encodeIfPresent(converge, forKey: .converge)
        try c.encodeIfPresent(maxReverifies, forKey: .maxReverifies)
        try c.encodeIfPresent(maxRulings, forKey: .maxRulings)
        try c.encodeIfPresent(builder, forKey: .builder)
        try c.encodeIfPresent(verifier, forKey: .verifier)
        try c.encodeIfPresent(decider, forKey: .decider)
        try c.encodeIfPresent(riskComment, forKey: .riskComment)
        try c.encodeIfPresent(autoMerge, forKey: .autoMerge)
        try c.encodeIfPresent(mergeReaches, forKey: .mergeReaches)
        try c.encodeIfPresent(riskLanguage, forKey: .riskLanguage)
        try c.encodeIfPresent(autoMergeResumedAt.map(wholeSecondISO), forKey: .autoMergeResumedAt)
    }
}

// MARK: - Part 2 (models): in ModelRouting.swift.

// MARK: - Part 1 (vaults): stubs, filled by the vault part.

public enum VaultRelocation: String, Codable, Sendable { case move, adopt }

/// Why a folder cannot be (or should not be) a project's vault.
public enum VaultFolderProblem: Equatable, Sendable {
    case cloudSynced(String)          // iCloud Drive, iCloud Desktop & Documents, Dropbox, OneDrive, Google Drive
    case insideLibrary
    case nested(String)               // inside another repo or vault
    case containsRepoOrVault(String)  // holds one below it
    case otherRemote(String)          // a repo whose origin is not the project's vault repo
    case notEmpty                     // adopt: neither empty nor a vault of this project
    case notWritable
    case sameFolder
    public var refuses: Bool { true }
}

// `vaultMoveBlockers(vault:obsidianRunning:pushing:)`, the folder checks, move and adopt: VaultRelocate.swift.

// MARK: - Part 4 (nudges and upkeep): stubs, filled by the nudges part.

/// Something waiting for Sergio that a nudge may name.
public struct WaitingItem: Equatable, Sendable {
    public var id: String
    public var project: String
    public var title: String
    public var since: Date
    public init(id: String, project: String, title: String, since: Date) { self.id = id; self.project = project; self.title = title; self.since = since }
}

/// Nudge state kept in nudges.json: when each item was last nudged.
public struct NudgeBook: Codable, Equatable, Sendable {
    public var last: [String: Date] = [:]
    public init() {}
}

// `nudgesDue` and the book's upkeep are in Nudges.swift; feature-files cleanup and the tool check in Upkeep.swift.

public func persistAppSettings(_ settings: AppSettings, at file: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(settings).write(to: file, options: .atomic)
}
