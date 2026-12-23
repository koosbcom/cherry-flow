import Foundation

// CF-422: Settings › Projects › <project> › Repos › Add repo…. A project that already exists gets one more repo through the
// per-repo steps of Add project… only (create, push, T3 project, dispatcher, onboarding cards). Vault, interview, settings and the
// starter note belong to the project and are left alone.

// MARK: - Which repos a project has

/// Where a repo of a project comes from, as Settings › Projects › Repos labels it.
public enum RepoSource: String, Codable, Equatable, Sendable {
    case config, added, cards
    public var label: String {
        switch self {
        case .config: coreText("config.json", table: "AddRepo")
        case .added: coreText("added in Cherry Flow", table: "AddRepo")
        case .cards: coreText("from its cards", table: "AddRepo")
        }
    }
}

public struct ProjectRepo: Equatable, Sendable {
    public var repo: String
    public var source: RepoSource
    public init(repo: String, source: RepoSource) { self.repo = repo; self.source = source }
}

/// The plan check's repos for a project (`AppModel.featureRepos`): the served repos its cards use or it added, else every served repo.
public func planCheckRepos(project: String, served: [String], cardRepos: Set<String>, added: Set<String>) -> [String] {
    let all = served.sorted()
    let own = all.filter { cardRepos.contains($0) || added.contains($0) }
    return own.isEmpty ? all : own
}

/// The repos a project can use, each with its source. Eligible: what the plan check counts (`planCheckRepos`, its fallback
/// included) plus config.json's repos of its business, less any repo another project owns. Ownership: config.json decides first
/// (a repo it gives a business belongs to that business, whatever an `added` entry says); a repo it serves with no business is
/// claimed by no one; otherwise another building project's `added` claims it. Sources: config.json for every repo it serves,
/// then added, then cards. `configRepos`: config.json's repo → business (repos with a business); `configServed`: every repo
/// config.json serves, with or without a business.
public func projectRepoSources(project: String, business: String?, served: Set<String>, configRepos: [String: String],
                               projects: [String: ProjectStep9], cardRepos: Set<String>, configServed: Set<String> = []) -> [ProjectRepo] {
    let me = normalizedBusiness(project), biz = business.map(normalizedBusiness)
    let mine = projects.first { normalizedBusiness($0.key) == me }?.value.added.flatMap { $0.building ? $0 : nil }
    let configOwner = Dictionary(configRepos.map { ($0.key.lowercased(), normalizedBusiness($0.value)) }, uniquingKeysWith: { a, _ in a })
    let inConfig = Set(configServed.map { $0.lowercased() }).union(configOwner.keys)
    func claimed(_ repo: String) -> Bool {
        let k = repo.lowercased()
        if let owner = configOwner[k] { return owner != biz }
        if inConfig.contains(k) { return false }
        return projects.contains { name, s in
            normalizedBusiness(name) != me && s.added?.building == true && s.added?.repos.keys.contains { $0.lowercased() == k } == true
        }
    }
    // Claimed repos leave first, so an old card naming another project's repo can't switch the fallback off.
    let free = served.filter { !claimed($0) }
    let planned = planCheckRepos(project: project, served: Array(free), cardRepos: cardRepos, added: Set(mine?.repos.keys.map { $0 } ?? []))
    let ownConfig = served.filter { configOwner[$0.lowercased()] != nil && configOwner[$0.lowercased()] == biz }
    var out: [String: RepoSource] = [:]
    for repo in Set(planned).union(ownConfig) where !claimed(repo) {
        if inConfig.contains(repo.lowercased()) { out[repo] = .config }
        else if mine?.repos[repo] != nil { out[repo] = .added }
        else { out[repo] = .cards }
    }
    return out.sorted { $0.key.lowercased() < $1.key.lowercased() }.map { ProjectRepo(repo: $0.key, source: $0.value) }
}

// MARK: - May Add repo… open

public enum AddRepoGate: Equatable, Sendable {
    /// The project builds an added business, or config.json serves its business.
    case open
    /// The sample board registers nothing.
    case sample
    /// After Stop building: merging would drop the earlier repos, so Add project… registers it again first.
    case stopped
    /// Neither the dispatcher nor Add project… knows the project.
    case unregistered
}

/// `added`: the project's step 9 `added` section; `configBusiness`: its business in config.json, nil when it has none.
/// `allowUnregistered`: true from the project hover card and sidebar context menu (CF-500), so an existing sidebar project can
/// make its first association without going through Add project… first; stopped projects and the sample board stay refused.
public func addRepoGate(project: String, added: AddedProject?, configBusiness: String?, sample: Bool,
                        allowUnregistered: Bool = false) -> AddRepoGate {
    if sample { return .sample }
    if let added { return added.building ? .open : .stopped }
    if configBusiness != nil || allowUnregistered { return .open }
    return .unregistered
}

/// What Settings says instead of opening the folder picker; nil when it opens.
public func addRepoRefusal(_ gate: AddRepoGate, project: String) -> String? {
    switch gate {
    case .open: nil
    case .sample: coreText("Sample board: nothing is registered for real", table: "AddRepo")
    case .stopped: coreText("%@ stopped building. Start it again with Add project… to add repos.", table: "AddRepo", project)
    case .unregistered: coreText("%@ is not registered with the dispatcher yet. Register it with Add project… first.", table: "AddRepo", project)
    }
}

// MARK: - The rows and their problems

/// One row per git repo picked, or found one level down in a folder holding several (as Add project… does).
/// Plain non-git folders without git children are returned by `addRepoPlainFolders(detected:)` instead (CF-500).
/// A repo without origin is created under `owner`.
public func addRepoRows(detected: [DetectedRepo], existing: ExistingProject, owner: String?, ownerPlanLimited: Bool = false) -> [SheetRepo] {
    draftSheet(name: "", detected: detected, existing: existing, owner: owner, ownerPlanLimited: ownerPlanLimited).repos
}

/// A GitHub repo is registered without a permanent checkout.
public func addRepoRow(github: String, baseBranch: String) -> SheetRepo {
    SheetRepo(folder: "", github: github, createRemote: false, baseBranch: baseBranch,
              requireCi: false, needsRequiredCheck: false)
}

/// Standardizes a local folder path for deduplication and persistence.
public func normalizeLinkedFolder(_ path: String) -> String {
    let p = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    return p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
}

/// True only when `path` currently exists on a mounted volume that ignores case (CF-500 F4).
/// If `path` is missing (for example on an unmounted volume), walking up to `/Volumes` or `/` would read the root volume's
/// case-insensitivity and silently collapse distinct saved paths; returning false preserves saved links until remounted.
public func linkedFolderIgnoresCase(_ path: String) -> Bool {
    let normalized = normalizeLinkedFolder(path)
    guard FileManager.default.fileExists(atPath: normalized) else { return false }
    return folderIgnoresCase(normalized)
}

/// Comparison key for a normalized folder path: lowercased only when its volume ignores case (CF-500 F4).
private func folderMatchKey(_ path: String, ignoresCase: (String) -> Bool) -> String {
    ignoresCase(path) ? path.lowercased() : path
}

/// Picked folders that are neither git repos nor parents of git repos (CF-500): linked directly to the project without Git.
public func addRepoPlainFolders(detected: [DetectedRepo], ignoresCase: (String) -> Bool = linkedFolderIgnoresCase) -> [String] {
    var seen: Set<String> = []
    var out: [String] = []
    for d in detected where !d.isGit && !d.children.contains(where: \.isGit) {
        let path = normalizeLinkedFolder(d.folder)
        if seen.insert(folderMatchKey(path, ignoresCase: ignoresCase)).inserted { out.append(path) }
    }
    return out
}

/// Problems per plain folder, keyed by normalized path. Refuses folders already linked to this project.
public func addRepoFolderProblems(_ folders: [String], project: String, ownFolders: [String] = [],
                                  ignoresCase: (String) -> Bool = linkedFolderIgnoresCase) -> [String: [String]] {
    let own = Set(ownFolders.map { folderMatchKey(normalizeLinkedFolder($0), ignoresCase: ignoresCase) })
    var out: [String: [String]] = [:]
    for raw in folders {
        let path = normalizeLinkedFolder(raw)
        if own.contains(folderMatchKey(path, ignoresCase: ignoresCase)) {
            out[path] = [coreText("%@ is already one of %@'s folders.", table: "AddRepo", path, project)]
        }
    }
    return out
}

/// The project's linked plain folders, deduplicated and normalized.
public func projectLinkedFolders(_ step9: ProjectStep9?, ignoresCase: (String) -> Bool = linkedFolderIgnoresCase) -> [String] {
    var seen: Set<String> = []
    var out: [String] = []
    for raw in step9?.folders ?? [] where !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        let path = normalizeLinkedFolder(raw)
        if seen.insert(folderMatchKey(path, ignoresCase: ignoresCase)).inserted { out.append(path) }
    }
    return out
}

/// Merges newly picked plain folders into the project's existing linked folders without dropping or duplicating any.
public func mergedProjectFolders(_ newFolders: [String], into existing: [String]?,
                                 ignoresCase: (String) -> Bool = linkedFolderIgnoresCase) -> [String] {
    var out: [String] = []
    var seen: Set<String> = []
    for raw in (existing ?? []) + newFolders where !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        let path = normalizeLinkedFolder(raw)
        if seen.insert(folderMatchKey(path, ignoresCase: ignoresCase)).inserted { out.append(path) }
    }
    return out
}

/// CF-500 F5: rewrites an active Add repo… target project (in-flight read and/or open draft) when the project is renamed.
public func renameAddRepoTarget(readingProject: inout String?, draft: inout RepoDraft?, from: String, to: String) {
    if let p = readingProject, sameName(p, from) { readingProject = to }
    if var d = draft, sameName(d.project, from) {
        d.project = to
        draft = d
    }
}

/// CF-500 F5: refuses writing when the Add repo… target project no longer exists on the board.
public func addRepoMissingProjectRefusal(_ project: String, knownProjects: [String]) -> String? {
    guard !knownProjects.contains(where: { sameName($0, project) }) else { return nil }
    return coreText("%@ no longer exists on the board.", table: "AddRepo", project)
}

/// Problems per row, keyed by the row's `github`; a row with none is absent. The same checks Add project… makes (`sheetProblems`
/// for the folder and GitHub, `repoProblems` for what the dispatcher kit would drop). `otherRepos`: "owner/name" → the project
/// that uses it; `configRepos`: config.json's repos; `configTaken`: its T3 projects and folders.
/// `ownRepos`: the repos the project already added (any spelling of one is refused, so the earlier entry is never overwritten).
public func addRepoProblems(_ rows: [SheetRepo], project: String, detected: [DetectedRepo], otherRepos: [String: String],
                            configRepos: Set<String>, configTaken: Set<String>, ownRepos: Set<String> = []) -> [String: [String]] {
    let ownKeys = Set(ownRepos.map { $0.lowercased() })
    let all = detected.flatMap { [$0] + $0.children }
    var out: [String: [String]] = [:]
    func add(_ key: String, _ p: String) { if out[key]?.contains(p) != true { out[key, default: []].append(p) } }
    // The project and its business exist: only the row's own checks of sheetProblems are kept.
    let business = normalizedBusiness(project)
    for r in rows {
        var sheet = ProjectSheet(name: project, business: business)
        sheet.existing.business = business
        sheet.repos = [r]
        let own = all.filter { $0.folder == r.folder }
        let projectWide = Set(sheetProblems(ProjectSheet(name: project, business: business), otherBusinesses: [], otherRepos: [:]))
        for p in sheetProblems(sheet, otherBusinesses: [], otherRepos: otherRepos, detected: own) where !projectWide.contains(p) { add(r.github, p) }
        // Picks and the T3 project come later (Settings ▸ Models and the T3 step): stand-ins keep their checks out of the row.
        let stand = AddedRepo(business: business, t3Project: r.t3Project ?? "to be made in T3", localPath: r.folder, baseBranch: r.baseBranch,
                              requireCi: r.requireCi, builder: ResolvedPick(provider: "claudeAgent", model: "builder"),
                              verifier: ResolvedPick(provider: "codex", model: "verifier"))
        for p in repoProblems(r.github, stand, configRepos: configRepos, configTaken: configTaken, others: []) {
            add(r.github, p + ".")
        }
        if ownKeys.contains(r.github.lowercased()) {
            add(r.github, coreText("%@ is already one of %@'s repos.", table: "AddRepo", r.github, project))
        }
        if !isPushableBranch(r.baseBranch) {
            add(r.github, coreText("\"%@\" is not a branch name Git takes: use letters, digits, / - _ or . (no spaces, no : or ..).", table: "AddRepo", r.baseBranch))
        }
    }
    var seen: Set<String> = []
    for r in rows where !seen.insert(r.github.lowercased()).inserted {
        add(r.github, coreText("Two repos are both %@.", table: "AddProject", r.github.lowercased()))
    }
    return out
}

/// A branch name `git check-ref-format --branch` takes and `pushBase` will push (no leading + or -, no :).
public func isPushableBranch(_ b: String) -> Bool {
    guard !b.isEmpty, !b.hasPrefix("-"), !b.hasPrefix("+"), !b.hasPrefix("/"), !b.hasSuffix("/"), !b.hasSuffix("."), !b.hasSuffix(".lock"),
          b != "@", b != "HEAD", !b.contains(".."), !b.contains("@{"), !b.contains("//") else { return false }
    let bad = CharacterSet(charactersIn: " ~^:?*[\\\u{7f}").union(.controlCharacters)
    guard b.unicodeScalars.allSatisfy({ !bad.contains($0) }) else { return false }
    return b.split(separator: "/").allSatisfy { !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }
}

/// Whether GitHub's `repo` has `branch`, asked of the folder's remote that points at it (origin, upstream or any name), else of
/// its GitHub URL: true, false, or nil when Git could not tell. Never prompts.
public func githubHasBranch(folder: String, repo: String, branch: String, runner: any CommandRunner) -> Bool? {
    if folder.isEmpty {
        guard (try? validateGitHubRepo(repo)) != nil, isPushableBranch(branch) else { return nil }
        let ref = "refs/heads/\(branch)"
        let encoded = branch.split(separator: "/").map { strict(String($0)) }.joined(separator: "/")
        let answer = runner.run(["gh", "api", "--hostname", "github.com", "repos/\(repo)/git/ref/heads/\(encoded)", "--jq", ".ref"],
                                in: FileManager.default.temporaryDirectory)
        if answer.status == 0 { return answer.out.trimmingCharacters(in: .whitespacesAndNewlines) == ref }
        return answer.err.contains("(HTTP 404)") ? false : nil
    }
    let dir = URL(fileURLWithPath: folder, isDirectory: true)
    let names = runner.run(["git", "remote"], in: dir).out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    let named = names.first { n in
        githubRepo(fromRemote: runner.run(["git", "remote", "get-url", n], in: dir).out.trimmingCharacters(in: .whitespacesAndNewlines))?.lowercased() == repo.lowercased()
    }
    let target = named ?? "https://github.com/\(repo).git"
    let r = runner.run(["env", "GIT_TERMINAL_PROMPT=0", "GIT_SSH_COMMAND=ssh -o BatchMode=yes", "git", "ls-remote", "--exit-code", "--heads", target, "refs/heads/\(branch)"], in: dir)
    switch r.status {
    case 0: return lsRemoteHasRef(r.out, "refs/heads/\(branch)")
    case 2: return false
    default: return nil
    }
}

/// True when `ls-remote` printed exactly `ref` (it also matches by suffix: refs/heads/archive/refs/heads/main for main).
func lsRemoteHasRef(_ out: String, _ ref: String) -> Bool {
    out.split(whereSeparator: \.isNewline).contains { line in
        line.split(separator: "\t", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) == ref } ?? false
    }
}

// MARK: - The plan and the merge

/// Only the per-repo steps of `setupPlan`, in its order: create and push (each asks), the T3 project (skipped when T3 has the
/// folder), the dispatcher, onboarding cards. Never settings, vault or the starter note: those are the project's.
/// `unpushed`: repos with an origin whose base branch origin does not have yet (a push that never happened): they get the push step too.
/// A repo with its own T3 project keeps it; the others of a folder holding several share one step for that folder.
public func repoSetupPlan(_ repos: [SheetRepo], project: String, existing: ExistingProject, detected: [DetectedRepo] = [],
                          unpushed: Set<String> = []) -> [SetupStep] {
    var steps: [SetupStep] = []
    for r in repos where r.createRemote {
        steps.append(SetupStep(kind: .createRemote(repo: r.github), state: .needsApproval))
        steps.append(SetupStep(kind: .push(repo: r.github), state: .needsApproval))
    }
    for r in repos where !r.folder.isEmpty && !r.createRemote && unpushed.contains(r.github) {
        steps.append(SetupStep(kind: .push(repo: r.github), state: .needsApproval))
    }
    if repos.contains(where: { $0.folder.isEmpty && $0.t3Project == nil }) {
        steps.append(SetupStep(kind: .t3Workspace))
    }
    var folders: Set<String> = []
    for r in repos where !r.folder.isEmpty {
        let id = r.t3Project ?? existing.t3Projects[r.folder]
        let folder = id != nil ? r.folder : t3Folder(for: r.folder, detected: detected)
        guard folders.insert(folder).inserted else { continue }
        if let id = id ?? existing.t3Projects[folder] {
            steps.append(SetupStep(kind: .t3Project(folder: folder), state: .skipped(coreText("T3 already has this folder as project %@.", table: "AddProject", id))))
        } else {
            steps.append(SetupStep(kind: .t3Project(folder: folder)))
        }
    }
    steps.append(SetupStep(kind: .dispatcher))
    if repos.contains(where: { !$0.folder.isEmpty }) { steps.append(SetupStep(kind: .onboardingCards)) }
    return steps
}

/// The plan when Add repo… may run, else its refusal and no steps.
public func addRepoStart(_ repos: [SheetRepo], project: String, added: AddedProject?, configBusiness: String?, sample: Bool,
                         existing: ExistingProject, detected: [DetectedRepo] = [], unpushed: Set<String> = [],
                         allowUnregistered: Bool = false) -> (steps: [SetupStep], refusal: String?) {
    let gate = addRepoGate(project: project, added: added, configBusiness: configBusiness, sample: sample, allowUnregistered: allowUnregistered)
    if let refusal = addRepoRefusal(gate, project: project) { return ([], refusal) }
    return (repoSetupPlan(repos, project: project, existing: existing, detected: detected, unpushed: unpushed), nil)
}

/// The project's `added` section with the new repos merged in (never replaced): the repos are made as Add project… makes them,
/// under the project's existing business and WIP. `old` nil: a config.json project gets a section holding only its repos.
public func addedWithNewRepos(_ repos: [SheetRepo], into old: AddedProject?, business: String, wip: Int, existing: ExistingProject,
                              settings: AppSettings, configPicks: [String: [String: ModelPick]]) -> AddedProject {
    var sheet = ProjectSheet(name: business, business: old?.business ?? business)
    sheet.wip = old?.wip ?? wip
    // A repo the project already has keeps its entry: Add repo… only adds.
    let had = Set((old?.building == true ? old?.repos.keys.map { $0.lowercased() } : nil) ?? [])
    sheet.repos = repos.filter { !had.contains($0.github.lowercased()) }
    sheet.existing = existing
    return mergedAdded(addedProject(from: sheet, settings: settings, configPicks: configPicks), into: old)
}

// MARK: - The draft

/// Add repo… for one project, kept apart from Add project…'s draft so both can be open at once.
public struct RepoDraft: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var project: String
    public var folders: [String]
    public var detected: [DetectedRepo] = []
    public var existing = ExistingProject()
    public var repos: [SheetRepo] = []
    /// CF-500: picked non-git folders to link directly to the project.
    public var plainFolders: [String] = []
    /// True once `plainFolders` were saved to the project.
    public var foldersSaved: Bool = false
    /// Empty until Add: then the checklist.
    public var steps: [SetupStep] = []
    public var choosingGitHub: Bool?
    public var githubEditSaved: Bool?
    public var replacingGitHubRepo: String?
    public var createdRepos: Set<String> = []
    public var t3Added: Set<String> = []
    public var created: Date
    public init(id: String, project: String, folders: [String], created: Date) { self.id = id; self.project = project; self.folders = folders; self.created = created }
}
