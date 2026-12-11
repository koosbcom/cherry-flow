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
    /// Roles the dispatcher runs (written to the overrides file); the rest run inside the app.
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
    public init() {}
}

/// `settings.json` in Application Support.
public struct AppSettings: Codable, Equatable, Sendable {
    public var models = RoleModels.defaults
    public var quota = QuotaBand()
    public var nudges = NudgeSettings()
    public var vaultSync = VaultSyncSettings()
    public var upkeep = UpkeepSettings()
    public var repos: [String: RepoSettings] = [:]
    public init() {}

    // Old or partial files decode with defaults for what they lack.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        models = try c.decodeIfPresent(RoleModels.self, forKey: .models) ?? .defaults
        quota = try c.decodeIfPresent(QuotaBand.self, forKey: .quota) ?? QuotaBand()
        nudges = try c.decodeIfPresent(NudgeSettings.self, forKey: .nudges) ?? NudgeSettings()
        vaultSync = try c.decodeIfPresent(VaultSyncSettings.self, forKey: .vaultSync) ?? VaultSyncSettings()
        upkeep = try c.decodeIfPresent(UpkeepSettings.self, forKey: .upkeep) ?? UpkeepSettings()
        repos = try c.decodeIfPresent([String: RepoSettings].self, forKey: .repos) ?? [:]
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
    /// Fallback order per dispatcher role (resolved ids), replacing config.json's `fallback.<role>` when present.
    public var fallback: [String: [ResolvedPick]] = [:]
    /// Replaces config.json's `fallback.waitMinutes` (from `QuotaBand.coolDownMinutes`).
    public var fallbackWaitMinutes: Int?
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
    public init() {}
}

// MARK: - Part 2 (models): stubs, filled by the models part.

/// Alias → full id for the provider ("opus" → "claude-opus-5-5"). An id that is not an alias comes back unchanged.
public func resolveModelID(_ pick: ModelPick) -> String { pick.model }

/// The pick for a role, most specific first: repo override (dispatcher roles), else project override, else global, else nil.
/// Nil for a dispatcher role means config.json keeps its own.
public func modelPick(_ role: ModelRole, settings: AppSettings, project: ProjectStep9?, repo: String?) -> ModelPick? {
    settings.models[role]
}

/// The t3ctl arguments that choose the model for a role: `--provider p --model id [--effort e]`.
public func modelArguments(_ pick: ModelPick, effort: Bool = true) -> [String] {
    ["--provider", pick.provider, "--model", resolveModelID(pick)] + (effort ? (pick.effort.map { ["--effort", $0.rawValue] } ?? []) : [])
}

/// Problems with a settings change, in plain words (unknown model, reviewer on the author's provider, fallback over 3…).
public func modelSettingsProblems(_ settings: AppSettings, projects: [String: ProjectStep9], known: [String: [String]]?) -> [String] { [] }

/// The overrides file from Cherry Flow's settings. `businessOf` maps a project name to its dispatcher business (or nil).
public func dispatcherOverrides(settings: AppSettings, projects: [String: ProjectStep9], vaultFolders: [String: String], businessOf: (String) -> String?) -> DispatcherOverrides {
    DispatcherOverrides()
}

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

/// What blocks a move right now (Obsidian running, a git lock, a push in progress), in plain words. Empty: go.
public func vaultMoveBlockers(vault: URL, obsidianRunning: Bool, pushing: Bool) -> [String] { [] }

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

/// The items to nudge now, given the settings, each project's factor, quiet hours and the book.
public func nudgesDue(_ items: [WaitingItem], settings: NudgeSettings, factors: [String: Double], book: NudgeBook, now: Date, calendar: Calendar = .current) -> [WaitingItem] { [] }
