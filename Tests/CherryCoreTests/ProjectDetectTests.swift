import Foundation
import Testing
@testable import CherryCore

// Step 10, part 1: Add project… detects what the picked folders say (real git in temp folders), asks GitHub for required checks
// (gh answered by the test), finds what already exists for the name, drafts the sheet and lists what blocks locking it.

/// Runs git for real; answers `gh api <path>` from `answers` (path → result) and records the paths asked.
private final class Gh: CommandRunner, @unchecked Sendable {
    var answers: [String: CommandResult] = [:]; var asked: [String] = []
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.prefix(2) == ["gh", "api"] {
            let path = args[2]; asked.append(path)
            return answers[path] ?? CommandResult(status: 1, out: "", err: "error connecting to api.github.com")
        }
        return ProcessRunner().run(args, in: dir)
    }
}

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

    @Test("https origin; no origin HEAD: the current branch; dirty from untracked or changed files")
    func httpsAndCurrentBranch() throws {
        let d = try temp("detect")
        try repo(d, branch: "develop", origin: "https://github.com/acme/web-shop.git")
        try write("{}\n", "package.json", in: d)
        try write("{}\n", "tsconfig.json", in: d)
        try write("lock\n", "pnpm-lock.yaml", in: d)
        let r = detectFolder(d, runner: Gh())
        #expect(r.github == "acme/web-shop")
        #expect(r.baseBranch == "develop")
        #expect(r.dirty)
        #expect(r.stack == ["TypeScript", "pnpm"])
        #expect(r.requiredChecks == nil)   // gh failed: not known
        #expect(!r.hasAgentsFile && !r.hasPrivacyCheck && r.ciFiles.isEmpty)
    }

    @Test("a non-GitHub origin is shown, not used; no commit yet still reads the branch; no remote asks gh nothing")
    func otherRemote() throws {
        let d = try temp("detect"), gh = Gh()
        git("init", "-q", "-b", "trunk", in: d)
        git("remote", "add", "origin", "git@gitlab.example.com:team/tool.git", in: d)
        let r = detectFolder(d, runner: gh)
        #expect(r.isGit && r.github == nil && r.otherRemote == "git@gitlab.example.com:team/tool.git")
        #expect(r.baseBranch == "trunk")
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
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == ["build", "lint", "test", "e2e"])
    }

    @Test("no rules and an unprotected branch: known none; required checks off, or protection not on the plan, is known none too")
    func checksNone() {
        let gh = Gh()
        gh.answers["repos/acme/app/rules/branches/main"] = ok("[]\n")
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = notFound("Branch not protected")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == [])
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = notFound("Required status checks not enabled")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == [])
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] =
            CommandResult(status: 1, out: "", err: "gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)\n")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == [])
    }

    @Test("classic protection alone counts")
    func checksProtectionOnly() {
        let gh = Gh()
        gh.answers["repos/acme/app/rules/branches/main"] = ok("[]")
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = ok(#"{"contexts":["ci"],"checks":[]}"#)
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == ["ci"])
    }

    @Test("gh failing otherwise (offline, not signed in, no access, garbage) is not known")
    func checksUnknown() {
        let gh = Gh()
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == nil)
        gh.answers["repos/acme/app/rules/branches/main"] = notFound("Not Found")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == nil)
        gh.answers["repos/acme/app/rules/branches/main"] = ok("[]")
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = CommandResult(status: 1, out: "", err: "gh auth login required\n")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == nil)
        gh.answers["repos/acme/app/branches/main/protection/required_status_checks"] = ok("<html>")
        #expect(requiredChecks(repo: "acme/app", branch: "main", runner: gh) == nil)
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
        #expect(e.t3Projects == ["~/dev/shop": "t1"])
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
            SheetRepo(folder: "/d/shop/web", github: "acme/web", createRemote: false, baseBranch: "trunk", requireCi: true, needsRequiredCheck: false, t3Project: "t1"),
            SheetRepo(folder: "/d/shop/My Api", github: "acme/my-api", createRemote: true, baseBranch: "main", requireCi: false, needsRequiredCheck: true, t3Project: "t1"),
            SheetRepo(folder: "/d/tool", github: "acme/tool", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: true, t3Project: "t2"),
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
        #expect(sheetProblems(sheet([r("acme/web")], name: "  "), otherBusinesses: [], otherRepos: [:]) == ["Give it a name."])
        #expect(sheetProblems(sheet([r("acme/web")], name: "[Shop]"), otherBusinesses: [], otherRepos: [:]) == ["A project name can't hold [ or ]."])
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

    @Test("a repo to create needs a valid GitHub owner/name", arguments: ["web", "acme/my web", "acme/café", "-acme/web", "acme/..", "acme/web/x", "/web"])
    func badName(_ name: String) {
        #expect(sheetProblems(sheet([r(name, folder: "/d/web", create: true)]), otherBusinesses: [], otherRepos: [:])
                == ["\"\(name)\" is not a GitHub repo name: use owner/name with letters, digits, - . or _."])
    }

    @Test("WIP below 1")
    func wip() {
        var s = sheet([r("acme/web")]); s.wip = 0
        #expect(sheetProblems(s, otherBusinesses: [], otherRepos: [:]) == ["WIP must be at least 1."])
    }

    @Test("a dirty working tree blocks only when setup will push it")
    func dirty() {
        let det = [DetectedRepo(folder: "/d/new", isGit: true, dirty: true)]
        #expect(sheetProblems(sheet([r("acme/new", create: true)]), otherBusinesses: [], otherRepos: [:], detected: det)
                == ["new has uncommitted changes and setup pushes it to GitHub: commit or stash first."])
        let kids = [DetectedRepo(folder: "/d", children: det)]
        #expect(sheetProblems(sheet([r("acme/new", create: true)]), otherBusinesses: [], otherRepos: [:], detected: kids).count == 1)
        #expect(sheetProblems(sheet([r("acme/new")]), otherBusinesses: [], otherRepos: [:], detected: det) == [])
    }
}
