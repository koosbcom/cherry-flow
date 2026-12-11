import Foundation

// Step 10, part 1: what the folders Sergio picks for Add project… already say (git, GitHub origin, base branch, stack, CI, agent
// files, required checks), what already exists for the name (business, repos, T3 projects), the first sheet, and what blocks locking it.

// MARK: - Detection

/// One picked folder. A folder that is not itself a repo lists the repos one level down as `children`. Required checks are asked
/// of GitHub only for a GitHub origin; everything else is read from the folder and git.
public func detectFolder(_ folder: URL, runner: any CommandRunner) -> DetectedRepo {
    let dir = folder.standardizedFileURL, fm = FileManager.default
    guard fm.fileExists(atPath: dir.appendingPathComponent(".git").path) else {
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        let kids = names.map { dir.appendingPathComponent($0, isDirectory: true) }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent(".git").path) }
        return DetectedRepo(folder: dir.path, children: kids.map { detectFolder($0, runner: runner) })
    }
    func git(_ args: String...) -> String? {
        let r = runner.run(["git"] + args, in: dir)
        return r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    let origin = git("remote", "get-url", "origin") ?? ""
    let github = githubRepo(fromRemote: origin)
    let originHead = git("symbolic-ref", "--short", "refs/remotes/origin/HEAD").map { $0.hasPrefix("origin/") ? String($0.dropFirst(7)) : $0 }
    let base = [originHead, git("symbolic-ref", "--short", "HEAD")].compactMap { $0 }.first { !$0.isEmpty } ?? "main"
    let files = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
    return DetectedRepo(
        folder: dir.path, github: github, otherRemote: github == nil && !origin.isEmpty ? origin : nil, baseBranch: base, isGit: true,
        dirty: !(git("status", "--porcelain") ?? "").isEmpty, stack: detectedStack(files), ciFiles: ciFiles(dir),
        hasAgentsFile: files.contains("AGENTS.md") || files.contains("CLAUDE.md"),
        hasPrivacyCheck: fm.fileExists(atPath: dir.appendingPathComponent("scripts/check-private.sh").path),
        requiredChecks: github.flatMap { requiredChecks(repo: $0, branch: base, runner: runner) })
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

/// The checks GitHub requires on `branch`: rulesets (`rules/branches`) and classic protection together, each once. [] when GitHub
/// says there are none (no rules, the branch not protected, required checks off, or protection not offered on the plan). Nil when
/// gh fails for any other reason (offline, not signed in, no access) or answers something unreadable.
public func requiredChecks(repo: String, branch: String, runner: any CommandRunner) -> [String]? {
    let here = FileManager.default.temporaryDirectory
    let rules = runner.run(["gh", "api", "repos/\(repo)/rules/branches/\(branch)"], in: here)
    guard rules.status == 0, let list = (try? JSONSerialization.jsonObject(with: Data(rules.out.utf8))) as? [[String: Any]] else { return nil }
    var checks: [String] = []
    func add(_ c: Any?) { if let c = c as? String, !c.isEmpty, !checks.contains(c) { checks.append(c) } }
    for rule in list where rule["type"] as? String == "required_status_checks" {
        for c in ((rule["parameters"] as? [String: Any])?["required_status_checks"] as? [[String: Any]]) ?? [] { add(c["context"]) }
    }
    let p = runner.run(["gh", "api", "repos/\(repo)/branches/\(branch)/protection/required_status_checks"], in: here)
    if p.status == 0 {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(p.out.utf8))) as? [String: Any] else { return nil }
        for c in (o["contexts"] as? [Any]) ?? [] { add(c) }
        for c in (o["checks"] as? [[String: Any]]) ?? [] { add(c["context"]) }
    } else {
        let said = p.out + p.err
        let none = ["Branch not protected", "Required status checks not enabled", "Upgrade to GitHub Pro"]
        guard none.contains(where: said.contains) else { return nil }
    }
    return checks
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

/// A path with `~` expanded and no trailing slash, for comparing folders.
private func plainPath(_ p: String, home: URL) -> String {
    let t = p.trimmingCharacters(in: .whitespaces)
    let full = t == "~" ? home.path : t.hasPrefix("~/") ? home.path + "/" + t.dropFirst(2) : t
    return URL(fileURLWithPath: full).standardizedFileURL.path
}

/// What already exists for `name`, for upgrade in place. The business: the one the project's settings keep, else config.json's
/// (its `wip`, as the dispatcher matches names), else one an earlier Add project… added. Repos: config.json's whose `localPath` is
/// a picked folder or inside one, plus repos added before. T3 projects: those whose root is a picked folder (keyed by that folder).
public func existingProject(name: String, cards: Int, vaultFolder: String?, vaultRepo: String?, configData: Data?, added: [String: ProjectStep9],
                            t3Projects: [(id: String, title: String, root: String)], folders: [String],
                            home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ExistingProject {
    var e = ExistingProject()
    e.cards = cards; e.vaultFolder = vaultFolder; e.vaultRepo = vaultRepo
    let mine = added.first { sameName($0.key, name) }?.value
    let configBusiness = configData.flatMap { dispatcherBusinesses(config: $0) }.flatMap { dispatcherBusiness(project: name, businesses: $0) }
    e.business = mine?.business ?? configBusiness ?? mine?.added?.business
    let picked = folders.map { plainPath($0, home: home) }
    struct C: Decodable { struct R: Decodable { var localPath: String? }; var repos: [String: R]? }
    let served = (configData.flatMap { try? JSONDecoder().decode(C.self, from: $0) }?.repos ?? [:]).compactMap { repo, r -> String? in
        guard let l = r.localPath else { return nil }
        let p = plainPath(l, home: home)
        return picked.contains { p == $0 || p.hasPrefix($0 == "/" ? "/" : $0 + "/") } ? repo : nil
    }
    e.repos = Array(Set(served + (mine?.added.map { Array($0.repos.keys) } ?? []))).sorted()
    for (folder, p) in zip(folders, picked) {
        if let t = t3Projects.first(where: { plainPath($0.root, home: home) == p }) { e.t3Projects[folder] = t.id }
    }
    return e
}
