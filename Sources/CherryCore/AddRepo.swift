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

/// The repos a project can use, by the plan check's rule (only served repos), each with its source: config.json's of its business,
/// those it added (still building), those its cards use. A repo config.json gives another business, or another building project
/// added, is left out. `configRepos`: config.json's repo → business.
public func projectRepoSources(project: String, business: String?, served: Set<String>, configRepos: [String: String],
                               projects: [String: ProjectStep9], cardRepos: Set<String>) -> [ProjectRepo] {
    let me = normalizedBusiness(project), biz = business.map(normalizedBusiness)
    let mine = projects.first { normalizedBusiness($0.key) == me }?.value.added.flatMap { $0.building ? $0 : nil }
    var claimed: Set<String> = []
    for (repo, b) in configRepos where normalizedBusiness(b) != biz { claimed.insert(repo.lowercased()) }
    for (name, s) in projects where normalizedBusiness(name) != me {
        guard let a = s.added, a.building else { continue }
        for repo in a.repos.keys { claimed.insert(repo.lowercased()) }
    }
    var out: [String: RepoSource] = [:]
    for repo in served where !claimed.contains(repo.lowercased()) {
        if let b = configRepos[repo], normalizedBusiness(b) == biz { out[repo] = .config }
        else if mine?.repos[repo] != nil { out[repo] = .added }
        else if cardRepos.contains(repo) { out[repo] = .cards }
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
public func addRepoGate(project: String, added: AddedProject?, configBusiness: String?, sample: Bool) -> AddRepoGate {
    if sample { return .sample }
    if let added { return added.building ? .open : .stopped }
    return configBusiness == nil ? .unregistered : .open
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

/// One row per git repo picked, or found one level down in a folder holding several (as Add project… does), plus a row for a
/// picked folder that is not a repo, so its problem shows under it. A repo without origin is created under `owner`.
public func addRepoRows(detected: [DetectedRepo], existing: ExistingProject, owner: String?, ownerPlanLimited: Bool = false) -> [SheetRepo] {
    let sheet = draftSheet(name: "", detected: detected, existing: existing, owner: owner, ownerPlanLimited: ownerPlanLimited)
    var rows = sheet.repos
    for d in detected where !d.isGit && d.children.isEmpty {
        let slug = URL(fileURLWithPath: d.folder).lastPathComponent.lowercased().replacingOccurrences(of: " ", with: "-")
        rows.append(SheetRepo(folder: d.folder, github: owner.map { "\($0)/\(slug)" } ?? slug, createRemote: true, baseBranch: d.baseBranch,
                              requireCi: false, needsRequiredCheck: false, repoRules: defaultRepoRules, verifierRules: defaultVerifierRules))
    }
    return rows
}

/// Problems per row, keyed by the row's `github`; a row with none is absent. The same checks Add project… makes (`sheetProblems`
/// for the folder and GitHub, `repoProblems` for what the dispatcher kit would drop). `otherRepos`: "owner/name" → the project
/// that uses it; `configRepos`: config.json's repos; `configTaken`: its T3 projects and folders.
public func addRepoProblems(_ rows: [SheetRepo], project: String, detected: [DetectedRepo], otherRepos: [String: String],
                            configRepos: Set<String>, configTaken: Set<String>) -> [String: [String]] {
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
    }
    var seen: Set<String> = []
    for r in rows where !seen.insert(r.github.lowercased()).inserted {
        add(r.github, coreText("Two repos are both %@.", table: "AddProject", r.github.lowercased()))
    }
    return out
}

// MARK: - The plan and the merge

/// Only the per-repo steps of `setupPlan`, in its order: create and push (each asks), the T3 project (skipped when T3 has the
/// folder), the dispatcher, onboarding cards. Never settings, vault or the starter note: those are the project's.
public func repoSetupPlan(_ repos: [SheetRepo], project: String, existing: ExistingProject, detected: [DetectedRepo] = []) -> [SetupStep] {
    var steps: [SetupStep] = []
    for r in repos where r.createRemote {
        steps.append(SetupStep(kind: .createRemote(repo: r.github), state: .needsApproval))
        steps.append(SetupStep(kind: .push(repo: r.github), state: .needsApproval))
    }
    var folders: Set<String> = []
    for r in repos {
        let folder = t3Folder(for: r.folder, detected: detected)
        guard folders.insert(folder).inserted else { continue }
        if let id = r.t3Project ?? existing.t3Projects[folder] ?? existing.t3Projects[r.folder] {
            steps.append(SetupStep(kind: .t3Project(folder: folder), state: .skipped(coreText("T3 already has this folder as project %@.", table: "AddProject", id))))
        } else {
            steps.append(SetupStep(kind: .t3Project(folder: folder)))
        }
    }
    steps.append(SetupStep(kind: .dispatcher))
    steps.append(SetupStep(kind: .onboardingCards))
    return steps
}

/// The plan when Add repo… may run, else its refusal and no steps.
public func addRepoStart(_ repos: [SheetRepo], project: String, added: AddedProject?, configBusiness: String?, sample: Bool,
                         existing: ExistingProject, detected: [DetectedRepo] = []) -> (steps: [SetupStep], refusal: String?) {
    let gate = addRepoGate(project: project, added: added, configBusiness: configBusiness, sample: sample)
    if let refusal = addRepoRefusal(gate, project: project) { return ([], refusal) }
    return (repoSetupPlan(repos, project: project, existing: existing, detected: detected), nil)
}

/// The project's `added` section with the new repos merged in (never replaced): the repos are made as Add project… makes them,
/// under the project's existing business and WIP. `old` nil: a config.json project gets a section holding only its repos.
public func addedWithNewRepos(_ repos: [SheetRepo], into old: AddedProject?, business: String, wip: Int, existing: ExistingProject,
                              settings: AppSettings, configPicks: [String: [String: ModelPick]]) -> AddedProject {
    var sheet = ProjectSheet(name: business, business: old?.business ?? business)
    sheet.wip = old?.wip ?? wip
    sheet.repos = repos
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
    /// Empty until Add: then the checklist.
    public var steps: [SetupStep] = []
    public var createdRepos: Set<String> = []
    public var t3Added: Set<String> = []
    public var created: Date
    public init(id: String, project: String, folders: [String], created: Date) { self.id = id; self.project = project; self.folders = folders; self.created = created }
}
