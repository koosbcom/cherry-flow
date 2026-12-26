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
    var name = buildForRealRepoName(idea)
    var n = 2
    while used.contains(name) {
        let suffix = "-\(n)"
        var base = buildForRealRepoName(idea, limit: buildForRealNameLimit - suffix.count)
        while base.hasSuffix("-") { base.removeLast() }
        name = base + suffix
        n += 1
    }
    return BuildForRealPlan(owner: owner, name: name, project: name,
                            featureDescription: buildForRealDescription(idea: idea, kind: kind, look: look))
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
    return Set(r.out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
}

/// Passes every command on, and calls `created` the moment `gh repo create` succeeds, before anything else runs.
private final class CreateWatch: CommandRunner, @unchecked Sendable {
    let inner: any CommandRunner
    let created: () -> Void
    init(_ inner: any CommandRunner, created: @escaping () -> Void) { self.inner = inner; self.created = created }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        let r = inner.run(args, in: dir)
        if r.status == 0, args.starts(with: ["gh", "repo", "create"]) { created() }
        return r
    }
}

/// Makes the private repository and returns it for Add project…. A repository saved in state.json (an earlier try) is used as
/// it is, with `createdByUs` as saved, so a retry never makes a second one. Right after a successful create, state.json gets
/// `repo` and `repoCreatedByUs`, before GitHub is asked anything else, so a retry after a failure (even after quitting) finds it.
public func runBuildForReal(plan: BuildForRealPlan, store: FirstRunStore, runner: any CommandRunner, now: Date = Date()) throws -> GitHubRepo {
    let state = store.load()
    let repo = state?.repo.flatMap { $0.isEmpty ? nil : $0 } ?? plan.repo
    let ours = state?.repo == repo ? state?.repoCreatedByUs ?? false : false
    var saveFailed = false
    let watch = CreateWatch(runner) {
        var s = store.load() ?? state ?? FirstRunState(step: .preview, idea: "", startedAt: now, updatedAt: now)
        s.repo = repo
        s.repoCreatedByUs = true
        s.updatedAt = now
        do { try store.save(s) } catch { saveFailed = true }
    }
    do {
        _ = try createPrivateRepo(repo, runner: watch, createdByUs: ours)
    } catch {
        throw saveFailed ? BuildForRealFailure.notSaved : BuildForRealFailure.repository
    }
    if saveFailed { throw BuildForRealFailure.notSaved }
    let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
    return GitHubRepo(fullName: repo, owner: parts.first ?? plan.owner, name: parts.count > 1 ? parts[1] : plan.name,
                      isPrivate: true, isArchived: false, isFork: false, defaultBranch: "main")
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
