import Foundation

// Step 10: Add project… (decisions: specs/step-10-add-project-decisions.md, spec: specs/step-10-add-project.md).
// Detect what the picked folders already say, interview for the rest, lock a sheet, then run a checklist of setup steps.
// Shared shapes for the five parts; each part fills its own stubs.

// MARK: - What the dispatcher gets (overrides file, `added` section). Read by the step 10 kit.

/// One repo Add project… registered. Field names match config.json's repo entries.
public struct AddedRepo: Codable, Equatable, Sendable {
    public var business: String
    public var t3Project: String
    public var localPath: String
    public var baseBranch: String
    /// Always "C" from Add project… (only Sergio merges); kept as a field so the kit can refuse anything else.
    public var level: String = "C"
    public var autoMerge: Bool = false
    /// Nil: threads create their own worktree (a folder holding several repos, like today's multi-repo projects).
    public var worktree: String?
    public var converge: Bool = true
    public var requireCi: Bool
    public var builder: ResolvedPick
    public var verifier: ResolvedPick
    public var decider: ResolvedPick?
    /// Decider authority: "technical" by default.
    public var authority: String = "technical"
    public var repoRules: String?
    public var verifierRules: String?
    public init(business: String, t3Project: String, localPath: String, baseBranch: String, worktree: String? = nil, requireCi: Bool,
                builder: ResolvedPick, verifier: ResolvedPick, decider: ResolvedPick? = nil) {
        self.business = business; self.t3Project = t3Project; self.localPath = localPath; self.baseBranch = baseBranch
        self.worktree = worktree; self.requireCi = requireCi; self.builder = builder; self.verifier = verifier; self.decider = decider
    }
}

/// `added` in dispatcher-overrides.json.
public struct AddedSection: Codable, Equatable, Sendable {
    /// Business → WIP.
    public var businesses: [String: Int] = [:]
    /// "owner/name" → repo.
    public var repos: [String: AddedRepo] = [:]
    /// "owner/name" → ISO 8601 removal timestamp, for the dispatcher to stop work on the repo.
    public var removedRepos: [String: String]?
    public init() {}
}

/// Kept per project in projects.json (`ProjectStep9.added`): the business and repos this project added.
public struct AddedProject: Codable, Equatable, Sendable {
    public var business: String
    public var wip: Int
    public var repos: [String: AddedRepo]
    /// False after "Stop building": kept for a later restart, not written to the overrides file.
    public var building: Bool = true
    public init(business: String, wip: Int, repos: [String: AddedRepo]) { self.business = business; self.wip = wip; self.repos = repos }
}

// MARK: - Detection (part 1)

/// What one picked folder says about itself.
public struct DetectedRepo: Codable, Equatable, Sendable {
    public var folder: String
    /// "owner/name" from the GitHub origin; nil when the folder has no GitHub remote.
    public var github: String?
    public var otherRemote: String?          // a non-GitHub origin, shown, not used
    public var baseBranch: String            // origin's HEAD, else the current branch, else "main"
    public var isGit: Bool
    public var dirty: Bool
    public var stack: [String]               // e.g. ["Swift", "SwiftPM"], ["TypeScript", "pnpm"], ["Python", "uv"]
    public var ciFiles: [String]             // .github/workflows/*.yml etc.
    public var hasAgentsFile: Bool           // AGENTS.md or CLAUDE.md
    public var hasPrivacyCheck: Bool         // scripts/check-private.sh
    /// Required checks on the base branch from GitHub (rulesets + classic protection). Nil: not known (no remote or gh failed).
    public var requiredChecks: [String]?
    /// Repos inside a folder that holds several (each also detected).
    public var children: [DetectedRepo]
    /// GitHub's plan can't require checks on this private repo: CI runs but isn't enforced, and no "add a required check" card helps.
    public var planLimited: Bool = false
    /// The base branch has a commit here (a repo with no commit yet has nothing to push).
    public var baseHasCommits: Bool = true
    /// The start of README and AGENTS.md / CLAUDE.md, so the interviewer needs no file access (it runs in another T3 project,
    /// where opening these folders would wait for an approval). Optional so drafts saved before it still decode.
    public var excerpts: String?
    /// True when `requiredChecks` holds `unnamedRequiredWorkflowsName` as detection's stand-in (a ruleset requiring workflows it
    /// does not name), not as a check GitHub names. Nil in drafts saved before it.
    public var unnamedRequiredWorkflows: Bool?
    /// True when GitHub itself names a required check `unnamedRequiredWorkflowsName`. Nil in drafts saved before it.
    public var namedWorkflowsCheck: Bool?
    public init(folder: String, github: String? = nil, otherRemote: String? = nil, baseBranch: String = "main", isGit: Bool = false, dirty: Bool = false,
                stack: [String] = [], ciFiles: [String] = [], hasAgentsFile: Bool = false, hasPrivacyCheck: Bool = false, requiredChecks: [String]? = nil,
                children: [DetectedRepo] = [], planLimited: Bool = false, baseHasCommits: Bool = true, excerpts: String? = nil,
                unnamedRequiredWorkflows: Bool? = nil, namedWorkflowsCheck: Bool? = nil) {
        self.folder = folder; self.github = github; self.otherRemote = otherRemote; self.baseBranch = baseBranch; self.isGit = isGit; self.dirty = dirty
        self.stack = stack; self.ciFiles = ciFiles; self.hasAgentsFile = hasAgentsFile; self.hasPrivacyCheck = hasPrivacyCheck
        self.requiredChecks = requiredChecks; self.children = children; self.planLimited = planLimited; self.baseHasCommits = baseHasCommits
        self.excerpts = excerpts; self.unnamedRequiredWorkflows = unnamedRequiredWorkflows
        self.namedWorkflowsCheck = namedWorkflowsCheck
    }
}

/// What already exists for a project name: upgrade in place shows these as "already there".
public struct ExistingProject: Codable, Equatable, Sendable {
    public var cards: Int = 0
    public var vaultFolder: String?
    public var vaultRepo: String?
    public var business: String?             // a config.json business, or one added before
    public var repos: [String] = []          // repos config.json or an earlier Add project… already serves for it
    public var t3Projects: [String: String] = [:] // folder → T3 project id already in T3
    /// Repos in the picked folders that another business already has ("owner/name" → business).
    public var takenRepos: [String: String] = [:]
    public init() {}
}

// MARK: - The sheet he locks (parts 1, 3, 5)

public struct SheetRepo: Codable, Equatable, Sendable {
    public var folder: String
    /// "owner/name". When `createRemote`, the repo Add project… will create (private).
    public var github: String
    public var createRemote: Bool
    public var baseBranch: String
    public var requireCi: Bool
    /// True when GitHub showed no required check: an onboarding card asks for one.
    public var needsRequiredCheck: Bool
    /// An existing T3 project id for this folder; nil: one is created.
    public var t3Project: String?
    public var worktree: String?
    public var repoRules: String
    public var verifierRules: String
    /// GitHub's plan can't require checks on this (private) repo: no required check, CI not required.
    public var planLimited: Bool = false
    public init(folder: String, github: String, createRemote: Bool, baseBranch: String, requireCi: Bool, needsRequiredCheck: Bool,
                t3Project: String? = nil, worktree: String? = nil, repoRules: String = "", verifierRules: String = "", planLimited: Bool = false) {
        self.folder = folder; self.github = github; self.createRemote = createRemote; self.baseBranch = baseBranch; self.requireCi = requireCi
        self.needsRequiredCheck = needsRequiredCheck; self.t3Project = t3Project; self.worktree = worktree; self.repoRules = repoRules; self.verifierRules = verifierRules
        self.planLimited = planLimited
    }

    public var rulesKey: String { folder.isEmpty ? github : folder }
}

public struct ProjectSheet: Codable, Equatable, Sendable {
    public var name: String
    public var business: String              // name lower-cased by default
    public var wip: Int = 2
    public var purpose: String = ""          // from the interview, one short paragraph
    public var risk: String = ""             // what can go wrong, in his words
    public var repos: [SheetRepo] = []
    public var stages: Set<StageKind> = [.prod]
    public var devName: String?, devURL: String?, prodName: String?, prodURL: String?
    public var vaultOwner: String?           // GitHub owner for the vault repo and new repos
    public var existing = ExistingProject()
    public var usesGitHubWorkspace: Bool { !repos.isEmpty && repos.allSatisfy { $0.folder.isEmpty } }
    public init(name: String, business: String) { self.name = name; self.business = business }
}

/// Plain-English problems that block locking (empty name, a business clash, a repo another project uses, no repo…).
/// `otherBusinesses`: other projects' businesses; `otherRepos`: "owner/name" → the project that uses it; `detected`: what the
/// picked folders said (a folder that is not a repo, an origin elsewhere, a repo with no commit to push).
public func sheetProblems(_ sheet: ProjectSheet, otherBusinesses: Set<String>, otherRepos: [String: String], detected: [DetectedRepo] = []) -> [String] {
    var problems: [String] = []
    func add(_ p: String) { if !problems.contains(p) { problems.append(p) } }
    if let p = groupNameProblem(sheet.name, .project) { add(p) }
    let business = normalizedBusiness(sheet.business), name = normalizedBusiness(sheet.name)
    let isNew = sheet.existing.business.map(normalizedBusiness) != business
    if business.isEmpty { add(coreText("Give it a business.", table: "AddProject")) }
    else if isNew {
        if otherBusinesses.contains(where: { let o = normalizedBusiness($0); return o == business || o + "s" == business || business + "s" == o }) {
            add(coreText("Another project already uses the business \"%@\".", table: "AddProject", sheet.business))
        } else if name != business { // a new business matches card titles by its exact name (step 10 kit: no plural rule)
            add(coreText("The business must be the project name: the dispatcher finds cards by [%@].", table: "AddProject", sheet.name.trimmingCharacters(in: .whitespaces)))
        }
    }
    if isNew, !(1...5).contains(sheet.wip) { add(coreText("WIP must be 1 to 5.", table: "AddProject")) } else if sheet.wip < 1 { add(coreText("WIP must be at least 1.", table: "AddProject")) }
    let all = detected.flatMap { [$0] + $0.children }
    for d in detected where !d.isGit && d.children.isEmpty { add(coreText("%@ is not a git repo.", table: "AddProject", shortName(d.folder))) }
    if sheet.repos.isEmpty { add(coreText("Pick a folder with at least one git repo.", table: "AddProject")) }
    let others = Dictionary(otherRepos.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
    let taken = Dictionary(sheet.existing.takenRepos.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
    let mine = Set(sheet.existing.repos.map { $0.lowercased() })
    var seen: Set<String> = []
    for r in sheet.repos {
        let key = r.github.lowercased(), d = all.first { $0.folder == r.folder }, n = shortName(r.folder)
        if d?.isGit == false { add(coreText("%@ is not a git repo.", table: "AddProject", n)) }
        if let p = others[key], !mine.contains(key) { add(coreText("%@ is already used by %@.", table: "AddProject", r.github, p)) }
        else if let b = taken[key] { add(coreText("%@ is already used by %@.", table: "AddProject", r.github, b)) }
        if let o = d?.otherRemote { add(coreText("%@: origin points elsewhere: %@.", table: "AddProject", n, remoteParts(o)?.host ?? o)) }
        if r.createRemote, !r.github.contains("/") {
            add(coreText("Owner on GitHub is empty: fill it in, and the new repo becomes <owner>/%@.", table: "AddProject", r.github))
        } else if r.createRemote, !isGitHubRepoName(r.github) {
            add(coreText("GitHub repo \"%@\" isn't a name GitHub accepts: owner/name, with letters, digits, - . or _.", table: "AddProject", r.github))
        }
        if !r.createRemote, let d, d.isGit, d.github == nil {
            add(coreText("%@ has no GitHub remote: keep \"Create it on GitHub\" on, or add an origin and start again.", table: "AddProject", n))
        }
        if r.createRemote, d?.baseHasCommits == false { add(coreText("%@ has no commits on %@ yet: commit first.", table: "AddProject", n, r.baseBranch)) }
        if !seen.insert(key).inserted { add(coreText("Two repos are both %@.", table: "AddProject", key)) }
    }
    return problems
}

/// Things to know before locking that don't block it: uncommitted work setup won't push, CI the plan can't enforce.
/// `waiting`: To Do and Ready cards of this project on the sheet's repos (`waitingBuildable`).
public func sheetNotes(_ sheet: ProjectSheet, detected: [DetectedRepo], waiting: Int = 0) -> [String] {
    let all = detected.flatMap { [$0] + $0.children }
    var notes: [String] = []
    if waiting > 0 {
        notes.append(addProjectCount("%lld waiting cards of this project become buildable.", one: "%lld waiting card of this project becomes buildable.", waiting))
    }
    for r in sheet.repos {
        let d = all.first { $0.folder == r.folder }, n = shortName(r.folder)
        if r.createRemote, d?.dirty == true { notes.append(coreText("%@ has uncommitted changes; only commits are pushed.", table: "AddProject", n)) }
        if r.planLimited || d?.planLimited == true {
            notes.append(coreText("%@: GitHub's plan doesn't allow required checks on this private repo; CI runs but isn't enforced.", table: "AddProject", n))
        }
    }
    return notes
}

/// To Do and Ready cards of the sheet's project whose Repo line is one of its repos (any case): what locking makes buildable.
public func waitingBuildable(_ tasks: [TaskItem], sheet: ProjectSheet) -> Int {
    let repos = Set(sheet.repos.map { $0.github.lowercased() }), name = normalizedBusiness(sheet.name)
    return tasks.filter { [.toDo, .ready].contains($0.list) && normalizedBusiness($0.project) == name && $0.repo.map { repos.contains($0.lowercased()) } == true }.count
}

/// `text`, written with `language`'s plural rules and digits, with the count `n` rewritten the way `numbers` writes it
/// (١٬٢٣٤ in ar_EG, 1 234 in ru_RU). Formatting with the user's own locale instead would pick that locale's plural rule
/// (Russian 21 is "one"). Same approach as CF-220's `countText`.
public func withUserDigits(_ text: String, _ n: Int, language: String, numbers: Locale = .current) -> String {
    let asLanguage = shownNumber(n, Locale(identifier: language)), asUser = shownNumber(n, numbers)
    guard asLanguage != asUser, let range = text.range(of: asLanguage) else { return text }
    return text.replacingCharacters(in: range, with: asUser)
}

/// One plural key (`%lld`, one/other in the catalog): the plural form follows `language`, the count `numbers`' digits.
/// The app's hook returns the catalog's plural format; with no hook, English picks `one` for 1 here, as before.
func addProjectCount(_ key: String, one: String, _ n: Int, language: String = Deliverable.appLanguage, numbers: Locale = .current) -> String {
    let format = CoreText.current?(key, "AddProject") ?? (n == 1 ? one : key)
    return withUserDigits(String(format: format, locale: Locale(identifier: language), arguments: [n]), n, language: language, numbers: numbers)
}

/// A business key as the dispatcher compares it: trimmed, inner spaces collapsed, lower-cased.
public func normalizedBusiness(_ s: String) -> String {
    s.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
}

private func shortName(_ folder: String) -> String { URL(fileURLWithPath: folder).lastPathComponent }

/// The sheet after he changes "Owner on GitHub": every repo still to be created follows the owner (a name he typed by hand
/// under another owner stays as it is).
public func sheetWithOwner(_ sheet: ProjectSheet, from old: String?) -> ProjectSheet {
    var s = sheet
    let owner = (s.vaultOwner ?? "").trimmingCharacters(in: .whitespaces)
    for i in s.repos.indices where s.repos[i].createRemote {
        let g = s.repos[i].github, parts = g.split(separator: "/", maxSplits: 1).map(String.init)
        let name = parts.count == 2 ? parts[1] : g
        guard parts.count < 2 || parts[0].lowercased() == (old ?? "").lowercased() else { continue }
        s.repos[i].github = owner.isEmpty ? name : "\(owner)/\(name)"
    }
    return s
}

/// "owner/name" GitHub accepts: an owner of letters, digits and single inner hyphens (up to 39), a name of letters, digits, - . _ (up to 100, not . or ..).
func isGitHubRepoName(_ s: String) -> Bool {
    let parts = s.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let owner = parts.first, let name = parts.last else { return false }
    let ownerOK = owner.count <= 39 && owner.wholeMatch(of: /[A-Za-z0-9]+(-[A-Za-z0-9]+)*/) != nil
    let nameOK = name.count <= 100 && name != "." && name != ".." && name.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil
    return ownerOK && nameOK
}

/// The first sheet from detection and what exists (part 1). One repo per git repo picked or found one level down (a plain folder
/// gives none: `sheetProblems` names it). A repo without a GitHub remote gets `<owner>/<folder name>` to create. CI is required when
/// GitHub requires checks; a required check is asked for when GitHub says there is none, or the repo is new, unless the plan can't
/// require one (`ownerPlanLimited` for new repos: see `ownerPlanLimited(owner:runner:)`). `worktree` stays nil, as on every repo
/// config.json serves today: threads make their own worktree.
public func draftSheet(name: String, detected: [DetectedRepo], existing: ExistingProject, owner: String?, ownerPlanLimited: Bool = false) -> ProjectSheet {
    var sheet = ProjectSheet(name: name, business: existing.business ?? normalizedBusiness(name))
    sheet.vaultOwner = owner
    sheet.existing = existing
    func t3(_ folder: String) -> String? {
        existing.t3Projects[folder] ?? existing.t3Projects.first { $0.key.lowercased() == folder.lowercased() }?.value
    }
    let repos = detected.flatMap { d in d.isGit ? [(d, nil as String?)] : d.children.filter(\.isGit).map { ($0, d.folder as String?) } }
    sheet.repos = repos.map { d, parent in
        let slug = shortName(d.folder).lowercased().replacingOccurrences(of: " ", with: "-")
        let create = d.github == nil, limited = d.planLimited || (create && ownerPlanLimited)
        return SheetRepo(folder: d.folder, github: d.github ?? (owner.map { "\($0)/\(slug)" } ?? slug), createRemote: create, baseBranch: d.baseBranch,
                         requireCi: !limited && !(d.requiredChecks ?? []).isEmpty, needsRequiredCheck: !limited && (create || d.requiredChecks == []),
                         t3Project: t3(d.folder) ?? parent.flatMap(t3), worktree: nil,
                         repoRules: defaultRepoRules, verifierRules: defaultVerifierRules, planLimited: limited)
    }
    // Filled now so he only checks and changes; the interviewer's draft replaces whatever he has not edited.
    sheet.purpose = defaultPurpose(detected)
    sheet.risk = defaultRisk(sheet)
    return sheet
}

/// Rules every new repo starts with: only limits, never a loosening. The interviewer's draft may add to them.
public let defaultRepoRules = """
- Work only in this repo; don't touch other projects' folders or repos.
- Never read, print or commit secrets (.env files, keys, tokens).
- Don't change CI, branch protection, deploy or cloud settings unless the card asks for it.
"""
public let defaultVerifierRules = """
- Run the repo's build and tests; any failure is a FAIL.
- The diff stays within the card's scope and adds no secrets.
"""

/// The first prose paragraph of a README (no headings, badges, code or HTML), as a starting purpose.
public func defaultPurpose(_ detected: [DetectedRepo]) -> String {
    let all = detected.flatMap { [$0] + $0.children }
    for d in all {
        guard let ex = d.excerpts, let start = ex.range(of: ":\n"), ex.hasPrefix("README") else { continue }
        let body = ex[start.upperBound...].components(separatedBy: "\n\n").first { p in
            let t = p.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty && !t.hasPrefix("#") && !t.hasPrefix("[!") && !t.hasPrefix("![") && !t.hasPrefix("<") && !t.hasPrefix("```") && !t.hasPrefix("|")
                && t.count >= 20 && !t.hasSuffix(":")
        }
        if let body { return String(body.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(600)) }
    }
    return ""
}

/// What detection can already say could go wrong, one line each.
public func defaultRisk(_ sheet: ProjectSheet) -> String {
    var lines: [String] = []
    for r in sheet.repos {
        if r.createRemote { lines.append(coreText("%@ is new on GitHub: its first push sends the whole history, so private words must not be in it.", table: "AddProject", r.github)) }
        if r.planLimited { lines.append(coreText("%@: GitHub's plan can't require checks on this private repo, so a red CI does not block a merge.", table: "AddProject", r.github)) }
        else if r.needsRequiredCheck { lines.append(coreText("%@ has no required check on %@ yet: until one exists, CI can't hold a PR back.", table: "AddProject", r.github, r.baseBranch)) }
    }
    if !sheet.existing.repos.isEmpty || sheet.existing.cards > 0 {
        lines.append(coreText("It already has cards or repos on the board: registering it can make waiting cards buildable.", table: "AddProject"))
    }
    return lines.map { "- " + $0 }.joined(separator: "\n")
}

// MARK: - Setup checklist (part 2)

public enum SetupStepKind: Codable, Equatable, Hashable, Sendable {
    case settings                    // projects.json: stages, environments, vault owner, step 9 defaults
    case vault                       // vault folder (existing kept) and its private repo offer (step 8 flow)
    case createRemote(repo: String)  // gh repo create --private (asks)
    case push(repo: String)          // add origin, push the base branch (asks; check-private first when present)
    case t3Workspace                 // One shared T3 workspace for the GitHub repos
    case t3Project(folder: String)   // `t3 project add <folder>`, then the id from `t3ctl projects`
    case dispatcher                  // ProjectStep9.added → overrides file
    case onboardingCards             // AGENTS.md / CLAUDE.md per repo, required check where missing
    case starterNote                 // vault "Project Overview.md"
}

public enum SetupStepState: Codable, Equatable, Sendable {
    case waiting, needsApproval, running, done(String), failed(String), skipped(String)
}

public struct SetupStep: Codable, Equatable, Sendable, Identifiable {
    public var kind: SetupStepKind
    public var state: SetupStepState = .waiting
    public var id: String { "\(kind)" }
    public init(kind: SetupStepKind, state: SetupStepState = .waiting) { self.kind = kind; self.state = state }
}

/// The steps a locked sheet needs, in order, skipping what already exists (part 2).
/// `detected`: a repo inside a picked folder holding several gets that folder's one T3 project (`t3Folder`).
public func setupPlan(_ sheet: ProjectSheet, detected: [DetectedRepo] = []) -> [SetupStep] {
    let e = sheet.existing
    var steps = [SetupStep(kind: .settings)]
    if let folder = e.vaultFolder, let repo = e.vaultRepo {
        steps.append(SetupStep(kind: .vault, state: .skipped(coreText("The vault (%@) and its private repo %@ are already there.", table: "AddProject", folder, repo))))
    } else {
        steps.append(SetupStep(kind: .vault))
    }
    if sheet.usesGitHubWorkspace {
        steps.append(SetupStep(kind: .t3Workspace))
    } else {
        for r in sheet.repos where r.createRemote {
            steps.append(SetupStep(kind: .createRemote(repo: r.github), state: .needsApproval))
            steps.append(SetupStep(kind: .push(repo: r.github), state: .needsApproval))
        }
        var folders: Set<String> = []
        for r in sheet.repos where r.t3Project == nil {
            let folder = t3Folder(for: r.folder, detected: detected)
            guard folders.insert(folder).inserted else { continue }
            if let id = e.t3Projects[folder] ?? e.t3Projects[r.folder] {
                steps.append(SetupStep(kind: .t3Project(folder: folder), state: .skipped(coreText("T3 already has this folder as project %@.", table: "AddProject", id))))
            } else {
                steps.append(SetupStep(kind: .t3Project(folder: folder)))
            }
        }
    }
    let served = Set(e.repos)
    if let b = e.business, b.lowercased() == sheet.business.lowercased(), !sheet.repos.isEmpty, sheet.repos.allSatisfy({ served.contains($0.github) }) {
        steps.append(SetupStep(kind: .dispatcher, state: .skipped(coreText("The dispatcher already takes %@ cards for every repo.", table: "AddProject", b))))
    } else {
        steps.append(SetupStep(kind: .dispatcher))
    }
    steps.append(SetupStep(kind: .onboardingCards))
    steps.append(SetupStep(kind: .starterNote))
    return steps
}

/// Add project… as saved in Application Support (project-drafts.json), so a half-done setup survives a restart.
public struct ProjectDraft: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var folders: [String]
    public var detected: [DetectedRepo] = []
    public var sheet: ProjectSheet?
    public var asked: [String] = []          // interviewer questions so far (part 3 shapes these)
    public var answers: [String] = []
    public var locked = false
    public var steps: [SetupStep] = []
    public var thread: String?               // the interviewer's T3 thread
    /// Sheet fields he edited ("purpose", "risk", "stages", "devName", "prodName", "repos.<folder>.repoRules", …): the interviewer's
    /// proposal never overwrites them.
    public var edited: Set<String> = []
    /// Repos Cherry Flow created on GitHub, and folders it asked T3 to add: a Retry trusts the first and only looks the second up.
    public var createdRepos: Set<String> = []
    public var t3Added: Set<String> = []
    /// The language the interviewer writes in, from the app's language when the sheet opened. Nil for older drafts: English.
    public var language: OutputLanguage?
    public var created: Date
    public init(id: String, folders: [String], created: Date) { self.id = id; self.folders = folders; self.created = created }
}

// MARK: - Interview (part 3)

/// One interviewer question, shown like New Feature's: the question, why it matters, suggested answers.
public struct ProjectQuestion: Codable, Equatable, Sendable {
    public var question: String
    public var why: String
    public var options: [String]
    public init(question: String, why: String = "", options: [String] = []) { self.question = question; self.why = why; self.options = options }
}

/// What the interviewer replied this turn: a question, or a proposal to lock with sheet changes.
public enum ProjectInterviewTurn: Equatable, Sendable {
    case ask(ProjectQuestion)
    /// Ready to lock: purpose, risk, rules per repo ("owner/name" → (repoRules, verifierRules)), stages and names it proposes.
    case propose(purpose: String, risk: String, rules: [String: [String]], stages: Set<StageKind>, devName: String?, prodName: String?, checks: [String] = [])
}

/// The interviewer's first prompt: detection, what exists, what to ask and the reply format (part 3).
public func projectInterviewPrompt(sheet: ProjectSheet, detected: [DetectedRepo], language: OutputLanguage = .en) -> String {
    inLanguage(projectInterviewPromptBody(sheet: sheet, detected: detected), language, alsoVerbatim: projectVerbatim)
}

/// The next turn's prompt after his answer (part 3).
/// `asked`: questions asked so far.
public func projectInterviewTurnPrompt(answer: String, sheet: ProjectSheet, asked: Int = 0, language: OutputLanguage = .en) -> String {
    inLanguage(projectInterviewTurnPromptBody(answer: answer, sheet: sheet, asked: asked), language, alsoVerbatim: projectVerbatim)
}

/// What the Add project interviewer keeps in English beyond the shared list: repo names and stage values are read by the app.
private let projectVerbatim = ["repo names (`owner/name`)", "the `stages` values `local`, `dev` and `prod`"]

/// The interviewer's reply, read from between `=== REPLY ===` and `=== END ===` (part 3). Nil: not readable; ask once to fix.
/// `repos`: the sheet's "owner/name"s; when given, rule keys must be one of them (any case) and come back in the sheet's spelling.
public func parseProjectTurn(_ reply: String, repos: [String] = []) -> ProjectInterviewTurn? { parseProjectTurnBody(reply, repos: repos) }

/// The vault's "Project Overview.md" from the locked sheet (part 3). `projectOverviewNote(_:detected:now:)` adds stacks and required checks.
public func projectOverviewNote(_ sheet: ProjectSheet, now: Date) -> String { projectOverviewNote(sheet, detected: [], now: now) }

/// Onboarding cards for a locked sheet: (title, description) in the board's card format (part 3).
/// Only repos in `ready` (remote created and pushed, or not needed) get cards; one whose detection found AGENTS.md or CLAUDE.md gets no AGENTS.md card.
public func onboardingCards(_ sheet: ProjectSheet, detected: [DetectedRepo], ready: Set<String>) -> [(title: String, desc: String)] { onboardingCardsBody(sheet, detected: detected, ready: ready) }
