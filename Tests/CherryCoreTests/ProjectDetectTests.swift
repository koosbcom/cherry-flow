import Foundation
import Testing
@testable import CherryCore

// Step 10, part 1: Add project… detects what the picked folders say (real git in temp folders), asks GitHub for required checks
// (gh answered by the test), finds what already exists for the name, drafts the sheet and lists what blocks locking it.

/// Runs git for real; answers gh from `answers`: `gh api … <path>` by its path, any other gh command by its words joined with
/// spaces. Records what was asked; anything else fails as offline.
private final class Gh: CommandRunner, @unchecked Sendable {
    var answers: [String: CommandResult] = [:]; var asked: [String] = []; var full: [[String]] = []; var failStatus = false
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if failStatus, args.prefix(2) == ["git", "status"] { return CommandResult(status: 128, out: "", err: "fatal: index file corrupt") }
        if args.first == "gh" {
            let key = args.prefix(2) == ["gh", "api"] ? args.last! : args.dropFirst().joined(separator: " ")
            asked.append(key); full.append(args)
            return answers[key] ?? CommandResult(status: 1, out: "", err: "error connecting to api.github.com")
        }
        return ProcessRunner().run(args, in: dir)
    }
}
private func view(_ repo: String) -> String { "repo view \(repo) --json defaultBranchRef -q .defaultBranchRef.name" }

private func ok(_ json: String) -> CommandResult { CommandResult(status: 0, out: json, err: "") }
private func notFound(_ message: String) -> CommandResult {
    CommandResult(status: 1, out: #"{"message":"\#(message)","documentation_url":"https://docs.github.com/rest","status":"404"}"#, err: "gh: \(message) (HTTP 404)\n")
}

private func temp(_ name: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u.resolvingSymlinksInPath()
}
@discardableResult private func git(_ args: String..., in dir: URL) -> CommandResult { ProcessRunner().run(["git"] + args, in: dir) }
private func write(_ text: String, _ path: String, in dir: URL) throws {
    let u = dir.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: u, atomically: true, encoding: .utf8)
}
/// A repo on `branch` with one commit.
private func repo(_ dir: URL, branch: String = "main", origin: String? = nil) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    git("init", "-q", "-b", branch, in: dir)
    git("config", "user.name", "Test", in: dir); git("config", "user.email", "test@localhost", in: dir)
    try write("# readme\n", "README.md", in: dir)
    git("add", "-A", in: dir); git("commit", "-q", "-m", "first", in: dir)
    if let origin { git("remote", "add", "origin", origin, in: dir) }
}

private let rules = #"[{"type":"deletion","ruleset_source_type":"Repository","ruleset_id":1},{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"build","integration_id":15368},{"context":"lint"}]}}]"#
private let protection = #"{"url":"x","strict":true,"contexts":["build","test"],"checks":[{"context":"build","app_id":15368},{"context":"test","app_id":null},{"context":"e2e","app_id":null}]}"#

@Suite(.serialized) struct ProjectDetectTests {
    // MARK: detectFolder

    @Test("a GitHub repo: owner/name from ssh, origin's HEAD as base, clean, stack, CI, agents file, privacy check, required checks")
    func githubRepo() throws {
        let root = try temp("detect"), d = root.appendingPathComponent("Storefront")
        try repo(d, branch: "work", origin: "git@github.com:acme/storefront.git")
        try write("// swift-tools-version: 6.2\n", "Package.swift", in: d)
        try write("on: push\n", ".github/workflows/ci.yml", in: d)
        try write("on: push\n", ".github/workflows/release.yaml", in: d)
        try write("notes\n", ".github/workflows/README.md", in: d)
        try write("# rules\n", "CLAUDE.md", in: d)
        try write("#!/bin/sh\n", "scripts/check-private.sh", in: d)
        git("add", "-A", in: d); git("commit", "-q", "-m", "files", in: d)
        git("update-ref", "refs/remotes/origin/trunk", "HEAD", in: d)
        git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk", in: d)
        let gh = Gh()
        gh.answers["repos/acme/storefront/rules/branches/trunk"] = ok(rules)
        gh.answers["repos/acme/storefront/branches/trunk/protection/required_status_checks"] = notFound("Branch not protected")
        let r = detectFolder(d, runner: gh)
        #expect(r.folder == d.path)
        #expect(r.isGit && !r.dirty)
        #expect(r.github == "acme/storefront" && r.otherRemote == nil)
        #expect(r.baseBranch == "trunk")
        #expect(r.stack == ["Swift", "SwiftPM"])
        #expect(r.ciFiles == [".github/workflows/ci.yml", ".github/workflows/release.yaml"])
        #expect(r.hasAgentsFile && r.hasPrivacyCheck)
        #expect(r.requiredChecks == ["build", "lint"])
        #expect(r.children.isEmpty)
    }

    @Test("https origin; no origin HEAD: the current branch; untracked files are not dirty")
    func httpsAndCurrentBranch() throws {
        let d = try temp("detect")
        try repo(d, branch: "develop", origin: "https://github.com/acme/web-shop.git")
        try write("{}\n", "package.json", in: d)
        try write("{}\n", "tsconfig.json", in: d)
        try write("lock\n", "pnpm-lock.yaml", in: d)
        let r = detectFolder(d, runner: Gh())
        #expect(r.github == "acme/web-shop")
        #expect(r.baseBranch == "develop")
        #expect(!r.dirty) // only untracked files: never pushed, so not dirty (joins review)
        #expect(r.stack == ["TypeScript", "pnpm"])
        #expect(r.requiredChecks == nil)   // gh failed: not known
        #expect(!r.hasAgentsFile && !r.hasPrivacyCheck && r.ciFiles.isEmpty)
    }

    @Test("a non-GitHub origin is shown, not used; no commit yet still reads the branch; no GitHub remote asks gh nothing")
    func otherRemote() throws {
        let d = try temp("detect"), gh = Gh()
        git("init", "-q", "-b", "trunk", in: d)
        git("remote", "add", "origin", "git@gitlab.example.com:team/tool.git", in: d)
        let r = detectFolder(d, runner: gh)
        #expect(r.isGit && r.github == nil && r.otherRemote == "git@gitlab.example.com:team/tool.git")
        #expect(r.baseBranch == "trunk" && !r.baseHasCommits)
        #expect(r.requiredChecks == nil && gh.asked.isEmpty)
    }

    @Test("stacks from marker files", arguments: [
        (["package.json", "yarn.lock"], ["JavaScript", "yarn"]),
        (["package.json", "package-lock.json"], ["JavaScript", "npm"]),
        (["pyproject.toml", "uv.lock"], ["Python", "uv"]),
        (["requirements.txt"], ["Python"]),
        (["go.mod"], ["Go"]),
        (["Cargo.toml"], ["Rust", "Cargo"]),
        (["main.tf", "variables.tf"], ["Terraform"]),
        (["Gemfile"], ["Ruby"]),
        (["pom.xml"], ["Java", "Maven"]),
        (["build.gradle.kts"], ["Kotlin", "Gradle"]),
        (["Package.swift", "infra/main.tf"], ["Swift", "SwiftPM"]),
    ])
    func stacks(files: [String], stack: [String]) throws {
        let d = try temp("stack")
        try repo(d)
        for f in files { try write("x\n", f, in: d) }
        #expect(detectFolder(d, runner: Gh()).stack == stack)
    }

    @Test("other CI files are found")
    func otherCI() throws {
        let d = try temp("ci")
        try repo(d)
        try write("x\n", ".gitlab-ci.yml", in: d)
        try write("x\n", ".circleci/config.yml", in: d)
        try write("# a\n", "AGENTS.md", in: d)
        let r = detectFolder(d, runner: Gh())
        #expect(r.ciFiles == [".circleci/config.yml", ".gitlab-ci.yml"])
        #expect(r.hasAgentsFile)
    }

    @Test("a folder that is not a repo lists the repos one level down; a plain folder has none")
    func children() throws {
        let root = try temp("multi")
        try repo(root.appendingPathComponent("web"), origin: "git@github.com:acme/web.git")
        try repo(root.appendingPathComponent("api"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try repo(root.appendingPathComponent("docs/deep"))
        let r = detectFolder(root, runner: Gh())
        #expect(!r.isGit && r.github == nil)
        #expect(r.children.map(\.folder) == [root.appendingPathComponent("api").path, root.appendingPathComponent("web").path])
        #expect(r.children.map(\.github) == [nil, "acme/web"])
        let plain = try temp("plain")
        #expect(detectFolder(plain, runner: Gh()) == DetectedRepo(folder: plain.path))
    }

    // MARK: requiredChecks

    @Test("required checks: rulesets and classic protection together, each once")
    func checksUnion() {
        let gh = Gh()
        gh.answers["repos/acme/app/rules/branches/main"] = ok(rules)
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = ok(protection)
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .known(["build", "lint", "test", "e2e"]))
        #expect(gh.full.first == ["gh", "api", "--paginate", "--slurp", "repos/acme/app/rules/branches/main"])
    }

    @Test("no rules and an unprotected branch: known none; required checks off is known none too; a plan without protection says so")
    func checksNone() {
        let gh = Gh()
        gh.answers["repos/acme/app/rules/branches/main"] = ok("[]\n")
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = notFound("Branch not protected")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .known([]))
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = notFound("Required status checks not enabled")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .known([]))
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] =
            CommandResult(status: 1, out: "", err: "gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)\n")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .planLimited)
    }

    @Test("classic protection alone counts")
    func checksProtectionOnly() {
        let gh = Gh()
        gh.answers["repos/acme/app/rules/branches/main"] = ok("[]")
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = ok(#"{"contexts":["ci"],"checks":[]}"#)
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .known(["ci"]))
    }

    @Test("gh failing otherwise (offline, not signed in, no access, garbage) is not known")
    func checksUnknown() {
        let gh = Gh()
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .unknown)
        gh.answers["repos/acme/app/rules/branches/main"] = notFound("Not Found")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .unknown)
        gh.answers["repos/acme/app/rules/branches/main"] = ok("[]")
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = CommandResult(status: 1, out: "", err: "gh auth login required\n")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .unknown)
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = ok("<html>")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == .unknown)
    }

    // MARK: parseT3Projects

    @Test("t3ctl projects lines: id, title with single spaces, root")
    func t3Projects() {
        let out = """
        p-1  Storefront  /Users/me/dev/storefront
        deals  Deal Desk Tools  /Users/me/dev/My Deals

        broken line
        """
        let p = parseT3Projects(out)
        #expect(p.map(\.id) == ["p-1", "deals"])
        #expect(p.map(\.title) == ["Storefront", "Deal Desk Tools"])
        #expect(p.map(\.root) == ["/Users/me/dev/storefront", "/Users/me/dev/My Deals"])
    }

    // MARK: existingProject

    @Test("what exists: config.json business and repos in the picked folders, T3 projects rooted at a picked folder")
    func existingFromConfig() throws {
        let home = URL(fileURLWithPath: "/Users/me")
        let config = Data(#"""
        {"wip": {"Storefront": 2, "other": 1},
         "repos": {"acme/web": {"localPath": "~/dev/shop/web", "t3Project": "t1"},
                   "acme/api": {"localPath": "/Users/me/dev/shop/api/", "t3Project": "t1"},
                   "acme/else": {"localPath": "~/dev/else", "t3Project": "t2"}}}
        """#.utf8)
        let t3 = [(id: "t1", title: "Shop", root: "/Users/me/dev/shop"), (id: "t2", title: "Else", root: "/Users/me/dev/else")]
        let e = existingProject(name: "storefronts", cards: 4, vaultFolder: "/v/Storefront", vaultRepo: "acme/storefront-vault", configData: config,
                                added: [:], t3Projects: t3, folders: ["~/dev/shop"], home: home)
        #expect(e.cards == 4 && e.vaultFolder == "/v/Storefront" && e.vaultRepo == "acme/storefront-vault")
        #expect(e.business == "storefront")
        #expect(e.repos == ["acme/api", "acme/web"])
        #expect(e.t3Projects == ["/Users/me/dev/shop": "t1"])
    }

    @Test("what exists: a business and repos an earlier Add project… added; nothing for a new name")
    func existingAdded() {
        var s = ProjectStep9()
        s.added = AddedProject(business: "garden", wip: 2, repos: ["acme/garden": AddedRepo(business: "garden", t3Project: "g", localPath: "/x/garden",
            baseBranch: "main", requireCi: false, builder: ResolvedPick(provider: "a", model: "m"), verifier: ResolvedPick(provider: "b", model: "n"))])
        let e = existingProject(name: "Garden", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: nil, added: ["Garden": s], t3Projects: [], folders: ["/x/garden"])
        #expect(e.business == "garden" && e.repos == ["acme/garden"])
        let none = existingProject(name: "Fresh", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: Data("{}".utf8), added: ["Garden": s], t3Projects: [], folders: ["/x/fresh"])
        #expect(none == ExistingProject())
    }

    // MARK: draftSheet

    @Test("the first sheet: business, one repo per git repo, GitHub names, remotes to create, CI and T3 picks, worktree nil as today")
    func draft() {
        let a = DetectedRepo(folder: "/d/shop/web", github: "acme/web", baseBranch: "trunk", isGit: true, requiredChecks: ["build"])
        let b = DetectedRepo(folder: "/d/shop/My Api", baseBranch: "main", isGit: true)
        let shop = DetectedRepo(folder: "/d/shop", children: [a, b])
        let c = DetectedRepo(folder: "/d/tool", github: "acme/tool", isGit: true, requiredChecks: [])
        var existing = ExistingProject(); existing.t3Projects = ["/d/shop": "t1", "/d/tool": "t2"]
        let s = draftSheet(name: "Big Shop", detected: [shop, c], existing: existing, owner: "acme")
        #expect(s.name == "Big Shop" && s.business == "big shop" && s.wip == 2)
        #expect(s.vaultOwner == "acme" && s.stages == [.prod] && s.existing == existing)
        #expect(s.repos == [
            SheetRepo(folder: "/d/shop/web", github: "acme/web", createRemote: false, baseBranch: "trunk", requireCi: true, needsRequiredCheck: false, t3Project: "t1", repoRules: defaultRepoRules, verifierRules: defaultVerifierRules),
            SheetRepo(folder: "/d/shop/My Api", github: "acme/my-api", createRemote: true, baseBranch: "main", requireCi: false, needsRequiredCheck: true, t3Project: "t1", repoRules: defaultRepoRules, verifierRules: defaultVerifierRules),
            SheetRepo(folder: "/d/tool", github: "acme/tool", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: true, t3Project: "t2", repoRules: defaultRepoRules, verifierRules: defaultVerifierRules),
        ])
        #expect(s.repos.allSatisfy { $0.worktree == nil })
    }

    @Test("an existing business is kept; checks not known ask for nothing; a plain folder gives no repo")
    func draftExisting() {
        var existing = ExistingProject(); existing.business = "shops"
        let s = draftSheet(name: "Shop", detected: [DetectedRepo(folder: "/d/x", github: "acme/x", isGit: true), DetectedRepo(folder: "/d/plain")],
                           existing: existing, owner: nil)
        #expect(s.business == "shops")
        #expect(s.repos.count == 1 && !s.repos[0].requireCi && !s.repos[0].needsRequiredCheck && s.repos[0].t3Project == nil)
    }

    // MARK: sheetProblems

    private func sheet(_ repos: [SheetRepo], name: String = "Shop", business: String = "shop") -> ProjectSheet {
        var s = ProjectSheet(name: name, business: business); s.repos = repos; return s
    }
    private func r(_ github: String, folder: String? = nil, create: Bool = false) -> SheetRepo {
        SheetRepo(folder: folder ?? "/d/\(github.split(separator: "/").last!)", github: github, createRemote: create, baseBranch: "main", requireCi: false, needsRequiredCheck: false)
    }

    @Test("a good sheet has no problems")
    func clean() {
        let det = [DetectedRepo(folder: "/d/web", github: "acme/web", isGit: true, dirty: true), DetectedRepo(folder: "/d/new", isGit: true)]
        #expect(sheetProblems(sheet([r("acme/web"), r("acme/new", create: true)]), otherBusinesses: ["deals"], otherRepos: ["acme/other": "Deals"], detected: det) == [])
    }

    @Test("names: empty, with brackets")
    func names() {
        #expect(sheetProblems(sheet([r("acme/web")], name: "  "), otherBusinesses: [], otherRepos: [:]).first == "Give it a name.")
        #expect(sheetProblems(sheet([r("acme/web")], name: "[Shop]"), otherBusinesses: [], otherRepos: [:]).first == "A project name can't hold [ or ].")
    }

    @Test("a business that is another project's, also with an s either way, case ignored")
    func businessClash() {
        for b in ["Deals", "deal"] {
            let p = sheetProblems(sheet([r("acme/web")], business: b), otherBusinesses: ["deals"], otherRepos: [:])
            #expect(p == ["Another project already uses the business \"\(b)\"."])
        }
        #expect(sheetProblems(sheet([r("acme/web")], business: ""), otherBusinesses: [], otherRepos: [:]) == ["Give it a business."])
    }

    @Test("a repo another project uses, two rows on one repo, no repo")
    func repoClash() {
        #expect(sheetProblems(sheet([r("Acme/Web")]), otherBusinesses: [], otherRepos: ["acme/web": "Deals"], detected: [])
                == ["Acme/Web is already used by Deals."])
        #expect(sheetProblems(sheet([r("acme/web", folder: "/a"), r("ACME/web", folder: "/b")]), otherBusinesses: [], otherRepos: [:])
                == ["Two repos are both acme/web."])
        #expect(sheetProblems(sheet([]), otherBusinesses: [], otherRepos: [:]) == ["Pick a folder with at least one git repo."])
    }

    @Test("a folder that is not a git repo")
    func notGit() {
        let p = sheetProblems(sheet([r("acme/web")]), otherBusinesses: [], otherRepos: [:],
                              detected: [DetectedRepo(folder: "/d/web", github: "acme/web", isGit: true), DetectedRepo(folder: "/d/Notes")])
        #expect(p == ["Notes is not a git repo."])
    }

    @Test("a repo to create needs a valid GitHub owner/name", arguments: ["acme/my web", "acme/café", "-acme/web", "acme/..", "acme/web/x", "/web"])
    func badName(_ name: String) {
        #expect(sheetProblems(sheet([r(name, folder: "/d/web", create: true)]), otherBusinesses: [], otherRepos: [:])
                == ["GitHub repo \"\(name)\" isn't a name GitHub accepts: owner/name, with letters, digits, - . or _."])
    }

    @Test("a repo to create with no owner names the empty Owner on GitHub field")
    func noOwner() {
        #expect(sheetProblems(sheet([r("web", folder: "/d/web", create: true)]), otherBusinesses: [], otherRepos: [:])
                == ["Owner on GitHub is empty: fill it in, and the new repo becomes <owner>/web."])
    }

    @Test("WIP 1 to 5 for a new business; an existing one keeps its own, at least 1")
    func wip() {
        var s = sheet([r("acme/web")]); s.wip = 0
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == ["WIP must be 1 to 5."])
        s.wip = 6
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == ["WIP must be 1 to 5."])
        s.existing.business = "shop"; s.wip = 7
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == [])
        s.wip = 0
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == ["WIP must be at least 1."])
    }

    @Test("a dirty working tree is a note, not a problem, and only when setup pushes it")
    func dirty() {
        let det = [DetectedRepo(folder: "/d/new", isGit: true, dirty: true)]
        #expect(sheetProblems(sheet([r("acme/new", create: true)]), otherBusinesses: [], otherRepos: [:], detected: det) == [])
        #expect(sheetNotes(sheet([r("acme/new", create: true)]), detected: det) == ["new has uncommitted changes; only commits are pushed."])
        #expect(sheetNotes(sheet([r("acme/new", create: true)]), detected: [DetectedRepo(folder: "/d", children: det)]).count == 1)
        #expect(sheetNotes(sheet([r("acme/new")]), detected: det) == [])
    }

    // MARK: Review fixes

    @Test("GitHub remotes by host: github.com, www. and ssh., any user or port; never a lookalike host or a path that mentions it",
          arguments: [
        ("git@github.com:o/r.git", "o/r"), ("ssh://git@github.com/o/r", "o/r"), ("ssh://git@github.com:22/o/r.git", "o/r"),
        ("https://github.com/o/r", "o/r"), ("https://github.com/o/r.git", "o/r"), ("https://github.com/o/r/", "o/r"), ("https://github.com/o/r.git/", "o/r"),
        ("https://token@github.com/o/r.git", "o/r"), ("https://x:ghp_SECRET@github.com/o/r", "o/r"), ("https://GitHub.com/o/r", "o/r"),
        ("git@ssh.github.com:o/r.git", "o/r"), ("https://www.github.com/o/r", "o/r"), ("ssh://git@ssh.github.com:443/o/r.git", "o/r"),
        ("git@github.example.com:o/r.git", nil), ("https://github.example.com/o/r", nil), ("https://notgithub.com/o/r", nil),
        ("git@mygithub.com:o/r.git", nil), ("https://gitlab.com/group/github.com/r", nil), ("https://github.com/o/r/x", nil), ("/srv/github.com/o/r", nil),
    ] as [(String, String?)])
    func hosts(url: String, repo: String?) {
        #expect(CherryCore.githubRepo(fromRemote: url) == repo)
    }

    @Test("a non-GitHub origin is stored without its user or password")
    func secretsStripped() throws {
        let d = try temp("secret")
        try repo(d, origin: "https://x:glpat_SECRET@gitlab.com/o/r.git")
        let r = detectFolder(d, runner: Gh())
        #expect(r.github == nil && r.otherRemote == "https://gitlab.com/o/r.git")
        #expect(withoutUserinfo("git@gitlab.com:o/r.git") == "git@gitlab.com:o/r.git")
        let p = sheetProblems(draftSheet(name: "X", detected: [r], existing: ExistingProject(), owner: "me"), otherBusinesses: [], otherRepos: [:], detected: [r])
        #expect(p == ["\(d.lastPathComponent): origin points elsewhere: gitlab.com."])
    }

    @Test("any GitHub remote is used, not only origin; an origin elsewhere is a problem; insteadOf is followed")
    func otherRemoteNames() throws {
        let i = try temp("io")
        try repo(i, origin: "gh:o/r")
        git("config", "url.git@github.com:.insteadOf", "gh:", in: i)
        #expect(detectFolder(i, runner: Gh()).github == "o/r")
        let e = try temp("up")
        try repo(e, origin: "git@gitlab.com:me/r.git")
        git("remote", "add", "upstream", "git@github.com:o/r.git", in: e)
        let r = detectFolder(e, runner: Gh())
        #expect(r.github == "o/r" && r.otherRemote == "git@gitlab.com:me/r.git")
        let s = draftSheet(name: "X", detected: [r], existing: ExistingProject(), owner: "me")
        #expect(s.repos.map(\.createRemote) == [false] && s.repos[0].github == "o/r")
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:], detected: [r]) == ["\(e.lastPathComponent): origin points elsewhere: gitlab.com."])
        let f = try temp("noorigin")
        try repo(f)
        git("remote", "add", "github", "git@github.com:o/r.git", in: f)
        let rf = detectFolder(f, runner: Gh())
        #expect(rf.github == "o/r" && rf.otherRemote == nil)
        #expect(draftSheet(name: "X", detected: [rf], existing: ExistingProject(), owner: "me").repos.map(\.createRemote) == [false])
    }

    @Test("base branch: GitHub's default first, only a branch git can find; detached HEAD; no commit yet is a problem for a new repo")
    func bases() throws {
        let d = try temp("det")
        try repo(d, branch: "master")
        git("checkout", "-q", git("rev-parse", "HEAD", in: d).out.trimmingCharacters(in: .whitespacesAndNewlines), in: d)
        #expect(detectFolder(d, runner: Gh()).baseBranch == "master")

        let e = try temp("nocommit")
        git("init", "-q", "-b", "trunk", in: e)
        let re = detectFolder(e, runner: Gh())
        #expect(re.baseBranch == "trunk" && !re.baseHasCommits)
        let s = draftSheet(name: "X", detected: [re], existing: ExistingProject(), owner: "me")
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:], detected: [re]) == ["\(e.lastPathComponent) has no commits on trunk yet: commit first."])

        // On a feature branch with no origin/HEAD: main, which exists, not the branch he is on.
        let f = try temp("feat")
        try repo(f, origin: "git@github.com:o/r.git")
        git("checkout", "-q", "-b", "feature/x", in: f)
        let gh = Gh()
        gh.answers["repos/o/r/rules/branches/main"] = ok(#"[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build"}]}}]]"#)
        let rf = detectFolder(f, runner: gh)
        #expect(rf.baseBranch == "main" && rf.requiredChecks == ["build"])
        #expect(!gh.asked.contains { $0.contains("feature") })
        let sf = draftSheet(name: "X", detected: [rf], existing: ExistingProject(), owner: "o")
        #expect(sf.repos[0].requireCi && !sf.repos[0].needsRequiredCheck)

        // GitHub's default wins over a stale origin/HEAD; a default git can't find is passed over.
        git("branch", "-q", "develop", in: f)
        git("update-ref", "refs/remotes/origin/main", "HEAD", in: f)
        git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main", in: f)
        gh.answers[view("o/r")] = ok("develop\n")
        #expect(detectFolder(f, runner: gh).baseBranch == "develop")
        gh.answers[view("o/r")] = ok("release\n")
        #expect(detectFolder(f, runner: gh).baseBranch == "main")
    }

    @Test("a failed git status counts as not clean")
    func statusFails() throws {
        let d = try temp("status")
        try repo(d)
        let gh = Gh(); gh.failStatus = true
        #expect(detectFolder(d, runner: gh).dirty)
    }

    @Test("children: a symlink to a repo and another worktree of it are the same repo; files are skipped; a subfolder of a repo is not one")
    func kids() throws {
        let root = try temp("kids")
        try repo(root.appendingPathComponent("app"))
        try "loose".write(to: root.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("app-link"), withDestinationURL: root.appendingPathComponent("app"))
        git("worktree", "add", "-q", "-b", "wt", root.appendingPathComponent("app-wt").path, in: root.appendingPathComponent("app"))
        let r = detectFolder(root, runner: Gh())
        #expect(r.children.map { URL(fileURLWithPath: $0.folder).lastPathComponent } == ["app"])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app/src"), withIntermediateDirectories: true)
        #expect(!detectFolder(root.appendingPathComponent("app/src"), runner: Gh()).isGit)
    }

    @Test("untracked files only: not dirty, no note; the business is the name")
    func untrackedOnly() throws {
        let d = try temp("cf")
        try repo(d)
        try write("x", "Claude outputs/a.md", in: d)
        let r = detectFolder(d, runner: Gh())
        let s = draftSheet(name: "Cherry Flow", detected: [r], existing: ExistingProject(), owner: "me")
        #expect(!r.dirty && s.business == "cherry flow")
        #expect(sheetProblems(s, otherBusinesses: ["fleet", "garden", "bakery"], otherRepos: [:], detected: [r]) == [])
        #expect(sheetNotes(s, detected: [r]) == [])
    }

    @Test("required checks: rulesets stand when classic protection can't be read; required workflows count; pages; the branch encoded")
    func checksMore() {
        let gh = Gh()
        gh.answers["repos/o/r/rules/branches/main"] = ok(#"[[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"build"}]}}],[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"lint"}]}}]]"#)
        gh.answers["repos/o/r/branches/main/protection/required_status_checks"] =
            CommandResult(status: 1, out: #"{"message":"Must have admin rights to Repository.","status":"403"}"#, err: "gh: Must have admin rights to Repository. (HTTP 403)")
        #expect(requiredChecks(repo: "o/r", branch: "main", runner: gh) == .known(["build", "lint"]))
        gh.answers["repos/o/r/branches/main/protection/required_status_checks"] = notFound("Not Found")
        #expect(requiredChecks(repo: "o/r", branch: "main", runner: gh) == .known(["build", "lint"]))
        gh.answers["repos/o/r/rules/branches/main"] = ok(#"[{"type":"workflows","parameters":{"workflows":[{"path":".github/workflows/ci.yml","repository_id":1}]}}]"#)
        gh.answers["repos/o/r/branches/main/protection/required_status_checks"] = notFound("Branch not protected")
        #expect(requiredChecks(repo: "o/r", branch: "main", runner: gh) == .known([".github/workflows/ci.yml"]))
        gh.answers["repos/o/r/rules/branches/main"] = ok("[]")
        gh.answers["repos/o/r/branches/main/protection/required_status_checks"] =
            CommandResult(status: 1, out: #"{"message":"Not Found","documentation_url":"x Branch not protected"}"#, err: "")
        #expect(requiredChecks(repo: "o/r", branch: "main", runner: gh) == .unknown)
        gh.answers["repos/o/r/rules/branches/main"] = ok(#"{"message":"ok"}"#)
        #expect(requiredChecks(repo: "o/r", branch: "main", runner: gh) == .unknown)
        let g2 = Gh()
        _ = requiredChecks(repo: "o/r", branch: "fix?x#1", runner: g2)
        #expect(g2.asked == ["repos/o/r/rules/branches/fix%3Fx%231"])
    }

    @Test("a plan that can't require checks: no CI required, no required-check card, a note; also for new repos of a Free owner")
    func planLimited() throws {
        let d = try temp("plan")
        try repo(d, origin: "git@github.com:me/app.git")
        let gh = Gh()
        gh.answers["repos/me/app/rules/branches/main"] = ok("[[]]")
        gh.answers["repos/me/app/branches/main/protection/required_status_checks"] =
            CommandResult(status: 1, out: #"{"message":"Upgrade to GitHub Pro or make this repository public to enable this feature."}"#, err: "")
        let r = detectFolder(d, runner: gh)
        #expect(r.planLimited && r.requiredChecks == [])
        let s = draftSheet(name: "App", detected: [r], existing: ExistingProject(), owner: "me")
        #expect(!s.repos[0].requireCi && !s.repos[0].needsRequiredCheck && s.repos[0].planLimited)
        #expect(sheetNotes(s, detected: [r]) == ["\(d.lastPathComponent): GitHub's plan doesn't allow required checks on this private repo; CI runs but isn't enforced."])

        gh.answers["user"] = ok(#"{"login":"Me","plan":{"name":"free"}}"#)
        gh.answers["orgs/acme"] = ok(#"{"login":"acme","plan":{"name":"team"}}"#)
        #expect(ownerPlanLimited(owner: "me", runner: gh) == true)
        #expect(ownerPlanLimited(owner: "acme", runner: gh) == false)
        #expect(ownerPlanLimited(owner: "someone", runner: gh) == nil)
        let new = DetectedRepo(folder: "/d/new", isGit: true)
        let limited = draftSheet(name: "New", detected: [new], existing: ExistingProject(), owner: "me", ownerPlanLimited: true)
        #expect(!limited.repos[0].needsRequiredCheck && limited.repos[0].planLimited)
        #expect(draftSheet(name: "New", detected: [new], existing: ExistingProject(), owner: "me").repos[0].needsRequiredCheck)
    }

    @Test("what exists: only repos of this business; another business's repo in a picked folder is taken; T3 roots of child folders")
    func existingTaken() {
        let home = URL(fileURLWithPath: "/Users/me")
        let config = Data(#"""
        {"wip": {"fleet": 2},
         "repos": {"acme/web": {"localPath": "~/dev/acme/web", "t3Project": "t1", "business": "fleet"},
                   "me/cf": {"localPath": "~/Documents/dev/cherry-flow", "t3Project": "t9", "business": "fleet"}}}
        """#.utf8)
        let t3 = [(id: "t1", title: "Web", root: "/Users/me/dev/acme/web"), (id: "t9", title: "CF", root: "/Users/me/Documents/dev/cherry-flow")]
        let e = existingProject(name: "Cherry", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: config, added: [:], t3Projects: t3,
                                folders: ["/Users/me/dev/acme/"], home: home, ignoresCase: { _ in false })
        #expect(e.repos == [] && e.business == nil && e.takenRepos == ["acme/web": "fleet"])
        #expect(e.t3Projects == ["/Users/me/dev/acme/web": "t1"])
        var s = ProjectSheet(name: "Cherry", business: "cherry"); s.existing = e
        s.repos = [SheetRepo(folder: "/Users/me/dev/acme/web", github: "acme/web", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)]
        #expect(sheetProblems(s, otherBusinesses: ["fleet"], otherRepos: ["acme/web": "Fleet"]) == ["acme/web is already used by Fleet."])
        #expect(sheetProblems(s, otherBusinesses: ["fleet"], otherRepos: [:]) == ["acme/web is already used by fleet."])
        let d = draftSheet(name: "Cherry", detected: [DetectedRepo(folder: "/Users/me/dev/acme", children: [DetectedRepo(folder: "/Users/me/dev/acme/web", github: "acme/web", isGit: true)])],
                           existing: e, owner: "me")
        #expect(d.repos.first?.t3Project == "t1")

        let caseless = existingProject(name: "Cherry Flow", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: config, added: [:], t3Projects: t3,
                                       folders: ["~/Documents/dev/Cherry-Flow"], home: home, ignoresCase: { _ in true })
        #expect(caseless.t3Projects == ["/Users/me/Documents/dev/Cherry-Flow": "t9"] && caseless.takenRepos == ["me/cf": "fleet"])
        let sensitive = existingProject(name: "Cherry Flow", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: config, added: [:], t3Projects: t3,
                                        folders: ["~/Documents/dev/Cherry-Flow"], home: home, ignoresCase: { _ in false })
        #expect(sensitive.t3Projects.isEmpty && sensitive.takenRepos.isEmpty)
        let tilde = existingProject(name: "X", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: config, added: [:], t3Projects: t3,
                                    folders: ["~/Documents/dev/cherry-flow/"], home: home, ignoresCase: { _ in false })
        let dd = draftSheet(name: "X", detected: [DetectedRepo(folder: "/Users/me/Documents/dev/cherry-flow", isGit: true)], existing: tilde, owner: "me")
        #expect(dd.repos[0].t3Project == "t9")
    }

    @Test("what exists: a repo another project added in a picked folder is taken; real paths through symlinks")
    func existingAddedElsewhere() throws {
        var other = ProjectStep9()
        other.added = AddedProject(business: "garden", wip: 2, repos: ["acme/garden": AddedRepo(business: "garden", t3Project: "g", localPath: "/x/garden",
            baseBranch: "main", requireCi: false, builder: ResolvedPick(provider: "a", model: "m"), verifier: ResolvedPick(provider: "b", model: "n"))])
        let e = existingProject(name: "Shop", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: nil, added: ["Garden": other], t3Projects: [], folders: ["/x"])
        #expect(e.takenRepos == ["acme/garden": "garden"] && e.repos.isEmpty)
        let root = try temp("real"), target = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: target)
        let viaLink = existingProject(name: "Shop", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: nil, added: [:],
                                      t3Projects: [(id: "t", title: "T", root: target.path)], folders: [root.appendingPathComponent("link").path])
        #expect(viaLink.t3Projects == [root.appendingPathComponent("link").path: "t"])
    }

    @Test("the business is the project name (spaces collapsed, case ignored, or with a final s), unless it already exists")
    func businessIsName() {
        let one = [SheetRepo(folder: "/d/w", github: "a/w", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)]
        var s = ProjectSheet(name: "Cherry Flow", business: "cf"); s.repos = one
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == ["The business must be the project name: the dispatcher finds cards by [Cherry Flow]."])
        s.existing.business = "cf"
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == [])
        s.existing.business = nil; s.business = " Cherry   FLOW "
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == [])
        s.business = "cherry flow"; s.wip = 9
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == ["WIP must be 1 to 5."])
        s.wip = 2; s.business = "gardens"; s.name = "Gardens"
        #expect(sheetProblems(s, otherBusinesses: ["garden"], otherRepos: [:]) == ["Another project already uses the business \"gardens\"."])
        s.business = "cherry  flow"; s.name = "Cherry  Flow"
        #expect(sheetProblems(s, otherBusinesses: ["Cherry Flow"], otherRepos: [:]) == ["Another project already uses the business \"cherry  flow\"."])
        #expect(draftSheet(name: " Cherry  Flow ", detected: [], existing: ExistingProject(), owner: nil).business == "cherry flow")
    }
}
