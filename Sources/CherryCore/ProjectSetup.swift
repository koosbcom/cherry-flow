import Foundation

// Step 10, part 2: the setup checklist of Add project… (spec: step-10-add-project.md, flow 5). Each step runner returns a
// plain-English line for the checklist or throws a plain-English `SetupFailure`. Nothing is ever forced, and nothing is pushed
// to a repo GitHub does not call private.

/// Why a setup step failed, in words he can act on.
public struct SetupFailure: Error, CustomStringConvertible, Equatable, Sendable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
private func said(_ r: CommandResult) -> String {
    let text = [r.err, r.out].map(trimmed).first { !$0.isEmpty } ?? "no message"
    return String(text.prefix(600))
}

/// GitHub's visibility of a repo ("PRIVATE", "PUBLIC", "INTERNAL"), or nil when gh cannot see it.
private func visibility(_ repo: String, runner: any CommandRunner, in dir: URL) -> String? {
    let v = runner.run(["gh", "repo", "view", repo, "--json", "visibility", "-q", ".visibility"], in: dir)
    guard v.status == 0 else { return nil }
    let s = trimmed(v.out).uppercased()
    return s.isEmpty ? nil : s
}

private func notPrivate(_ repo: String, _ v: String) -> SetupFailure {
    SetupFailure("GitHub says \(repo) is \(v.lowercased()), not private, so nothing will be pushed to it. Make it private on GitHub, then Retry.")
}

/// `gh repo create <repo> --private`, then GitHub must say PRIVATE. A repo that already exists and is private counts as done
/// (a retry); one that exists and is not private is refused.
public func createPrivateRepo(_ repo: String, runner: any CommandRunner, in dir: URL = FileManager.default.temporaryDirectory) throws -> String {
    if let v = visibility(repo, runner: runner, in: dir) {
        guard v == "PRIVATE" else { throw notPrivate(repo, v) }
        return "\(repo) is already on GitHub, private."
    }
    let c = runner.run(["gh", "repo", "create", repo, "--private"], in: dir)
    guard c.status == 0 else { throw SetupFailure("GitHub did not create \(repo): \(said(c))") }
    guard let v = visibility(repo, runner: runner, in: dir) else {
        throw SetupFailure("GitHub created \(repo) but could not say whether it is private, so nothing will be pushed yet. Retry in a moment.")
    }
    guard v == "PRIVATE" else { throw notPrivate(repo, v) }
    return "Created \(repo) on GitHub, private."
}

/// Pushes the base branch to `origin` (added when missing) after GitHub says the repo is private and, for a repo with
/// `scripts/check-private.sh`, after that check passes. The check reads tracked files as they are on disk, so uncommitted
/// changes to tracked files stop the push: the check would not read what is pushed. Never forces.
public func pushBase(folder: String, repo: String, branch: String, hasPrivacyCheck: Bool, runner: any CommandRunner) throws -> String {
    let dir = URL(fileURLWithPath: folder, isDirectory: true)
    if hasPrivacyCheck {
        let dirty = runner.run(["git", "status", "--porcelain", "--untracked-files=no"], in: dir)
        if dirty.status == 0, !trimmed(dirty.out).isEmpty {
            throw SetupFailure("\(folder) has uncommitted changes, and its privacy check reads the files as they are now, not what would be pushed. Commit or stash them, then Retry.")
        }
        let check = runner.run(["bash", "scripts/check-private.sh"], in: dir)
        guard check.status == 0 else {
            let output = trimmed([check.out, check.err].map(trimmed).filter { !$0.isEmpty }.joined(separator: "\n"))
            throw SetupFailure("The privacy check (scripts/check-private.sh) failed, so nothing was pushed:\n\(String(output.prefix(1500)))")
        }
    }
    guard let v = visibility(repo, runner: runner, in: dir) else {
        throw SetupFailure("GitHub could not say whether \(repo) is private, so nothing was pushed. Retry when GitHub answers.")
    }
    guard v == "PRIVATE" else { throw notPrivate(repo, v) }
    if runner.run(["git", "remote", "get-url", "origin"], in: dir).status != 0 {
        let add = runner.run(["git", "remote", "add", "origin", "https://github.com/\(repo).git"], in: dir)
        guard add.status == 0 else { throw SetupFailure("Could not add origin to \(folder): \(said(add))") }
    }
    let push = runner.run(["git", "push", "-u", "origin", branch], in: dir)
    guard push.status == 0 else { throw SetupFailure("Pushing \(branch) to \(repo) failed: \(said(push))") }
    return "Pushed \(branch) to \(repo) (private)."
}

/// A program on PATH, else in Homebrew's or ~/.local/bin. Nil when none is executable.
public func findTool(_ name: String, path: String?, home: URL, isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
    var dirs = (path ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
    for d in ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path] where !dirs.contains(d) { dirs.append(d) }
    return dirs.lazy.map { ($0.hasSuffix("/") ? $0 : $0 + "/") + name }.first(where: isExecutable)
}

private func samePath(_ a: String, _ b: String) -> Bool {
    func norm(_ p: String) -> String { var p = trimmed(p); while p.count > 1 && p.hasSuffix("/") { p.removeLast() }; return p }
    return norm(a) == norm(b)
}

// TEMP until part 1: part 1's `parseT3Projects` replaces this at the merge. `t3ctl projects` prints `<id>  <title>  <workspaceRoot>`,
// fields split by two or more spaces (a title may hold single spaces).
private func t3ProjectRows(_ output: String) -> [(id: String, title: String, root: String)] {
    output.split(whereSeparator: \.isNewline).compactMap { line in
        let fields = line.components(separatedBy: "  ").map(trimmed).filter { !$0.isEmpty }
        guard fields.count >= 3 else { return nil }
        return (fields[0], fields[1..<(fields.count - 1)].joined(separator: "  "), fields[fields.count - 1])
    }
}

/// `t3 project add <folder>` (skipped when T3 already has it), then the id whose workspace root is the folder, from
/// `node <t3ctl> projects`. Without `t3`, he adds the folder in T3 himself.
public func addT3Project(folder: String, t3: String?, t3ctl: String, runner: any CommandRunner) throws -> (id: String, done: String) {
    let dir = URL(fileURLWithPath: folder, isDirectory: true)
    func lookup() -> String? {
        let r = runner.run(["node", t3ctl, "projects"], in: dir)
        guard r.status == 0 else { return nil }
        return t3ProjectRows(r.out).first { samePath($0.root, folder) }?.id
    }
    if let id = lookup() { return (id, "T3 already has this folder as project \(id).") }
    guard let t3 else { throw SetupFailure("Add the folder in T3 (Add project in its sidebar), then Retry") }
    let add = runner.run([t3, "project", "add", folder], in: dir)
    guard add.status == 0 else { throw SetupFailure("T3 could not add \(folder): \(said(add)). Add the folder in T3 (Add project in its sidebar), then Retry") }
    guard let id = lookup() else { throw SetupFailure("T3 added \(folder), but t3ctl does not list it yet. Retry in a moment.") }
    return (id, "Added \(folder) to T3 as project \(id).")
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
        p == nil ? "No \(role.rawValue) model is set: choose one in Settings ▸ Models before adding a project." : nil
    }
    if let b, let v, b.provider == v.provider {
        problems.append("A new repo's verifier would run on \(v.provider), the builder's provider. An author never reviews their own code: pick another provider for one of them in Settings ▸ Models.")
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
        var a = AddedRepo(business: sheet.business, t3Project: r.t3Project ?? sheet.existing.t3Projects[r.folder] ?? "", localPath: r.folder,
                          baseBranch: r.baseBranch, worktree: r.worktree, requireCi: r.requireCi, builder: builder, verifier: verifier, decider: decider)
        a.repoRules = trimmed(r.repoRules).isEmpty ? nil : r.repoRules
        a.verifierRules = trimmed(r.verifierRules).isEmpty ? nil : r.verifierRules
        repos[r.github] = a
    }
    return AddedProject(business: sheet.business, wip: sheet.wip, repos: repos)
}

/// Business names as the dispatcher matches them: case-insensitive, with or without a final s.
func businessKey(_ b: String) -> String {
    let n = trimmed(b).lowercased()
    return n.count > 1 && n.hasSuffix("s") ? String(n.dropLast()) : n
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

/// The overrides file's `added` section: projects still building, without a business or repo config.json already has.
/// Nil when nothing is left.
func addedSection(projects: [String: ProjectStep9], configBusinesses: Set<String>, configRepos: Set<String>) -> AddedSection? {
    var section = AddedSection()
    let own = Set(configBusinesses.map(businessKey))
    var taken = own
    for (_, s) in projects.sorted(by: { $0.key < $1.key }) {
        guard let a = s.added, a.building else { continue }
        if taken.insert(businessKey(a.business)).inserted { section.businesses[a.business.lowercased()] = a.wip }
    }
    for (repo, r) in addedRepos(projects) where !configRepos.contains(repo) { section.repos[repo] = r }
    return section.businesses.isEmpty && section.repos.isEmpty ? nil : section
}

// MARK: - Vault

/// The vault's "Project Overview.md", written once: an existing note is his and stays as it is.
public func starterNoteEvent(project: String, text: String, at: Date) -> VaultEvent {
    VaultEvent(id: "project/\(project)/overview", project: project, message: "\(project): project overview",
               changes: [.note(path: "Project Overview.md", text: text)], at: at)
}
