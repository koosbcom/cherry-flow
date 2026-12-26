import Foundation

// CF-603: "Build for real" at the end of the first run. A new private repository on the GitHub account logged into gh, then
// (in the app) the project through Add project… and New Feature with the idea and the preview attached. No card is created
// or started (S4). The button shows only on a Mac with a dispatcher (S5). User-facing text is in the FirstRunBuild table.

/// What "Build for real" makes: the repository, the project and the feature's first description.
public struct BuildForRealPlan: Equatable, Sendable {
    /// The GitHub account the repository goes in.
    public var owner: String
    /// The repository's name, without the owner.
    public var name: String
    /// The project's name in Cherry Flow; the same as the repository's, so its business is free too.
    public var project: String
    /// What New Feature starts with: the idea, the kind, the look and a line about the attached preview.
    public var featureDescription: String
    /// The idea the name comes from, so a name taken meanwhile moves to the next suffix.
    public var idea: String = ""
    /// The names known to be used when the plan was made, lower-cased.
    public var taken: Set<String> = []

    /// `owner/name`.
    public var repo: String { "\(owner)/\(name)" }

    public init(owner: String, name: String, project: String, featureDescription: String) {
        self.owner = owner
        self.name = name
        self.project = project
        self.featureDescription = featureDescription
    }
}

/// Why "Build for real" stopped. The app shows a plain sentence for each, never what gh said.
public enum BuildForRealFailure: Error, Equatable, Sendable {
    /// The GitHub account could not be read.
    case account
    /// The repository was not made, or GitHub did not say it is private.
    case repository
    /// The repository was made but state.json could not be written.
    case notSaved
    /// Another Add project… is not finished.
    case busy
    /// A step of the project's setup failed.
    case project
    /// The preview's screens could not be attached.
    case screens
}

/// The longest repository name it makes.
public let buildForRealNameLimit = 40

/// The idea as a repository name: lower case, no accents, words joined by hyphens, at most `limit` characters.
public func buildForRealRepoName(_ idea: String, limit: Int = buildForRealNameLimit) -> String {
    let plain = idea.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .lowercased()
    let words = plain.split { !(($0.isASCII && ($0.isLetter || $0.isNumber))) }.map(String.init)
    var name = ""
    for word in words {
        let next = name.isEmpty ? word : name + "-" + word
        if next.count <= limit { name = next; continue }
        if name.isEmpty { name = String(word.prefix(limit)) } // one very long word
        break
    }
    return name.isEmpty ? "my-idea" : name
}

/// The kind as the description says it.
private func kindText(_ kind: FirstRunKind?) -> String? {
    switch kind {
    case .phone: coreText("Phone app", table: "FirstRunBuild")
    case .web: coreText("Website", table: "FirstRunBuild")
    case nil: nil
    }
}

/// The look as the description says it.
private func lookText(_ look: String?) -> String? {
    switch look {
    case "light": coreText("Light and clean", table: "FirstRunBuild")
    case "dark": coreText("Dark and elegant", table: "FirstRunBuild")
    case "colorful": coreText("Colorful and fun", table: "FirstRunBuild")
    case "nature": coreText("Nature", table: "FirstRunBuild")
    default: nil
    }
}

/// The plan for an idea. `taken` holds names already used (repositories and projects, case ignored); a taken name gets
/// `-2`, `-3` and on, still within the limit.
public func buildForRealPlan(idea: String, owner: String, taken: Set<String>, kind: FirstRunKind? = nil, look: String? = nil) -> BuildForRealPlan {
    let used = Set(taken.map { $0.lowercased() })
    let name = buildForRealFreeName(idea: idea, taken: used)
    var plan = BuildForRealPlan(owner: owner, name: name, project: name,
                                featureDescription: buildForRealDescription(idea: idea, kind: kind, look: look))
    plan.idea = idea
    plan.taken = used
    return plan
}

/// The first name from the idea that is not taken and that a project may have (F4: "Other" is reserved, so it becomes
/// "other-2" before anything is made). `taken` is lower-cased.
public func buildForRealFreeName(idea: String, taken: Set<String>) -> String {
    func usable(_ name: String) -> Bool { !taken.contains(name) && groupNameProblem(name, .project) == nil }
    var name = buildForRealRepoName(idea)
    var n = 2
    while !usable(name) {
        let suffix = "-\(n)"
        var base = buildForRealRepoName(idea, limit: buildForRealNameLimit - suffix.count)
        while base.hasSuffix("-") { base.removeLast() }
        name = base + suffix
        n += 1
    }
    return name
}

/// The plan for the saved first run. A repository saved before (a retry) is kept as it is, owner and name.
public func buildForRealPlan(state: FirstRunState, owner: String, taken: Set<String>) -> BuildForRealPlan {
    var plan = buildForRealPlan(idea: state.idea, owner: owner, taken: taken, kind: state.kind, look: state.look)
    if let saved = state.repo, let slash = saved.firstIndex(of: "/") {
        plan.owner = String(saved[..<slash])
        plan.name = String(saved[saved.index(after: slash)...])
        plan.project = plan.name
    }
    return plan
}

/// The feature's first description: the idea, then the kind and look, then the line about the attached preview.
public func buildForRealDescription(idea: String, kind: FirstRunKind?, look: String?) -> String {
    var lines = [idea.trimmingCharacters(in: .whitespacesAndNewlines), ""]
    if let k = kindText(kind) { lines.append(coreText("Kind: %@", table: "FirstRunBuild", k)) }
    if let l = lookText(look) { lines.append(coreText("Look: %@", table: "FirstRunBuild", l)) }
    lines.append(coreText("The attached preview shows the screens.", table: "FirstRunBuild"))
    return lines.joined(separator: "\n")
}

/// Whether the preview shows "Build for real": a dispatcher on this Mac (S5) and Cherry Flow's own board, where New Feature runs.
public func buildForRealButtonShown(dispatcherInstalled: Bool, onCherry: Bool) -> Bool {
    canBuildForReal(dispatcherInstalled: dispatcherInstalled) && onCherry
}

private func trimmedOut(_ r: CommandResult) -> String { r.out.trimmingCharacters(in: .whitespacesAndNewlines) }

/// The login of the personal account gh is logged into. Organizations are never listed or picked.
public func buildForRealOwner(runner: any CommandRunner, in dir: URL = FileManager.default.temporaryDirectory) throws -> String {
    let r = runner.run(["gh", "api", "user", "--jq", ".login"], in: dir)
    let login = trimmedOut(r)
    guard r.status == 0, !login.isEmpty, !login.contains(where: \.isWhitespace), !login.contains("/") else { throw BuildForRealFailure.account }
    return login
}

/// The names of the account's repositories, lower-cased, so the plan picks a free one.
public func buildForRealTaken(owner: String, runner: any CommandRunner, in dir: URL = FileManager.default.temporaryDirectory) throws -> Set<String> {
    let r = runner.run(["gh", "repo", "list", owner, "--limit", "4000", "--json", "name", "--jq", ".[].name"], in: dir)
    guard r.status == 0 else { throw BuildForRealFailure.account }
    let names = r.out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
    // A project's vault is "<name>-vault": a name whose vault repository is taken is taken too, so the vault step can't dead-end.
    let vaults = names.filter { $0.hasSuffix("-vault") }.map { String($0.dropLast("-vault".count)) }
    return Set(names + vaults)
}

// MARK: Progress

/// What a run of "Build for real" has started, kept in `<support>/first-run/build-for-real.json` beside state.json.
public struct BuildForRealProgress: Codable, Equatable, Sendable {
    /// `owner/name` chosen for the repository, written before `gh repo create` runs, so a retry checks that same one.
    public var repo: String?
    /// `owner/name` of the repository a create of this flow made. The only evidence that lets a later run take a repository
    /// GitHub already has as its own when state.json could not record it.
    public var created: String?
    /// The id of the Add project… draft this flow locks, saved before the lock, the only one it ever resumes.
    public var draft: String?
    /// `owner/name` of the repository whose project this flow finished adding (its own checklist, every step done or skipped).
    public var added: String?
    /// The New Feature draft this run started, the only one a later run may reopen.
    public var feature: String?

    public init(repo: String? = nil, created: String? = nil, draft: String? = nil, added: String? = nil, feature: String? = nil) {
        self.repo = repo
        self.created = created
        self.draft = draft
        self.added = added
        self.feature = feature
    }
}

private func progressFile(_ store: FirstRunStore) -> URL {
    store.file.deletingLastPathComponent().appendingPathComponent("build-for-real.json")
}

/// The saved progress; empty when there is none or it can't be read.
public func loadBuildForRealProgress(_ store: FirstRunStore) -> BuildForRealProgress {
    guard let data = try? Data(contentsOf: progressFile(store)),
          let progress = try? JSONDecoder().decode(BuildForRealProgress.self, from: data) else { return BuildForRealProgress() }
    return progress
}

public func saveBuildForRealProgress(_ progress: BuildForRealProgress, store: FirstRunStore) throws {
    let file = progressFile(store)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(progress).write(to: file, options: .atomic)
}

// MARK: The repository

/// Sits between createPrivateRepo and gh. It lets `gh repo create` run only when `mayCreate` and after GitHub said plainly that
/// the repository does not exist (never after a lookup that failed for another reason), lets an existing repository be checked
/// for adoption only when `mayAdopt`, and calls `created` the moment a create succeeds, before anything else runs.
private final class CreateGuard: CommandRunner, @unchecked Sendable {
    enum Seen { case none, missing, exists, unknown }
    let inner: any CommandRunner
    let repo: String
    let mayAdopt: Bool
    let mayCreate: Bool
    let created: () -> Void
    var seen = Seen.none
    var visibility = ""
    var adoptAnswered = false
    var didCreate = false

    init(_ inner: any CommandRunner, repo: String, mayAdopt: Bool, mayCreate: Bool = true, created: @escaping () -> Void = {}) {
        self.inner = inner; self.repo = repo; self.mayAdopt = mayAdopt; self.mayCreate = mayCreate; self.created = created
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        let refused = CommandResult(status: 1, out: "", err: "refused by Build for real")
        if seen == .none, args.starts(with: ["gh", "repo", "view", repo, "--json", "visibility"]) {
            let r = inner.run(args, in: dir)
            if r.status == 0 {
                seen = .exists
                visibility = r.out.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            } else {
                seen = r.err.contains("Could not resolve to a Repository") ? .missing : .unknown
            }
            return r
        }
        if args.starts(with: ["gh", "repo", "view", repo, "--json", "isEmpty,owner"]) {
            guard mayAdopt else { return refused }
            let r = inner.run(args, in: dir)
            adoptAnswered = r.status == 0
            return r
        }
        if args.starts(with: ["gh", "repo", "create"]) {
            guard mayCreate, seen == .missing else { return refused }
            let r = inner.run(args, in: dir)
            if r.status == 0 { didCreate = true; created() }
            return r
        }
        return inner.run(args, in: dir)
    }
}

/// Makes the private repository and returns it for Add project….
/// - A repository saved in state.json (an earlier try) is only checked, with `createdByUs` as saved: never created again,
///   even when GitHub says it can't find it (F2).
/// - Otherwise the chosen `owner/name` is written to build-for-real.json first. A name GitHub already has is taken and the next
///   suffix is tried, never adopted (F3), unless build-for-real.json says a create of this flow made it: then that repository is
///   only checked and kept, so a run that created it but could not save state.json finds it again (F2).
/// - Right after a successful create, build-for-real.json and state.json record it, before GitHub is asked anything else.
/// - The repository carries GitHub's own default branch.
public func runBuildForReal(plan: BuildForRealPlan, store: FirstRunStore, runner: any CommandRunner, now: Date = Date()) throws -> GitHubRepo {
    let state = store.load()
    func record(_ repo: String) throws {
        var s = store.load() ?? state ?? FirstRunState(step: .preview, idea: plan.idea, startedAt: now, updatedAt: now)
        s.repo = repo
        s.repoCreatedByUs = true
        s.updatedAt = now
        try store.save(s)
    }

    if let saved = state?.repo, !saved.isEmpty {
        let ours = state?.repoCreatedByUs ?? false
        let guarded = CreateGuard(runner, repo: saved, mayAdopt: !ours, mayCreate: false)
        do { _ = try createPrivateRepo(saved, runner: guarded, createdByUs: ours) } catch { throw BuildForRealFailure.repository }
        return try repository(saved, runner: runner)
    }

    var progress = loadBuildForRealProgress(store)
    if let made = progress.created, !made.isEmpty {
        // A create of this flow made it, but state.json never heard: check it, then record it.
        let guarded = CreateGuard(runner, repo: made, mayAdopt: false, mayCreate: false)
        do { _ = try createPrivateRepo(made, runner: guarded, createdByUs: true) } catch { throw BuildForRealFailure.repository }
        do { try record(made) } catch { throw BuildForRealFailure.notSaved }
        return try repository(made, runner: runner)
    }

    var taken = plan.taken
    var candidate = progress.repo ?? plan.repo
    for _ in 0..<50 {
        if progress.repo != candidate {
            progress.repo = candidate
            do { try saveBuildForRealProgress(progress, store: store) } catch { throw BuildForRealFailure.notSaved }
        }
        var saveFailed = false
        let guarded = CreateGuard(runner, repo: candidate, mayAdopt: false) { [candidate, progress] in
            var made = progress
            made.created = candidate
            let progressSaved = (try? saveBuildForRealProgress(made, store: store)) != nil
            let stateSaved = (try? record(candidate)) != nil
            saveFailed = !progressSaved || !stateSaved
        }
        do {
            _ = try createPrivateRepo(candidate, runner: guarded, createdByUs: false)
        } catch {
            if guarded.didCreate { throw saveFailed ? BuildForRealFailure.notSaved : BuildForRealFailure.repository }
            // GitHub has the name: someone else's, or made outside this flow. Taken: the next suffix.
            guard guarded.seen == .exists else { throw BuildForRealFailure.repository }
            let name = String(candidate.split(separator: "/", maxSplits: 1).last ?? "")
            taken.insert(name.lowercased())
            candidate = "\(plan.owner)/\(buildForRealFreeName(idea: plan.idea.isEmpty ? name : plan.idea, taken: taken))"
            continue
        }
        guard guarded.didCreate else { throw BuildForRealFailure.repository } // never taken without our own create
        if saveFailed { throw BuildForRealFailure.notSaved }
        return try repository(candidate, runner: runner)
    }
    throw BuildForRealFailure.repository
}

/// The repository as Add project… takes it, with the default branch GitHub set for it (F6).
private func repository(_ repo: String, runner: any CommandRunner) throws -> GitHubRepo {
    let r = runner.run(["gh", "api", "repos/\(repo)", "--jq", ".default_branch"], in: FileManager.default.temporaryDirectory)
    let branch = trimmedOut(r)
    guard r.status == 0, !branch.isEmpty, !branch.contains(where: \.isWhitespace) else { throw BuildForRealFailure.repository }
    let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
    return GitHubRepo(fullName: repo, owner: parts.first ?? "", name: parts.count > 1 ? parts[1] : repo,
                      isPrivate: true, isArchived: false, isFork: false, defaultBranch: branch)
}

// MARK: The feature

/// True when the New Feature draft `saved` in this run's progress can be reopened: that exact id, for this run's project,
/// still at the start of its interview (nothing answered, not locked, not archived), with the description and the screens
/// just confirmed (same names and contents). Anything else starts a new feature with the confirmed screens (F5, F10).
public func buildForRealFeatureReusable(_ draft: FeatureDraft, saved: String?, project: String, description: String,
                                        files: [FeatureFile]) -> Bool {
    guard let saved, draft.id == saved, sameName(draft.project, project), draft.phase == .deliverable, !draft.locked,
          draft.archivedAt == nil, draft.answers.isEmpty,
          draft.description == description.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
    func contents(_ list: [FeatureFile]) -> [String: Data]? {
        var out: [String: Data] = [:]
        for f in list {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: f.path)), out[f.name] == nil else { return nil }
            out[f.name] = data
        }
        return out
    }
    guard let old = contents(draft.files), let new = contents(files) else { return false }
    return old == new
}

/// The registered project that holds `repo` (its GitHub repositories, or the repositories its dispatcher business builds),
/// under its current name. Nil when none does.
public func buildForRealProject(for repo: String, in projects: [String: ProjectSettings]) -> String? {
    let wanted = repo.lowercased()
    return projects.keys.sorted().first { name in
        let step9 = projects[name]?.step9
        let repos = (step9?.githubRepos ?? []) + Array(step9?.added?.repos.keys ?? [:].keys)
        return repos.contains { $0.lowercased() == wanted }
    }
}

// MARK: The project

/// Add project…'s checklist for "Build for real": the same steps, with onboarding cards skipped from the start, so the skip is
/// saved with the checklist and an interrupted run can never leave it pending (F1).
public func buildForRealSetupPlan(_ sheet: ProjectSheet) -> [SetupStep] {
    setupPlan(sheet).map { step in
        guard step.kind == .onboardingCards else { return step }
        var skipped = step
        skipped.state = .skipped(coreText("Nothing is built until you plan it in New Feature.", table: "FirstRunBuild"))
        return skipped
    }
}

/// True when a saved Add project… draft is the one "Build for real" made for this project and repository: locked, for
/// exactly this repository, and with its onboarding cards skipped. Anything else is never resumed by it.
public func buildForRealDraftMatches(_ draft: ProjectDraft, project: String, repo: GitHubRepo) -> Bool {
    guard draft.locked, let sheet = draft.sheet, sameName(sheet.name, project),
          sheet.repos.map({ $0.github.lowercased() }) == [repo.fullName.lowercased()] else { return false }
    let cards = draft.steps.filter { $0.kind == .onboardingCards }
    return !cards.isEmpty && cards.allSatisfy { if case .skipped = $0.state { true } else { false } }
}

extension GitHubRepo {
    /// A repository Cherry Flow knows without asking GitHub, such as one it just made.
    public init(fullName: String, owner: String, name: String, isPrivate: Bool, isArchived: Bool, isFork: Bool, defaultBranch: String) {
        self.fullName = fullName
        self.owner = owner
        self.name = name
        self.isPrivate = isPrivate
        self.isArchived = isArchived
        self.isFork = isFork
        self.defaultBranch = defaultBranch
    }
}
