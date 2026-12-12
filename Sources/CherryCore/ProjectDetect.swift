import Foundation

// Step 10, part 1: what the folders Sergio picks for Add project… already say (git, GitHub remote, base branch, stack, CI, agent
// files, required checks), what already exists for the name (business, repos, T3 projects), the first sheet, and what blocks locking it.

// MARK: - Detection

/// One picked folder. A folder that is not itself a repo lists the repos one level down as `children` (one per repo: a symlink
/// to a repo or another worktree of it is the same repo). GitHub is asked for the default branch and required checks only when a
/// remote is on GitHub; everything else is read from the folder and git.
public func detectFolder(_ folder: URL, runner: any CommandRunner) -> DetectedRepo {
    let dir = folder.standardizedFileURL, fm = FileManager.default
    func git(_ args: String..., in d: URL = dir) -> String? {
        let r = runner.run(["git"] + args, in: d)
        return r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    guard fm.fileExists(atPath: dir.appendingPathComponent(".git").path) else {
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        var seen: Set<String> = [], kids: [DetectedRepo] = []
        for n in names {
            let k = dir.appendingPathComponent(n, isDirectory: true)
            guard fm.fileExists(atPath: k.appendingPathComponent(".git").path) else { continue }
            let real = k.resolvingSymlinksInPath().path
            let common = git("rev-parse", "--path-format=absolute", "--git-common-dir", in: k).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            guard !seen.contains(real), common.map({ !seen.contains($0) }) ?? true else { continue }
            seen.insert(real); if let common { seen.insert(common) }
            kids.append(detectFolder(k, runner: runner))
        }
        return DetectedRepo(folder: dir.path, children: kids)
    }
    // Remotes: a GitHub one is used whatever its name (origin first); a non-GitHub origin is shown, without any password in it.
    let remotes = (git("remote") ?? "").split(whereSeparator: \.isNewline).map(String.init)
    let urls = Dictionary(remotes.map { ($0, git("remote", "get-url", $0) ?? "") }, uniquingKeysWith: { a, _ in a })
    let ordered = remotes.filter { $0 == "origin" } + remotes.filter { $0 == "upstream" } + remotes.filter { $0 != "origin" && $0 != "upstream" }.sorted()
    let ghRemote = ordered.first { githubRepo(fromRemote: urls[$0] ?? "") != nil }
    let github = ghRemote.flatMap { githubRepo(fromRemote: urls[$0] ?? "") }
    let origin = urls["origin"].flatMap { $0.isEmpty ? nil : $0 }
    let otherRemote = origin.flatMap { githubRepo(fromRemote: $0) == nil ? withoutUserinfo($0) : nil }

    // Base branch: GitHub's default, else the remote's HEAD, else main/master, else the current branch; only one git can find.
    // With no remote, the current branch (even before its first commit).
    let current = git("symbolic-ref", "--short", "-q", "HEAD")
    let remote = ghRemote ?? (origin != nil ? "origin" : ordered.first)
    func found(_ b: String) -> Bool {
        (remote.map { git("rev-parse", "--verify", "-q", "refs/remotes/\($0)/\(b)") != nil } ?? false) || git("rev-parse", "--verify", "-q", "refs/heads/\(b)") != nil
    }
    let base: String
    if let remote {
        let head = git("symbolic-ref", "--short", "-q", "refs/remotes/\(remote)/HEAD").map { $0.hasPrefix(remote + "/") ? String($0.dropFirst(remote.count + 1)) : $0 }
        let ghDefault = github.flatMap { defaultBranch(repo: $0, in: dir, runner: runner) }
        let candidates = [ghDefault, head, "main", "master", current].compactMap { $0 }.filter { !$0.isEmpty }
        base = candidates.first(where: found) ?? ghDefault ?? head ?? current ?? "main"
    } else {
        base = current ?? ["main", "master"].first(where: found) ?? "main"
    }
    let status = runner.run(["git", "status", "--porcelain", "--untracked-files=no"], in: dir) // untracked files are never pushed
    let files = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
    let detail = github.map { requiredChecksDetail(repo: $0, branch: base, runner: runner) }
    let checks = detail?.checks
    return DetectedRepo(
        folder: dir.path, github: github, otherRemote: otherRemote, baseBranch: base, isGit: true,
        dirty: status.status != 0 || !status.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        stack: detectedStack(files), ciFiles: ciFiles(dir),
        hasAgentsFile: files.contains("AGENTS.md") || files.contains("CLAUDE.md"),
        hasPrivacyCheck: fm.fileExists(atPath: dir.appendingPathComponent("scripts/check-private.sh").path),
        requiredChecks: checks?.checks, planLimited: checks == .planLimited,
        baseHasCommits: git("rev-parse", "--verify", "-q", "refs/heads/\(base)") != nil,
        excerpts: projectExcerpts(dir, files: files), unnamedRequiredWorkflows: detail?.unnamedWorkflows == true ? true : nil,
        namedWorkflowsCheck: detail?.namedWorkflowsCheck == true ? true : nil)
}

/// The first part of README and of AGENTS.md or CLAUDE.md, for the interviewer. Plain files at the folder's top only; nothing
/// that looks like it holds secrets.
public func projectExcerpts(_ dir: URL, files: Set<String>, limit: Int = 2500) -> String? {
    let names = ["README.md", "README", "README.txt", "AGENTS.md", "CLAUDE.md"].filter(files.contains)
    let parts: [String] = names.compactMap { name in
        let url = dir.appendingPathComponent(name)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), attrs[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: url), let text = String(data: data.prefix(limit * 4), encoding: .utf8) else { return nil }
        let cut = String(text.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cut.isEmpty else { return nil }
        return "\(name)\(text.count > limit ? " (first \(limit) characters)" : ""):\n\(cut)"
    }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
}

/// GitHub's default branch for `repo`, or nil when gh can't tell.
func defaultBranch(repo: String, in dir: URL, runner: any CommandRunner) -> String? {
    let r = runner.run(["gh", "repo", "view", repo, "--json", "defaultBranchRef", "-q", ".defaultBranchRef.name"], in: dir)
    let b = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.status == 0 && !b.isEmpty && !b.contains(where: \.isWhitespace) ? b : nil
}

/// A remote URL without a user name or password (`https://user:token@host/…` → `https://host/…`). Scp-like URLs keep their user.
func withoutUserinfo(_ url: String) -> String {
    guard url.contains("://"), var c = URLComponents(string: url), c.user != nil || c.password != nil else { return url }
    c.user = nil; c.password = nil
    return c.string ?? url
}

/// Languages and tools from the marker files at the repo's top, in a fixed order, each once.
func detectedStack(_ files: Set<String>) -> [String] {
    var s: [String] = []
    func add(_ xs: String...) { for x in xs where !s.contains(x) { s.append(x) } }
    if files.contains("Package.swift") { add("Swift", "SwiftPM") }
    if files.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) { add("Swift", "Xcode") }
    if files.contains("package.json") {
        add(files.contains("tsconfig.json") ? "TypeScript" : "JavaScript")
        if files.contains("pnpm-lock.yaml") { add("pnpm") }
        else if files.contains("yarn.lock") { add("yarn") }
        else if files.contains("bun.lockb") || files.contains("bun.lock") { add("bun") }
        else if files.contains("package-lock.json") { add("npm") }
    }
    if !files.isDisjoint(with: ["pyproject.toml", "requirements.txt", "setup.py", "uv.lock", "poetry.lock"]) {
        add("Python")
        if files.contains("uv.lock") { add("uv") } else if files.contains("poetry.lock") { add("Poetry") }
    }
    if files.contains("go.mod") { add("Go") }
    if files.contains("Cargo.toml") { add("Rust", "Cargo") }
    if files.contains(where: { $0.hasSuffix(".tf") }) { add("Terraform") }
    if files.contains("Gemfile") { add("Ruby") }
    if files.contains("pom.xml") { add("Java", "Maven") }
    if files.contains("build.gradle.kts") { add("Kotlin", "Gradle") } else if files.contains("build.gradle") { add("Java", "Gradle") }
    if files.contains("composer.json") { add("PHP") }
    return s
}

/// CI definitions, relative to the repo, sorted.
func ciFiles(_ dir: URL) -> [String] {
    let fm = FileManager.default
    let workflows = ((try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent(".github/workflows").path)) ?? [])
        .filter { $0.hasSuffix(".yml") || $0.hasSuffix(".yaml") }.map { ".github/workflows/" + $0 }
    let single = [".gitlab-ci.yml", ".circleci/config.yml", "bitbucket-pipelines.yml", "azure-pipelines.yml", "Jenkinsfile", ".travis.yml", ".buildkite/pipeline.yml"]
        .filter { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    return (workflows + single).sorted()
}

// MARK: - Required checks

/// What GitHub requires before a PR to a branch can merge.
public enum RequiredChecks: Equatable, Sendable {
    /// The required checks ([] = GitHub says there are none). A required workflow counts by its path.
    case known([String])
    /// GitHub's plan can't require checks on this private repo: CI runs but isn't enforced.
    case planLimited
    /// gh failed (offline, not signed in, no access) or answered something unreadable.
    case unknown
    /// The checks, [] when none can be required, nil when not known.
    public var checks: [String]? {
        switch self { case .known(let c): c; case .planLimited: []; case .unknown: nil }
    }
}

/// The checks GitHub requires on `branch`: rulesets (`rules/branches`, every page; `required_status_checks` and `workflows` rules)
/// and classic protection together, each once. When classic protection can't be read for another reason, the rulesets' checks
/// still stand. Never throws.
public func requiredChecks(repo: String, branch: String, runner: any CommandRunner) -> RequiredChecks {
    requiredChecksDetail(repo: repo, branch: branch, runner: runner).checks
}

/// The stand-in `requiredChecks` lists for a `workflows` rule that names no workflow. A real check can carry the same name, so
/// `DetectedRepo.unnamedRequiredWorkflows` says when detection added it and `DetectedRepo.namedWorkflowsCheck` when GitHub
/// named such a check; the list holds the name once either way, as it always has.
public let unnamedRequiredWorkflowsName = "required workflows"

/// `requiredChecks`, whether its `unnamedRequiredWorkflowsName` entry stands for an unnamed workflows rule, and whether
/// GitHub also names a check `unnamedRequiredWorkflowsName` (a status-check rule, classic `contexts` or `checks`).
public func requiredChecksDetail(repo: String, branch: String, runner: any CommandRunner)
    -> (checks: RequiredChecks, unnamedWorkflows: Bool, namedWorkflowsCheck: Bool) {
    var unnamed = false, named = false
    let checks = requiredChecksList(repo: repo, branch: branch, runner: runner, unnamed: &unnamed, named: &named)
    let listed = checks.checks?.contains(unnamedRequiredWorkflowsName) == true
    return (checks, unnamed && listed, named && listed)
}

/// The required checks as the window shows them: detection's stand-in in his language, GitHub's check names as GitHub gives them.
public func shownRequiredChecks(_ d: DetectedRepo) -> [String]? {
    d.requiredChecks.map { list in
        list.flatMap { name -> [String] in
            guard name == unnamedRequiredWorkflowsName, d.unnamedRequiredWorkflows == true else { return [name] }
            let standIn = coreText("required workflows", table: "AddProject")
            // GitHub's own check of that name stays listed as GitHub gives it, unless the stand-in already reads the same (English).
            guard d.namedWorkflowsCheck == true, standIn != unnamedRequiredWorkflowsName else { return [standIn] }
            return [standIn, name]
        }
    }
}

private func requiredChecksList(repo: String, branch: String, runner: any CommandRunner, unnamed: inout Bool, named: inout Bool) -> RequiredChecks {
    let here = FileManager.default.temporaryDirectory
    let b = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "%"))) ?? branch
    let rules = runner.run(["gh", "api", "--paginate", "--slurp", "repos/\(repo)/rules/branches/\(b)"], in: here)
    guard rules.status == 0, let pages = (try? JSONSerialization.jsonObject(with: Data(rules.out.utf8))) as? [Any] else { return .unknown }
    let list = pages.flatMap { ($0 as? [Any]) ?? [$0] }.compactMap { $0 as? [String: Any] }
    var checks: [String] = []
    func add(_ c: Any?) { if let c = c as? String, !c.isEmpty, !checks.contains(c) { checks.append(c) } }
    /// A check GitHub names: noted when it carries the stand-in's name.
    func addNamed(_ c: Any?) {
        if c as? String == unnamedRequiredWorkflowsName { named = true }
        add(c)
    }
    for rule in list {
        let params = rule["parameters"] as? [String: Any]
        switch rule["type"] as? String {
        case "required_status_checks": for c in (params?["required_status_checks"] as? [[String: Any]]) ?? [] { addNamed(c["context"]) }
        case "workflows":
            let flows = (params?["workflows"] as? [[String: Any]]) ?? []
            if flows.isEmpty { add(unnamedRequiredWorkflowsName); unnamed = true }
            for w in flows { add(w["path"]) }
        default: break
        }
    }
    let p = runner.run(["gh", "api", "repos/\(repo)/branches/\(b)/protection/required_status_checks"], in: here)
    if p.status == 0 {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(p.out.utf8))) as? [String: Any] else { return checks.isEmpty ? .unknown : .known(checks) }
        for c in (o["contexts"] as? [Any]) ?? [] { addNamed(c) }
        for c in (o["checks"] as? [[String: Any]]) ?? [] { addNamed(c["context"]) }
        return .known(checks)
    }
    let message = ((try? JSONSerialization.jsonObject(with: Data(p.out.utf8))) as? [String: Any])?["message"] as? String
        ?? p.err.firstMatch(of: /gh: (.+?) \(HTTP \d+\)/).map { String($0.1) } ?? ""
    if message == "Branch not protected" || message == "Required status checks not enabled" { return .known(checks) }
    if message.hasPrefix("Upgrade to GitHub Pro") { return checks.isEmpty ? .planLimited : .known(checks) }
    return checks.isEmpty ? .unknown : .known(checks)
}

/// Whether `owner`'s GitHub plan is Free, where private repos can't require checks. Gh tells only for the signed-in user and
/// organizations he belongs to; nil otherwise.
/// The GitHub account gh is signed in as, or nil. The owner of new repos when no picked folder has a GitHub remote.
public func ghLogin(runner: any CommandRunner) -> String? {
    let r = runner.run(["gh", "api", "user", "--jq", ".login"], in: FileManager.default.temporaryDirectory)
    let login = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.status == 0 && !login.isEmpty && !login.contains(where: \.isWhitespace) ? login : nil
}

public func ownerPlanLimited(owner: String, runner: any CommandRunner) -> Bool? {
    let here = FileManager.default.temporaryDirectory
    /// nil: gh couldn't tell for this path; .some(plan name or nil).
    func plan(_ path: String, login: Bool) -> String?? {
        let r = runner.run(["gh", "api", path], in: here)
        guard r.status == 0, let o = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any] else { return nil }
        if login, (o["login"] as? String)?.lowercased() != owner.lowercased() { return nil }
        return .some((o["plan"] as? [String: Any])?["name"] as? String)
    }
    guard let known = plan("user", login: true) ?? plan("orgs/\(owner)", login: false), let n = known else { return nil }
    return n.lowercased() == "free"
}

// MARK: - What exists

/// `t3ctl projects`: one project a line, `<id>  <title>  <workspaceRoot>` with two spaces between (a title may hold single spaces).
/// Lines without the three parts are skipped.
public func parseT3Projects(_ output: String) -> [(id: String, title: String, root: String)] {
    output.split(whereSeparator: \.isNewline).compactMap { line in
        let parts = line.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count >= 3 else { return nil }
        return (id: parts[0], title: parts[1], root: parts[2...].joined(separator: "  "))
    }
}

/// A path with `~` expanded and no trailing slash, as `detectFolder` names its folder.
private func plainPath(_ p: String, home: URL) -> String {
    let t = p.trimmingCharacters(in: .whitespaces)
    let full = t == "~" ? home.path : t.hasPrefix("~/") ? home.path + "/" + t.dropFirst(2) : t
    return URL(fileURLWithPath: full).standardizedFileURL.path
}

/// True when the volume holding `path` (or its nearest existing folder) ignores case in names, as macOS volumes usually do.
public func folderIgnoresCase(_ path: String) -> Bool {
    var u = URL(fileURLWithPath: path)
    while !FileManager.default.fileExists(atPath: u.path) && u.path != "/" { u = u.deletingLastPathComponent() }
    guard let sensitive = (try? u.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames else { return false }
    return !sensitive
}

/// What already exists for `name`, for upgrade in place. The business: the one the project's settings keep, else config.json's
/// (its `wip`, as the dispatcher matches names), else one an earlier Add project… added. Repos: config.json's of that business
/// (or with no business named, when the project has one) whose `localPath` is a picked folder or inside one, plus repos added
/// before; one there of another business, in config.json or added by another project, is in `takenRepos`. T3 projects: those
/// whose root is a picked folder or a folder inside one, keyed as `detectFolder` names that folder. Folders compare by real path,
/// and case-insensitively on a volume that ignores case.
public func existingProject(name: String, cards: Int, vaultFolder: String?, vaultRepo: String?, configData: Data?, added: [String: ProjectStep9],
                            t3Projects: [(id: String, title: String, root: String)], folders: [String],
                            home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            ignoresCase: (String) -> Bool = folderIgnoresCase) -> ExistingProject {
    var e = ExistingProject()
    e.cards = cards; e.vaultFolder = vaultFolder; e.vaultRepo = vaultRepo
    let n = normalizedBusiness(name)
    let mineKey = added.keys.sorted().first { normalizedBusiness($0) == n }
    let mine = mineKey.flatMap { added[$0] }
    // After Stop building the project's `added` counts as absent, so it can be registered again.
    let mineAdded = mine?.added.flatMap { $0.building ? $0 : nil }
    let businesses = configData.flatMap { dispatcherBusinesses(config: $0) }.map { Set($0.map(normalizedBusiness)) }
    let configBusiness = businesses.flatMap { dispatcherBusiness(project: n, businesses: $0) }
    // The business the settings keep counts when config.json has it or the project still builds its added one.
    let kept = mine?.business.map(normalizedBusiness).flatMap { k in businesses?.contains(k) == true || mineAdded != nil ? k : nil }
    e.business = (kept ?? configBusiness ?? mineAdded?.business).map(normalizedBusiness)

    func real(_ p: String) -> String { URL(fileURLWithPath: plainPath(p, home: home)).resolvingSymlinksInPath().path }
    let picked = folders.map { f -> (key: String, real: String, ic: Bool) in let k = plainPath(f, home: home); return (k, real(f), ignoresCase(k)) }
    /// The picked folder `path` is or is inside, and what follows it ("" when it is the folder).
    func within(_ path: String) -> (key: String, rest: String)? {
        let r = real(path)
        for f in picked {
            let a = f.ic ? r.lowercased() : r, b = f.ic ? f.real.lowercased() : f.real
            if a == b { return (f.key, "") }
            if a.hasPrefix(b == "/" ? "/" : b + "/") { return (f.key, String(r.dropFirst(f.real == "/" ? 0 : f.real.count))) }
        }
        return nil
    }

    struct C: Decodable { struct R: Decodable { var localPath: String?; var business: String? }; var repos: [String: R]? }
    var repos = Set(mineAdded.map { Array($0.repos.keys) } ?? [])
    for (repo, r) in configData.flatMap({ try? JSONDecoder().decode(C.self, from: $0) })?.repos ?? [:] {
        guard let l = r.localPath, within(l) != nil else { continue }
        if let b = r.business.map(normalizedBusiness), b != e.business { e.takenRepos[repo] = b }
        else if e.business != nil { repos.insert(repo) }
    }
    for (project, s) in added where project != mineKey {
        guard let a = s.added, a.building else { continue }
        for (repo, r) in a.repos where within(r.localPath) != nil && !repos.contains(repo) { e.takenRepos[repo] = a.business }
    }
    e.repos = repos.sorted()
    for t in t3Projects {
        guard let (key, rest) = within(t.root) else { continue }
        let folder = key == "/" ? rest : key + rest
        if e.t3Projects[folder] == nil { e.t3Projects[folder] = t.id }
    }
    return e
}
