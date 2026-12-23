import Foundation

// Step 10, part 2: the setup checklist of Add project… (spec: step-10-add-project.md, flow 5). Each step runner returns a
// plain-English line for the checklist or throws a plain-English `SetupFailure`. Nothing is ever forced, and nothing is pushed
// to a repo GitHub does not call private.

/// Why a setup step failed, in words he can act on.
public struct SetupFailure: Error, CustomStringConvertible, Equatable, Sendable {
    public var description: String
    /// True when `t3 project add` ran before the failure: the app records it, so a Retry only looks the project up.
    public var afterAdd = false
    public init(_ description: String, afterAdd: Bool = false) { self.description = description; self.afterAdd = afterAdd }
}

private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
private func said(_ r: CommandResult) -> String {
    let text = [r.err, r.out].map(trimmed).first { !$0.isEmpty } ?? coreText("no message", table: "AddProject")
    return String(text.prefix(600))
}

/// GitHub's visibility of a repo ("PRIVATE", "PUBLIC", "INTERNAL"), or nil when gh cannot see it.
private func visibility(_ repo: String, runner: any CommandRunner, in dir: URL) -> String? {
    let v = runner.run(["gh", "repo", "view", repo, "--json", "visibility", "-q", ".visibility"], in: dir)
    guard v.status == 0 else { return nil }
    let s = trimmed(v.out).uppercased()
    return s.isEmpty ? nil : s
}

/// GitHub's visibility as he reads it: PUBLIC and INTERNAL in his language, anything else lower-cased as GitHub said it.
/// Only the message uses this; the privacy checks compare GitHub's own value.
func visibilityName(_ v: String) -> String {
    switch v {
    case "PUBLIC": coreText("public", table: "AddProject")
    case "INTERNAL": coreText("internal", table: "AddProject")
    default: v.lowercased()
    }
}

private func notPrivate(_ repo: String, _ v: String) -> SetupFailure {
    SetupFailure(coreText("GitHub says %@ is %@, not private, so nothing will be pushed to it. Make it private on GitHub, then Retry.", table: "AddProject", repo, visibilityName(v)))
}

/// `gh repo create <repo> --private`, then GitHub must say PRIVATE. A repo that already exists counts as done only when it is
/// private and either Cherry Flow created it (`createdByUs`, kept in the draft) or it is empty and has the expected owner;
/// anything else is refused, so the push never goes into someone else's repo.
public func createPrivateRepo(_ repo: String, runner: any CommandRunner, createdByUs: Bool = false,
                              in dir: URL = FileManager.default.temporaryDirectory) throws -> String {
    if let v = visibility(repo, runner: runner, in: dir) {
        guard v == "PRIVATE" else { throw notPrivate(repo, v) }
        if createdByUs { return coreText("%@ is on GitHub, private (created by Cherry Flow).", table: "AddProject", repo) }
        let r = runner.run(["gh", "repo", "view", repo, "--json", "isEmpty,owner"], in: dir)
        struct V: Decodable { struct O: Decodable { var login: String }; var isEmpty: Bool; var owner: O }
        guard r.status == 0, let info = try? JSONDecoder().decode(V.self, from: Data(r.out.utf8)) else {
            throw SetupFailure(coreText("%@ already exists on GitHub and Cherry Flow could not tell whether it is empty, so nothing will be pushed to it. Retry when GitHub answers.", table: "AddProject", repo))
        }
        let owner = repo.split(separator: "/").first.map(String.init) ?? ""
        guard info.owner.login.caseInsensitiveCompare(owner) == .orderedSame else {
            throw SetupFailure(coreText("%@ already exists on GitHub and belongs to %@, so Cherry Flow will not push to it. Pick another name.", table: "AddProject", repo, info.owner.login))
        }
        guard info.isEmpty else {
            throw SetupFailure(coreText("%@ already exists on GitHub and has commits that Cherry Flow did not make, so it will not push to it. Pick another name, or push it yourself.", table: "AddProject", repo))
        }
        return coreText("%@ is already on GitHub, private and empty.", table: "AddProject", repo)
    }
    let c = runner.run(["gh", "repo", "create", repo, "--private"], in: dir)
    guard c.status == 0 else { throw SetupFailure(coreText("GitHub did not create %@: %@", table: "AddProject", repo, said(c))) }
    guard let v = visibility(repo, runner: runner, in: dir) else {
        throw SetupFailure(coreText("GitHub created %@ but could not say whether it is private, so nothing will be pushed yet. Retry in a moment.", table: "AddProject", repo))
    }
    guard v == "PRIVATE" else { throw notPrivate(repo, v) }
    return coreText("Created %@ on GitHub, private.", table: "AddProject", repo)
}

/// "owner/name" from a GitHub remote URL (https, ssh://, git@; optional .git and trailing slash), lower-cased. Nil for any other host.
private func strictGitHubRepo(_ url: String) -> String? {
    var u = trimmed(url)
    for prefix in ["https://github.com/", "http://github.com/", "ssh://git@github.com/", "git://github.com/", "git@github.com:", "https://www.github.com/"]
    where u.lowercased().hasPrefix(prefix) {
        u = String(u.dropFirst(prefix.count))
        while u.hasSuffix("/") { u.removeLast() }
        if u.lowercased().hasSuffix(".git") { u.removeLast(4) }
        let parts = u.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return u.lowercased()
    }
    return nil
}

/// Pushes the base branch to `origin` (added when missing) after GitHub says the repo is private and, for a repo with
/// `scripts/check-private.sh`, after that check passes. `origin`, when there, must name exactly the approved repo. The check reads
/// the checked-out files, so the branch pushed must be checked out with no uncommitted changes to tracked files. The branch name is
/// validated and pushed with an explicit refspec. Never forces.
public func pushBase(folder: String, repo: String, branch: String, hasPrivacyCheck: Bool, runner: any CommandRunner) throws -> String {
    let dir = URL(fileURLWithPath: folder, isDirectory: true)
    guard isPushableBranch(branch), !branch.isEmpty, !branch.hasPrefix("+"), !branch.hasPrefix("-"), !branch.contains(":"),
          runner.run(["git", "check-ref-format", "--branch", branch], in: dir).status == 0 else {
        throw SetupFailure(coreText("\"%@\" is not a branch name Cherry Flow will push. Set the base branch on the sheet, then Retry.", table: "AddProject", branch))
    }
    if hasPrivacyCheck {
        let head = trimmed(runner.run(["git", "symbolic-ref", "--short", "HEAD"], in: dir).out)
        guard head == branch else {
            throw SetupFailure(coreText("%1$@ has %2$@ checked out, and its privacy check reads the checked-out files, not %3$@. Check out %3$@, then Retry.", table: "AddProject", folder, head.isEmpty ? coreText("no branch", table: "AddProject") : head, branch))
        }
        let dirty = runner.run(["git", "status", "--porcelain", "--untracked-files=no"], in: dir)
        if dirty.status == 0, !trimmed(dirty.out).isEmpty {
            throw SetupFailure(coreText("%@ has uncommitted changes, and its privacy check reads the files as they are now, not what would be pushed. Commit or stash them, then Retry.", table: "AddProject", folder))
        }
        let check = runner.run(["bash", "scripts/check-private.sh"], in: dir)
        guard check.status == 0 else {
            let output = trimmed([check.out, check.err].map(trimmed).filter { !$0.isEmpty }.joined(separator: "\n"))
            throw SetupFailure(coreText("The privacy check (scripts/check-private.sh) failed, so nothing was pushed:\n%@", table: "AddProject", String(output.prefix(1500))))
        }
        // The first push sends the whole history, so it is checked too: every commit of the branch against .private-words.
        let words = ((try? String(contentsOf: dir.appendingPathComponent(".private-words"), encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).map { trimmed(String($0)) }.filter { !$0.isEmpty }
        if !words.isEmpty {
            let log = runner.run(["git", "log", "-p", "--format=commit %h", "refs/heads/\(branch)"], in: dir)
            guard log.status == 0 else { throw SetupFailure(coreText("The history of %@ could not be read, so nothing was pushed: %@", table: "AddProject", branch, said(log))) }
            let hits = commitsWithWords(log.out, words: words)
            if !hits.isEmpty {
                throw SetupFailure(coreText("Earlier commits of %@ hold words from .private-words (%@), so nothing was pushed. The first push sends the whole history: rewrite those commits or start a fresh branch, then Retry.", table: "AddProject", branch, hits.prefix(12).joined(separator: ", ") + (hits.count > 12 ? ", …" : "")))
            }
        }
    }
    guard let v = visibility(repo, runner: runner, in: dir) else {
        throw SetupFailure(coreText("GitHub could not say whether %@ is private, so nothing was pushed. Retry when GitHub answers.", table: "AddProject", repo))
    }
    guard v == "PRIVATE" else { throw notPrivate(repo, v) }
    let origin = runner.run(["git", "remote", "get-url", "origin"], in: dir)
    if origin.status == 0 {
        guard strictGitHubRepo(origin.out) == repo.lowercased() else {
            throw SetupFailure(coreText("%1$@'s origin is %2$@, not %3$@, so nothing was pushed. Point origin at %3$@ or take it off the sheet, then Retry.", table: "AddProject", folder, trimmed(origin.out), repo))
        }
    } else {
        let add = runner.run(["git", "remote", "add", "origin", "https://github.com/\(repo).git"], in: dir)
        guard add.status == 0 else { throw SetupFailure(coreText("Could not add origin to %@: %@", table: "AddProject", folder, said(add))) }
    }
    let push = runner.run(["git", "push", "-u", "origin", "refs/heads/\(branch):refs/heads/\(branch)"], in: dir)
    guard push.status == 0 else { throw SetupFailure(coreText("Pushing %@ to %@ failed: %@", table: "AddProject", branch, repo, said(push))) }
    return coreText("Pushed %@ to %@ (private).", table: "AddProject", branch, repo)
}

/// The commits (`git log -p --format=commit %h`) whose message or patch holds one of `words`, as check-private matches them:
/// case-insensitive whole words (letters, digits and _ make a word). The words themselves are never returned.
func commitsWithWords(_ log: String, words: [String]) -> [String] {
    let needles = words.map { $0.lowercased() }
    func isWordChar(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false }
    func holds(_ line: String) -> Bool {
        let l = line.lowercased()
        for w in needles {
            var from = l.startIndex
            while let r = l.range(of: w, range: from..<l.endIndex) {
                let before = r.lowerBound > l.startIndex ? l[l.index(before: r.lowerBound)] : nil
                let after = r.upperBound < l.endIndex ? l[r.upperBound] : nil
                if !isWordChar(before) && !isWordChar(after) { return true }
                from = l.index(after: r.lowerBound)
            }
        }
        return false
    }
    var hits: [String] = [], current: String?
    for line in log.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
        if line.hasPrefix("commit ") { current = String(line.dropFirst(7)); continue }
        if let c = current, !hits.contains(c), holds(line) { hits.append(c) }
    }
    return hits
}

/// A program on PATH, else in Homebrew's or ~/.local/bin. Nil when none is executable.
public func findTool(_ name: String, path: String?, home: URL, isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
    var dirs = (path ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
    for d in ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path] where !dirs.contains(d) { dirs.append(d) }
    return dirs.lazy.map { ($0.hasSuffix("/") ? $0 : $0 + "/") + name }.first(where: isExecutable)
}

/// One folder as the file system sees it: symlinks resolved, no trailing slash, macOS's /private prefix dropped, case folded on macOS.
func realPath(_ p: String) -> String {
    var path = URL(fileURLWithPath: trimmed(p)).resolvingSymlinksInPath().standardizedFileURL.path
    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
    for pre in ["/private/tmp", "/private/var", "/private/etc"] where path == pre || path.hasPrefix(pre + "/") { path = String(path.dropFirst("/private".count)) }
    #if os(macOS)
    path = path.lowercased()
    #endif
    return path
}

/// The folder whose T3 project a repo uses: the picked parent folder for a repo inside a folder holding several, else its own.
public func t3Folder(for folder: String, detected: [DetectedRepo]) -> String {
    detected.first { !$0.children.isEmpty && $0.children.contains { $0.folder == folder } }?.folder ?? folder
}

/// `t3 project add <folder>` (skipped when T3 already has it, and never run again once `alreadyAdded`), then the id whose
/// workspace root is the folder (as real paths), from `node <t3ctl> projects`. A t3ctl that cannot list projects fails the step,
/// so nothing is added blind. Without `t3`, he adds the folder in T3 himself.
public func addT3Project(folder: String, t3: String?, t3ctl: String, runner: any CommandRunner, alreadyAdded: Bool = false) throws -> (id: String, done: String) {
    let dir = URL(fileURLWithPath: folder, isDirectory: true), want = realPath(folder)
    func lookup() throws -> String? {
        let r = runner.run(["node", t3ctl, "projects"], in: dir)
        guard r.status == 0 else { throw SetupFailure(coreText("T3's project list could not be read (%@). Is T3 running? Retry when it is.", table: "AddProject", said(r))) }
        return parseT3Projects(r.out).first { realPath($0.root) == want }?.id
    }
    if let id = try lookup() { return (id, alreadyAdded ? coreText("Added %@ to T3 as project %@.", table: "AddProject", folder, id) : coreText("T3 already has this folder as project %@.", table: "AddProject", id)) }
    if alreadyAdded { throw SetupFailure(coreText("T3 was asked to add %@, but does not list it yet. Retry in a moment, or add it in T3 (Add project in its sidebar), then Retry", table: "AddProject", folder)) }
    guard let t3 else { throw SetupFailure(coreText("Add the folder in T3 (Add project in its sidebar), then Retry", table: "AddProject")) }
    let add = runner.run([t3, "project", "add", folder], in: dir)
    guard add.status == 0 else { throw SetupFailure(coreText("T3 could not add %@: %@. Add the folder in T3 (Add project in its sidebar), then Retry", table: "AddProject", folder, said(add))) }
    let found: String?
    do { found = try lookup() } catch let f as SetupFailure { throw SetupFailure(f.description, afterAdd: true) }
    guard let id = found else { throw SetupFailure(coreText("T3 added %@, but t3ctl does not list it yet. Retry in a moment.", table: "AddProject", folder), afterAdd: true) }
    return (id, coreText("Added %@ to T3 as project %@.", table: "AddProject", folder, id))
}

// MARK: - What the dispatcher gets

private func mostCommon(_ role: String, _ configPicks: [String: [String: ModelPick]]) -> ModelPick? {
    var counts: [ModelPick: Int] = [:]
    for (_, roles) in configPicks { if let p = roles[role] { counts[p, default: 0] += 1 } }
    return counts.max { a, b in
        a.value != b.value ? a.value < b.value : (a.key.provider, a.key.model, a.key.effort?.rawValue ?? "") > (b.key.provider, b.key.model, b.key.effort?.rawValue ?? "")
    }?.key
}

private func addedPick(_ role: ModelRole, settings: AppSettings, configPicks: [String: [String: ModelPick]]) -> ModelPick? {
    settings.models[role] ?? mostCommon(role.rawValue, configPicks)
}

/// Problems with the picks a new repo would get: neither Settings nor config.json names a builder or a verifier, or both run on
/// one provider (an author never reviews their own code).
public func addedPicksProblems(settings: AppSettings, configPicks: [String: [String: ModelPick]]) -> [String] {
    let b = addedPick(.builder, settings: settings, configPicks: configPicks), v = addedPick(.verifier, settings: settings, configPicks: configPicks)
    var problems = [(ModelRole.builder, b), (.verifier, v)].compactMap { role, p in
        p == nil ? (role == .builder ? coreText("No builder model is set: choose one in Settings ▸ Models before adding a project.", table: "AddProject") : coreText("No verifier model is set: choose one in Settings ▸ Models before adding a project.", table: "AddProject")) : nil
    }
    if let b, let v, b.provider == v.provider {
        problems.append(coreText("A new repo's verifier would run on %@, the builder's provider. An author never reviews their own code: pick another provider for one of them in Settings ▸ Models.", table: "AddProject", v.provider))
    }
    return problems
}

/// The business and repos a locked sheet registers. Picks: Settings' global builder/verifier/decider when set, else the pick most
/// of config.json's repos use. Level C, no auto-merge, converge on, decider authority "technical".
public func addedProject(from sheet: ProjectSheet, settings: AppSettings, configPicks: [String: [String: ModelPick]]) -> AddedProject {
    let none = ResolvedPick(provider: "", model: "")
    let builder = addedPick(.builder, settings: settings, configPicks: configPicks).map(resolved) ?? none
    let verifier = addedPick(.verifier, settings: settings, configPicks: configPicks).map(resolved) ?? none
    let decider = addedPick(.decider, settings: settings, configPicks: configPicks).map(resolved)
    var repos: [String: AddedRepo] = [:]
    for r in sheet.repos where !r.github.isEmpty {
        var a = AddedRepo(business: addedBusinessName(sheet.business), t3Project: r.t3Project ?? sheet.existing.t3Projects[r.folder] ?? "", localPath: r.folder,
                          baseBranch: r.baseBranch, worktree: r.worktree, requireCi: r.requireCi, builder: builder, verifier: verifier, decider: decider)
        a.repoRules = trimmed(r.repoRules).isEmpty ? nil : r.repoRules
        a.verifierRules = trimmed(r.verifierRules).isEmpty ? nil : r.verifierRules
        repos[r.github] = a
    }
    return AddedProject(business: addedBusinessName(sheet.business), wip: sheet.wip, repos: repos)
}

/// A business name as the dispatcher kit compares it: trimmed, inner whitespace collapsed to one space, lower-cased.
public func addedBusinessName(_ b: String) -> String {
    trimmed(b).split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
}

/// Names the kit takes as one business: equal, or one is the other with a final s.
private func kin(_ a: String, _ b: String) -> Bool { a == b || a + "s" == b || a == b + "s" }

private let reservedNames: Set<String> = ["__proto__", "constructor", "prototype"]
private let providers: Set<String> = ["claudeAgent", "codex", "antigravity"]

/// "owner/name" as the kit takes it: letters, digits, `_ . -`, no `.`/`..` part, no final .git.
private func isRepoName(_ r: String) -> Bool {
    let parts = r.split(separator: "/", omittingEmptySubsequences: false)
    let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.-"))
    return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy { ok.contains($0) && $0.isASCII } }
        && !r.lowercased().hasSuffix(".git") && !reservedNames.contains(r)
}

/// Why the kit would refuse an added business (normalised name `n`); empty when it takes it. `earlier`: added names already accepted.
private func businessProblems(_ n: String, wip: Int, config: [String], earlier: [String], sameName: Int) -> [String] {
    var out: [String] = []
    if n.isEmpty || reservedNames.contains(n) { out.append(coreText("the business name is empty or not usable", table: "AddProject")) }
    if n.contains("]") || n.contains("\n") { out.append(coreText("the business \"%@\" cannot be carried in a card title (no ])", table: "AddProject", n)) }
    if !(1...5).contains(wip) { out.append(coreText("the WIP of %@ must be a whole number from 1 to 5 (it is %lld)", table: "AddProject", n, wip)) }
    if sameName > 1 { out.append(coreText("another added project also has the business %@", table: "AddProject", n)) }
    if let c = config.first(where: { kin($0, n) }) { out.append(coreText("config.json already has the business %@ (with or without a final s), and keeps it", table: "AddProject", c)) }
    if let e = earlier.first(where: { kin($0, n) }) { out.append(coreText("the business %@ was added before, and %@ is the same with or without a final s", table: "AddProject", e, n)) }
    return out
}

/// Why the kit would refuse an added repo; empty when it takes it. `others`: other added repo names (any case clash refuses both).
func repoProblems(_ repo: String, _ r: AddedRepo, configRepos: Set<String>, configTaken: Set<String>, others: [String]) -> [String] {
    var out: [String] = []
    if !isRepoName(repo) { out.append(coreText("%@ is not an owner/name repo", table: "AddProject", repo)) }
    if configRepos.contains(where: { $0.lowercased() == repo.lowercased() }) { out.append(coreText("config.json already has %@, and keeps it", table: "AddProject", repo)) }
    if others.contains(where: { $0 != repo && $0.lowercased() == repo.lowercased() }) { out.append(coreText("another added repo is also named %@ but for case", table: "AddProject", repo)) }
    if trimmed(r.t3Project).isEmpty { out.append(coreText("%@ has no T3 project yet", table: "AddProject", repo)) }
    if !r.localPath.isEmpty, !(r.localPath.hasPrefix("/") || r.localPath.hasPrefix("~/")) { out.append(coreText("%@'s folder %@ is not an absolute path", table: "AddProject", repo, r.localPath)) }
    if trimmed(r.baseBranch).isEmpty { out.append(coreText("%@ has no base branch", table: "AddProject", repo)) }
    if configTaken.contains(r.t3Project) { out.append(coreText("%@'s T3 project %@ is one config.json's repos use", table: "AddProject", repo, r.t3Project)) }
    if !r.localPath.isEmpty, configTaken.contains(r.localPath) { out.append(coreText("%@'s folder %@ is one config.json's repos use", table: "AddProject", repo, r.localPath)) }
    for p in [r.builder, r.verifier] + (r.decider.map { [$0] } ?? []) where !providers.contains(p.provider) || p.model.isEmpty {
        out.append(p.provider.isEmpty ? coreText("%@ has no usable model on any provider", table: "AddProject", repo) : coreText("%@ has no usable model on %@", table: "AddProject", repo, p.provider)); break
    }
    if r.builder.provider == r.verifier.provider { out.append(coreText("%@'s builder and verifier are both on %@; an author never reviews their own code", table: "AddProject", repo, r.builder.provider)) }
    // The kit refuses an entry that still holds a SET_FROM_ placeholder anywhere (rules included).
    if let json = try? JSONEncoder().encode(r), let hit = String(decoding: json, as: UTF8.self).firstMatch(of: /SET_FROM_\w+/) {
        out.append(coreText("%@ holds %@, which the dispatcher reads as a placeholder to fill: write it another way", table: "AddProject", repo, String(hit.0)))
    }
    return out
}

/// config.json's t3Project ids and localPaths, which no added repo may reuse.
public func configTaken(_ config: Data?) -> Set<String> {
    struct C: Decodable { struct R: Decodable { var t3Project: String?; var localPath: String? }; var repos: [String: R]? }
    guard let config, let c = try? JSONDecoder().decode(C.self, from: config) else { return [] }
    return Set((c.repos ?? [:]).values.flatMap { [$0.t3Project, $0.localPath].compactMap { $0 } })
}

/// Plain-English problems that would make the kit drop this project's added business or repos (shown before Lock and checked again
/// by the dispatcher step). `projects`: every project's step 9 settings; this project's own entry is ignored.
public func addedProblems(_ added: AddedProject, project: String, projects: [String: ProjectStep9], configBusinesses: Set<String>,
                          configRepos: Set<String>, configTaken: Set<String>) -> [String] {
    let config = configBusinesses.map(addedBusinessName).filter { !reservedNames.contains($0) }
    let others = projects.filter { $0.key != project }.compactMap { $0.value.added?.building == true ? $0.value.added : nil }
    let n = addedBusinessName(added.business)
    var problems: [String] = []
    if !config.contains(n) {
        let same = others.filter { addedBusinessName($0.business) == n }.count + 1
        problems += businessProblems(n, wip: added.wip, config: config, earlier: others.map { addedBusinessName($0.business) }, sameName: same)
    }
    let otherRepos = others.flatMap { $0.repos.keys }
    for (repo, r) in added.repos.sorted(by: { $0.key < $1.key }) {
        problems += repoProblems(repo, r, configRepos: configRepos, configTaken: configTaken, others: otherRepos + added.repos.keys)
    }
    return problems.map { $0.prefix(1).uppercased() + $0.dropFirst() + "." }
}

/// A project's added business and repos after Add project… ran again: the earlier repos stay (the new sheet's win a clash).
/// After Stop building the earlier entry is not kept: the project is registered afresh.
public func mergedAdded(_ new: AddedProject, into old: AddedProject?) -> AddedProject {
    guard let old, old.building else { return new }
    var out = new
    out.repos = old.repos.merging(new.repos) { _, n in n }
    return out
}

/// The repos of every project still building, config.json's or not (first project by name wins a repo).
public func addedRepos(_ projects: [String: ProjectStep9]) -> [String: AddedRepo] {
    var out: [String: AddedRepo] = [:]
    for (_, s) in projects.sorted(by: { $0.key < $1.key }) {
        guard let a = s.added, a.building else { continue }
        for (repo, r) in a.repos where out[repo] == nil { out[repo] = r }
    }
    return out
}

/// The overrides file's `added` section, as the dispatcher kit will take it: projects still building, businesses normalised, and
/// nothing the kit would drop (a business config.json has or its kin, two projects with one name, WIP outside 1…5, a repo
/// config.json has in any case, a T3 project or folder config.json uses, a repo of a dropped business). Nil when nothing is left.
func addedSection(projects: [String: ProjectStep9], configBusinesses: Set<String>, configRepos: Set<String>, configTaken: Set<String> = []) -> AddedSection? {
    let config = configBusinesses.map(addedBusinessName).filter { !reservedNames.contains($0) }
    let building = projects.sorted(by: { $0.key < $1.key }).compactMap { $0.value.added?.building == true ? $0.value.added : nil }
    var count: [String: Int] = [:]
    for a in building { count[addedBusinessName(a.business), default: 0] += 1 }
    var section = AddedSection(), usable = Set(config)
    for a in building {
        let n = addedBusinessName(a.business)
        guard !config.contains(n) else { continue } // config.json's own business: its repos may still be added
        if businessProblems(n, wip: a.wip, config: config, earlier: Array(section.businesses.keys), sameName: count[n] ?? 0).isEmpty {
            section.businesses[n] = a.wip; usable.insert(n)
        }
    }
    let names = building.flatMap { $0.repos.keys }
    var seen: Set<String> = []
    for a in building where usable.contains(addedBusinessName(a.business)) {
        for (repo, r) in a.repos.sorted(by: { $0.key < $1.key }) where seen.insert(repo).inserted {
            guard repoProblems(repo, r, configRepos: configRepos, configTaken: configTaken, others: names).isEmpty else { continue }
            var entry = r
            entry.business = addedBusinessName(a.business)
            section.repos[repo] = entry
        }
    }
    let removed = projects.values.reduce(into: [String: Date]()) { all, step in
        all.merge(step.removedRepos ?? [:], uniquingKeysWith: max)
    }
    if !removed.isEmpty {
        let formatter = ISO8601DateFormatter()
        section.removedRepos = removed.mapValues { formatter.string(from: $0) }
    }
    return section.businesses.isEmpty && section.repos.isEmpty && removed.isEmpty ? nil : section
}

/// The added repos the dispatcher kit will take: what the app serves, so New Feature… plans only for repos that get built.
public func acceptedAddedRepos(_ projects: [String: ProjectStep9], configBusinesses: Set<String>, configRepos: Set<String>, configTaken: Set<String>) -> [String: AddedRepo] {
    addedSection(projects: projects, configBusinesses: configBusinesses, configRepos: configRepos, configTaken: configTaken)?.repos ?? [:]
}

// MARK: - Vault

/// The vault's "Project Overview.md", written once: an existing note is his and stays as it is.
public func starterNoteEvent(project: String, text: String, at: Date) -> VaultEvent {
    VaultEvent(id: "project/\(project)/overview", project: project, message: "\(project): project overview",
               changes: [.note(path: "Project Overview.md", text: text)], at: at)
}
