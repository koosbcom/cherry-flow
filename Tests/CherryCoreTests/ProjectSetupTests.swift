import Foundation
import Testing
@testable import CherryCore

// Step 10, part 2: the setup checklist of Add project… Every command is answered by the test; nothing reaches GitHub or T3.

/// Answers each command by the first rule whose prefix matches; records every command and where it ran.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    init(_ rules: [([String], CommandResult)]) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 0, out: "", err: "")
    }
    func ran(_ prefix: [String]) -> Bool { commands.contains { $0.starts(with: prefix) } }
}
private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String, out: String = "") -> CommandResult { CommandResult(status: 1, out: out, err: err) }

private func repo(_ folder: String, _ github: String, create: Bool = false) -> SheetRepo {
    SheetRepo(folder: folder, github: github, createRemote: create, baseBranch: "main", requireCi: false, needsRequiredCheck: true)
}

@Suite struct ProjectSetupTests {
    @Test func planOrderForANewProject() {
        var sheet = ProjectSheet(name: "Garden", business: "garden")
        sheet.repos = [repo("/w/garden-app", "acme/garden-app", create: true), repo("/w/garden-api", "acme/garden-api")]
        let kinds = setupPlan(sheet).map(\.kind)
        #expect(kinds == [.settings, .vault, .createRemote(repo: "acme/garden-app"), .push(repo: "acme/garden-app"),
                          .workspace, .dispatcher, .onboardingCards, .starterNote])
    }

    @Test("S5 a new project prepares its local workspace without running T3")
    func newProjectUsesLocalWorkspace() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let support = home.appendingPathComponent("Library/Application Support/Cherry Flow")
        let runner = FakeRunner([(["gh", "repo", "view"], ok("PRIVATE")),
                                 (["git", "remote", "get-url"], ok("https://github.com/acme/garden.git"))])
        var sheet = ProjectSheet(name: "Garden Tools", business: "garden tools")
        sheet.repos = [repo(home.path, "acme/garden", create: true)]
        let kinds = setupPlan(sheet).map(\.kind)
        for kind in kinds {
            switch kind {
            case .createRemote(let repo): _ = try createPrivateRepo(repo, runner: runner, createdByUs: true)
            case .push(let repo): _ = try pushBase(folder: home.path, repo: repo, branch: "main", hasPrivacyCheck: false, runner: runner)
            case .workspace: _ = try createProjectWorkspace(sheet.name, support: support)
            case .t3Project, .t3Workspace: Issue.record("Unexpected T3 step")
            default: break
            }
        }
        #expect(runner.ran(["git", "push"]))
        #expect(!runner.commands.flatMap { $0 }.contains { $0 == "node" || $0.contains("t3ctl") })
        let directory = support.appendingPathComponent("workspaces/Garden Tools")
        #expect(try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        _ = try createProjectWorkspace(sheet.name, support: support)
    }

    @Test func aSavedChecklistReplacesT3StepsAndKeepsProgress() throws {
        let saved: [SetupStep] = [
            SetupStep(kind: .settings, state: .done("Saved")),
            SetupStep(kind: .t3Workspace, state: .failed("T3 unavailable")),
            SetupStep(kind: .t3Project(folder: "/w/garden")),
            SetupStep(kind: .dispatcher, state: .running)
        ]
        let decoded = try JSONDecoder().decode([SetupStep].self, from: JSONEncoder().encode(saved))
        #expect(resumedSetupSteps(decoded) == [saved[0], SetupStep(kind: .workspace), SetupStep(kind: .dispatcher)])
    }

    @Test func legacyOverridesRoundTripAndNewReposOmitT3() throws {
        let data = Data(#"""
        {
          "version": 1, "wip": {"garden": 3}, "graphify": {"garden": false},
          "vaults": {}, "repos": {}, "businessModels": {}, "fallback": {}, "reviewerFixes": false,
          "added": {
            "businesses": {"garden": 3},
            "repos": {"acme/old": {
              "business": "garden", "t3Project": "legacy-id", "localPath": "/w/old",
              "baseBranch": "develop", "level": "C", "autoMerge": false, "converge": true,
              "requireCi": true, "authority": "technical", "repoRules": "Run the tests",
              "builder": {"provider": "codex", "model": "sample-model"},
              "verifier": {"provider": "claudeAgent", "model": "sample-reviewer"}
            }}
          }
        }
        """#.utf8)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let legacy = try decoder.decode(DispatcherOverrides.self, from: data)
        let prior = try #require(legacy.added?.repos["acme/old"])
        #expect(prior.t3Project == "legacy-id")
        let roundTrip = try encoder.encode(legacy)
        let originalJSON = try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
        let rewrittenJSON = try #require(JSONSerialization.jsonObject(with: roundTrip) as? NSDictionary)
        #expect(originalJSON == rewrittenJSON)

        var sheet = ProjectSheet(name: "Garden", business: "garden")
        sheet.wip = 3
        sheet.repos = [repo("/w/old", "acme/old"), repo("", "acme/new")]
        let picks = ["acme/old": ["builder": ModelPick(provider: "codex", model: "sample-model"),
                                 "verifier": ModelPick(provider: "claudeAgent", model: "sample-reviewer")]]
        let registration = addedProject(from: sheet, settings: AppSettings(), configPicks: picks)
        var project = ProjectStep9()
        project.added = mergedAdded(registration, into: AddedProject(business: "garden", wip: 3, repos: ["acme/old": prior]))
        let overrides = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": project], vaultFolders: [:]) { _ in nil }
        let json = try #require(JSONSerialization.jsonObject(with: encoder.encode(overrides)) as? [String: Any])
        let repos = try #require((json["added"] as? [String: Any])?["repos"] as? [String: [String: Any]])
        #expect(repos["acme/old"]?["t3Project"] as? String == "legacy-id")
        let added = try #require(repos["acme/new"])
        #expect(!added.keys.contains("t3Project"))
        #expect(added["baseBranch"] as? String == "main")
    }

    @Test func gitHubStepsAskFirstAndTheRestWait() {
        var sheet = ProjectSheet(name: "Garden", business: "garden")
        sheet.repos = [repo("/w/garden-app", "acme/garden-app", create: true)]
        for step in setupPlan(sheet) {
            switch step.kind {
            case .createRemote, .push: #expect(step.state == .needsApproval)
            default: #expect(step.state == .waiting)
            }
        }
    }

    @Test func whatAlreadyExistsIsSkippedWithAReason() {
        var sheet = ProjectSheet(name: "Garden", business: "garden")
        sheet.repos = [repo("/w/garden-app", "acme/garden-app"), repo("/w/garden-api", "acme/garden-api")]
        sheet.existing.vaultFolder = "/v/Garden"; sheet.existing.vaultRepo = "acme/garden-vault"
        sheet.existing.business = "garden"; sheet.existing.repos = ["acme/garden-app", "acme/garden-api"]
        let plan = setupPlan(sheet)
        func state(_ k: SetupStepKind) -> SetupStepState? { plan.first { $0.kind == k }?.state }
        guard case .skipped(let vault)? = state(.vault) else { Issue.record("vault not skipped"); return }
        #expect(vault.contains("already"))
        guard case .skipped(let d)? = state(.dispatcher) else { Issue.record("dispatcher not skipped"); return }
        #expect(d.contains("garden"))
        #expect(state(.settings) == .waiting && state(.onboardingCards) == .waiting && state(.starterNote) == .waiting)
        #expect(!plan.contains { if case .createRemote = $0.kind { true } else { false } })
    }

    @Test func aVaultWithoutItsRepoStillRuns() {
        var sheet = ProjectSheet(name: "Garden", business: "garden")
        sheet.repos = [repo("/w/g", "acme/g")]
        sheet.existing.vaultFolder = "/v/Garden"
        #expect(setupPlan(sheet).first { $0.kind == .vault }?.state == .waiting)
    }

    @Test func oneWorkspaceStepPerProject() {
        var sheet = ProjectSheet(name: "Garden", business: "garden")
        sheet.repos = [repo("/w/g", "acme/a"), repo("/w/g", "acme/b")]
        #expect(setupPlan(sheet).filter { $0.kind == .workspace }.count == 1)
    }
}

@Suite struct ProjectSetupRunnerTests {
    @Test func createsThePrivateRepoAndChecksIt() throws {
        let r = FakeRunner([(["gh", "repo", "view"], fail("Could not resolve to a Repository")),
                            (["gh", "repo", "create"], ok("https://github.com/acme/garden-app"))])
        // After the create, the view answers PRIVATE.
        var created = false
        final class Box: CommandRunner, @unchecked Sendable {
            let inner: FakeRunner; var created: () -> Bool; var mark: () -> Void
            init(_ i: FakeRunner, created: @escaping () -> Bool, mark: @escaping () -> Void) { inner = i; self.created = created; self.mark = mark }
            func run(_ args: [String], in dir: URL) -> CommandResult {
                if args.starts(with: ["gh", "repo", "create"]) { mark() }
                if args.starts(with: ["gh", "repo", "view"]), created() { inner.commands.append(args); return ok("PRIVATE\n") }
                return inner.run(args, in: dir)
            }
        }
        let box = Box(r, created: { created }, mark: { created = true })
        let line = try createPrivateRepo("acme/garden-app", runner: box)
        #expect(line.contains("acme/garden-app") && line.lowercased().contains("private"))
        #expect(r.commands.contains(["gh", "repo", "create", "acme/garden-app", "--private"]))
    }

    @Test func refusesARepoGitHubSaysIsPublic() {
        let r = FakeRunner([(["gh", "repo", "view", "acme/garden-app", "--json", "visibility"], ok("PUBLIC\n"))])
        #expect(throws: SetupFailure.self) { try createPrivateRepo("acme/garden-app", runner: r) }
        do { _ = try createPrivateRepo("acme/garden-app", runner: r) } catch { #expect("\(error)".contains("public")) }
        #expect(!r.ran(["git", "push"]))
    }

    @Test func refusesWhenTheCreatedRepoComesBackPublic() {
        var created = false
        final class R: CommandRunner, @unchecked Sendable {
            var created: () -> Bool; var mark: () -> Void; var commands: [[String]] = []
            init(created: @escaping () -> Bool, mark: @escaping () -> Void) { self.created = created; self.mark = mark }
            func run(_ args: [String], in dir: URL) -> CommandResult {
                commands.append(args)
                if args.starts(with: ["gh", "repo", "create"]) { mark(); return ok() }
                if args.starts(with: ["gh", "repo", "view"]) { return created() ? ok("PUBLIC") : fail("not found") }
                return ok()
            }
        }
        let r = R(created: { created }, mark: { created = true })
        #expect(throws: SetupFailure.self) { try createPrivateRepo("acme/garden-app", runner: r) }
    }

    @Test func pushesTheBaseBranchWithoutForce() throws {
        let r = FakeRunner([(["gh", "repo", "view"], ok("PRIVATE\n")), (["git", "remote", "get-url"], fail("No such remote 'origin'"))])
        let line = try pushBase(folder: "/w/garden-app", repo: "acme/garden-app", branch: "main", hasPrivacyCheck: false, runner: r)
        #expect(line.contains("main") && line.contains("acme/garden-app"))
        #expect(r.ran(["git", "remote", "add", "origin"]))
        #expect(r.commands.contains(["git", "push", "-u", "origin", "refs/heads/main:refs/heads/main"]))
        #expect(!r.commands.joined().contains { $0.contains("force") || $0 == "-f" || $0.hasPrefix("+") })
        #expect(!r.ran(["bash"]))
    }

    @Test func keepsAnExistingOrigin() throws {
        let r = FakeRunner([(["gh", "repo", "view"], ok("PRIVATE\n")), (["git", "remote", "get-url"], ok("git@github.com:acme/garden-app.git\n"))])
        _ = try pushBase(folder: "/w/garden-app", repo: "acme/garden-app", branch: "main", hasPrivacyCheck: false, runner: r)
        #expect(!r.ran(["git", "remote", "add"]))
        #expect(r.ran(["git", "push"]))
    }

    @Test func aFailingPrivacyCheckStopsThePush() {
        let r = FakeRunner([(["bash", "scripts/check-private.sh"], fail("", out: "notes.md:3:SomeWord\nPrivate data found\n")),
                            (["gh", "repo", "view"], ok("PRIVATE\n")), (["git", "symbolic-ref"], ok("main\n"))])
        do {
            _ = try pushBase(folder: "/w/garden-app", repo: "acme/garden-app", branch: "main", hasPrivacyCheck: true, runner: r)
            Issue.record("pushed past a failing privacy check")
        } catch { #expect("\(error)".contains("Private data found")) }
        #expect(!r.ran(["git", "push"]) && !r.ran(["git", "remote", "add"]))
    }

    @Test func aPassingPrivacyCheckRunsFirst() throws {
        let r = FakeRunner([(["gh", "repo", "view"], ok("PRIVATE\n")), (["git", "remote", "get-url"], ok("https://github.com/acme/garden-app\n")),
                            (["git", "symbolic-ref"], ok("main\n"))])
        _ = try pushBase(folder: "/w/garden-app", repo: "acme/garden-app", branch: "main", hasPrivacyCheck: true, runner: r)
        let check = r.commands.firstIndex { $0.starts(with: ["bash", "scripts/check-private.sh"]) }, push = r.commands.firstIndex { $0.starts(with: ["git", "push"]) }
        #expect(check != nil && push != nil && check! < push!)
    }

    @Test func neverPushesToARepoThatIsNotPrivate() {
        let r = FakeRunner([(["gh", "repo", "view"], ok("INTERNAL\n"))])
        #expect(throws: SetupFailure.self) { try pushBase(folder: "/w/a", repo: "acme/a", branch: "main", hasPrivacyCheck: false, runner: r) }
        #expect(!r.ran(["git", "push"]))
    }

    @Test func aFailedPushSaysWhy() {
        let r = FakeRunner([(["gh", "repo", "view"], ok("PRIVATE")), (["git", "remote", "get-url"], ok("git@github.com:acme/a.git")), (["git", "push"], fail("! [rejected] main -> main (fetch first)"))])
        do { _ = try pushBase(folder: "/w/a", repo: "acme/a", branch: "main", hasPrivacyCheck: false, runner: r); Issue.record("no error") }
        catch { #expect("\(error)".contains("rejected")) }
    }

}

@Suite struct AddedProjectTests {
    private func sheet() -> ProjectSheet {
        var s = ProjectSheet(name: "Garden", business: "garden")
        s.wip = 3
        var a = repo("/w/garden-app", "acme/garden-app"); a.requireCi = true; a.repoRules = "Stay out of infra/."; a.verifierRules = ""
        s.repos = [a]
        return s
    }
    private let config: [String: [String: ModelPick]] = [
        "acme/one": ["builder": ModelPick(provider: "codex", model: "gpt-x"), "verifier": ModelPick(provider: "claudeAgent", model: "opus")],
        "acme/two": ["builder": ModelPick(provider: "codex", model: "gpt-x"), "verifier": ModelPick(provider: "claudeAgent", model: "opus"),
                     "decider": ModelPick(provider: "claudeAgent", model: "sonnet")],
        "acme/three": ["builder": ModelPick(provider: "claudeAgent", model: "opus"), "verifier": ModelPick(provider: "codex", model: "gpt-x")],
    ]

    @Test func picksTheMostCommonConfigPicksWhenSettingsHasNone() {
        let p = addedProject(from: sheet(), settings: AppSettings(), configPicks: config)
        #expect(p.business == "garden" && p.wip == 3 && p.building)
        let r = p.repos["acme/garden-app"]
        #expect(r?.builder == ResolvedPick(provider: "codex", model: "gpt-x"))
        #expect(r?.verifier == ResolvedPick(provider: "claudeAgent", model: "claude-opus-5-5"))
        #expect(r?.decider == ResolvedPick(provider: "claudeAgent", model: "claude-sonnet-5-5"))
        #expect(r?.authority == "technical" && r?.level == "C" && r?.autoMerge == false && r?.converge == true)
        #expect(r?.requireCi == true && r?.t3Project == nil && r?.localPath == "/w/garden-app" && r?.baseBranch == "main")
        #expect(r?.repoRules == "Stay out of infra/." && r?.verifierRules == nil)
    }

    @Test func settingsGlobalPicksWin() {
        var s = AppSettings()
        s.models[.builder] = ModelPick(provider: "claudeAgent", model: "fable", effort: .high)
        s.models[.verifier] = ModelPick(provider: "codex", model: "gpt-y")
        let r = addedProject(from: sheet(), settings: s, configPicks: config).repos["acme/garden-app"]
        #expect(r?.builder == ResolvedPick(provider: "claudeAgent", model: "claude-fable-5-2", effort: "high"))
        #expect(r?.verifier == ResolvedPick(provider: "codex", model: "gpt-y"))
        #expect(r?.decider == ResolvedPick(provider: "claudeAgent", model: "claude-sonnet-5-5")) // not set in Settings: config.json's most common
    }

    @Test func noPickAnywhereIsAProblem() {
        #expect(!addedPicksProblems(settings: AppSettings(), configPicks: [:]).isEmpty)
        #expect(addedPicksProblems(settings: AppSettings(), configPicks: config).isEmpty)
        var same = AppSettings(); same.models[.builder] = ModelPick(provider: "claudeAgent", model: "opus"); same.models[.verifier] = ModelPick(provider: "claudeAgent", model: "sonnet")
        #expect(addedPicksProblems(settings: same, configPicks: config).contains { $0.contains("own code") })
    }
}

@Suite struct AddedOverridesTests {
    private func added(_ business: String, _ repos: [String], building: Bool = true) -> ProjectStep9 {
        var s = ProjectStep9()
        var p = AddedProject(business: business, wip: 2, repos: Dictionary(uniqueKeysWithValues: repos.map {
            ($0, AddedRepo(business: business, t3Project: "t3-\($0)", localPath: "/w/\($0)", baseBranch: "main", requireCi: false,
                           builder: ResolvedPick(provider: "codex", model: "gpt-x"), verifier: ResolvedPick(provider: "claudeAgent", model: "claude-opus-5-5")))
        }))
        p.building = building
        s.added = p
        return s
    }

    @Test func addedBusinessesAndReposGoToTheFile() {
        let o = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": added("garden", ["acme/garden-app"])], vaultFolders: [:]) { _ in nil }
        #expect(o.added?.businesses == ["garden": 2])
        #expect(o.added?.repos["acme/garden-app"]?.t3Project == "t3-acme/garden-app")
    }

    @Test func configJSONWinsOnAClash() {
        let projects = ["Garden": added("garden", ["acme/garden-app", "acme/shared"]), "Store": added("stores", ["acme/store-app"])]
        let o = dispatcherOverrides(settings: AppSettings(), projects: projects, vaultFolders: [:], configBusinesses: ["store"], configRepos: ["acme/shared"]) { _ in nil }
        #expect(o.added?.businesses == ["garden": 2])            // "stores" is config.json's "store" with a final s: dropped, as the kit does
        #expect(Set(o.added?.repos.keys.map { $0 } ?? []) == ["acme/garden-app"]) // and so are the dropped business's repos
    }

    @Test func notBuildingIsLeftOut() {
        let o = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": added("garden", ["acme/garden-app"], building: false)], vaultFolders: [:]) { _ in nil }
        #expect(o.added == nil)
    }

    @Test func emptyIsLeftOut() throws {
        let o = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": ProjectStep9()], vaultFolders: [:]) { _ in nil }
        #expect(o.added == nil)
        let text = String(decoding: try JSONEncoder().encode(o), as: UTF8.self)
        #expect(!text.contains("added"))
        let allClash = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": added("garden", ["acme/a"])], vaultFolders: [:],
                                           configBusinesses: ["garden"], configRepos: ["acme/a"]) { _ in nil }
        #expect(allClash.added == nil)
    }

    @Test func anAddedBusinessGetsItsVault() {
        let o = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": added("garden", ["acme/garden-app"])], vaultFolders: ["Garden": "/v/Garden"]) { _ in nil }
        #expect(o.vaults["garden"] == "/v/Garden")
    }

    @Test func helperSetupServesAddedRepos() throws {
        let config = json(#"{"t3ctl": "/d/t3ctl.mjs", "repos": {"acme/shop": {"t3Project": "p-shop", "localPath": "/w/shop"}}}"#)
        let projects = ["Garden": added("garden", ["acme/garden-app", "acme/shop"]), "Old": added("old", ["acme/old"], building: false)]
        let setup = try #require(loadHelperSetup(config, added: addedRepos(projects)))
        #expect(setup.repos["acme/garden-app"] == HelperSetup.Repo(folder: "/w/acme/garden-app"))
        #expect(setup.repos["acme/shop"] == HelperSetup.Repo(folder: "/w/shop")) // config.json wins
        #expect(setup.repos["acme/old"] == nil)
        #expect(loadHelperSetup(config, added: [:]) == loadHelperSetup(config))
    }

    @Test func starterNoteIsWrittenOnce() throws {
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent("starter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let e = starterNoteEvent(project: "Garden", text: "# Project Overview\n\nFirst.\n", at: noon)
        _ = try applyVaultEvent(e, vault: vault, fs: LocalVaultFiles(), on: noon)
        let file = vault.appendingPathComponent("Project Overview.md")
        #expect(try String(contentsOf: file, encoding: .utf8).contains("First."))
        try "# Project Overview\n\nHis own words.\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try applyVaultEvent(starterNoteEvent(project: "Garden", text: "# Project Overview\n\nSecond.\n", at: noon), vault: vault, fs: LocalVaultFiles(), on: noon)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("His own words."))
    }
}

// Review fixes: outward actions go only where he approved, and only what was checked.
@Suite struct ProjectSetupReviewTests {
    private func pushRunner(origin: String?, head: String = "main") -> FakeRunner {
        FakeRunner([(["gh", "repo", "view"], ok("PRIVATE\n")),
                    (["git", "remote", "get-url"], origin.map { ok($0 + "\n") } ?? fail("No such remote")),
                    (["git", "symbolic-ref"], ok(head + "\n")),
                    (["git", "check-ref-format"], ok())])
    }

    @Test func anOriginElsewhereIsRefused() {
        for url in ["/tmp/elsewhere.git", "https://github.com/acme/other.git", "git@gitlab.com:acme/garden-app.git", "https://github.com/acme/garden-app-old"] {
            let r = pushRunner(origin: url)
            #expect(throws: SetupFailure.self) { try pushBase(folder: "/w/g", repo: "acme/garden-app", branch: "main", hasPrivacyCheck: false, runner: r) }
            #expect(!r.ran(["git", "push"]))
        }
    }

    @Test func theApprovedOriginInAnySpellingIsKept() throws {
        for url in ["https://github.com/acme/garden-app", "https://github.com/Acme/Garden-App.git", "git@github.com:acme/garden-app.git",
                    "ssh://git@github.com/acme/garden-app.git", "https://github.com/acme/garden-app/"] {
            let r = pushRunner(origin: url)
            _ = try pushBase(folder: "/w/g", repo: "acme/garden-app", branch: "main", hasPrivacyCheck: false, runner: r)
            #expect(r.ran(["git", "push"]) && !r.ran(["git", "remote", "add"]))
        }
    }

    @Test func badBranchNamesAreRefused() {
        for b in ["+main", "main:other", "", "refs/heads/x:refs/heads/y"] {
            let r = pushRunner(origin: nil)
            #expect(throws: SetupFailure.self) { try pushBase(folder: "/w/g", repo: "acme/a", branch: b, hasPrivacyCheck: false, runner: r) }
            #expect(!r.ran(["git", "push"]))
        }
        let r = FakeRunner([(["gh", "repo", "view"], ok("PRIVATE")), (["git", "check-ref-format"], fail("fatal: 'a..b' is not a valid branch name"))])
        #expect(throws: SetupFailure.self) { try pushBase(folder: "/w/g", repo: "acme/a", branch: "a..b", hasPrivacyCheck: false, runner: r) }
        #expect(!r.ran(["git", "push"]))
    }

    @Test func thePrivacyCheckMustReadTheBranchPushed() {
        let r = pushRunner(origin: "https://github.com/acme/a", head: "clean")
        do { _ = try pushBase(folder: "/w/g", repo: "acme/a", branch: "main", hasPrivacyCheck: true, runner: r); Issue.record("pushed") }
        catch { #expect("\(error)".contains("main")) }
        #expect(!r.ran(["git", "push"]) && !r.ran(["bash"]))
    }

    @Test func anExistingRepoCountsOnlyWhenOursOrEmpty() throws {
        func gh(_ isEmpty: Bool, owner: String) -> FakeRunner {
            FakeRunner([(["gh", "repo", "view", "acme/garden", "--json", "visibility"], ok("PRIVATE\n")),
                        (["gh", "repo", "view", "acme/garden", "--json", "isEmpty,owner"], ok(#"{"isEmpty":\#(isEmpty),"owner":{"login":"\#(owner)"}}"#))])
        }
        #expect(throws: SetupFailure.self) { try createPrivateRepo("acme/garden", runner: gh(false, owner: "acme")) }
        #expect(throws: SetupFailure.self) { try createPrivateRepo("acme/garden", runner: gh(true, owner: "someone-else")) }
        #expect(try createPrivateRepo("acme/garden", runner: gh(true, owner: "Acme")).contains("acme/garden"))
        #expect(try createPrivateRepo("acme/garden", runner: gh(false, owner: "acme"), createdByUs: true).contains("acme/garden"))
    }

    @Test func aNotePathCannotLeaveTheVault() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("noteesc-\(UUID().uuidString)"), vault = root.appendingPathComponent("Garden")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        for path in ["../outside.md", "/tmp/abs-\(UUID().uuidString).md", "a/../../outside2.md"] {
            let e = VaultEvent(id: path, project: "Garden", message: "m", changes: [.note(path: path, text: "x\n")], at: noon)
            #expect(throws: (any Error).self) { try applyVaultEvent(e, vault: vault, fs: LocalVaultFiles(), on: noon) }
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("outside.md").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("outside2.md").path))
    }
}

@Suite struct AddedKitRulesTests {
    private func repoEntry(_ b: String, t3: String = "t3-x", path: String = "/Users/s/x", builder: String = "codex") -> AddedRepo {
        AddedRepo(business: b, t3Project: t3, localPath: path, baseBranch: "main", requireCi: false,
                  builder: ResolvedPick(provider: builder, model: "m"), verifier: ResolvedPick(provider: "claudeAgent", model: "claude-opus-5-5"))
    }
    private func proj(_ b: String, wip: Int = 2, _ repos: [String: AddedRepo]) -> ProjectStep9 {
        var s = ProjectStep9(); s.added = AddedProject(business: b, wip: wip, repos: repos); return s
    }
    private func section(_ projects: [String: ProjectStep9]) -> AddedSection? {
        dispatcherOverrides(settings: AppSettings(), projects: projects, vaultFolders: [:], configBusinesses: ["shop", "Cherry Flows"],
                            configRepos: ["sergio/shop"], configTaken: ["p-shop", "/Users/s/Code/shop"]) { _ in nil }.added
    }

    @Test("a cards-at-once setting above 5 reaches the dispatcher as 5 for an added business, unchanged for config.json's own")
    func wipSettingStaysInTheKitsRange() {
        func overrides(_ config: Set<String>) -> DispatcherOverrides {
            var garden = proj("garden", ["sergio/garden-app": repoEntry("garden")]); garden.wip = 8
            return dispatcherOverrides(settings: AppSettings(), projects: ["Garden": garden], vaultFolders: [:],
                                       configBusinesses: config) { config.contains($0.lowercased()) ? $0.lowercased() : nil }
        }
        #expect(overrides([]).wip == ["garden": 5])
        #expect(overrides(["garden"]).wip == ["garden": 8])
    }

    @Test("Settings offers 1 to 5 cards at once for an added business, up to 20 for the rest")
    func wipRangeInSettings() {
        var added = AddedProject(business: "Garden", wip: 2, repos: [:])
        #expect(wipRange(added: added, configBusinesses: ["tools"]) == 1...5)
        #expect(wipRange(added: added, configBusinesses: ["garden"]) == 1...20)
        #expect(wipRange(added: nil, configBusinesses: []) == 1...20)
        added.building = false
        #expect(wipRange(added: added, configBusinesses: []) == 1...20)
    }

    @Test func wipOutsideOneToFiveDropsTheBusinessAndItsRepos() {
        #expect(section(["Garden": proj("garden", wip: 7, ["sergio/garden-app": repoEntry("garden")])]) == nil)
    }

    @Test func aT3ProjectOrPathConfigUsesIsDropped() {
        #expect(section(["Garden": proj("garden", ["sergio/a": repoEntry("garden", t3: "p-shop")])])?.repos.isEmpty ?? true)
        #expect(section(["Garden": proj("garden", ["sergio/a": repoEntry("garden", path: "/Users/s/Code/shop")])])?.repos.isEmpty ?? true)
    }

    @Test func businessNamesAreNormalisedAndKinIsDropped() {
        let s = section(["Garden Tools": proj("  Garden   Tools ", ["sergio/gt": repoEntry("  Garden   Tools ")])])
        #expect(s?.businesses == ["garden tools": 2])
        #expect(s?.repos["sergio/gt"]?.business == "garden tools")
        // Two projects with one name: neither is added (as the kit does).
        #expect(section(["A": proj("garden tools", ["sergio/a": repoEntry("garden tools", t3: "1", path: "/a")]),
                         "B": proj("Garden  tools", ["sergio/b": repoEntry("Garden  tools", t3: "2", path: "/b")])]) == nil)
        // Kin of config.json's ("cherry flows") or an earlier added one: dropped, with its repos.
        #expect(section(["Cherry": proj("cherry flow", ["sergio/c": repoEntry("cherry flow")])]) == nil)
        #expect(section(["A": proj("garden", ["sergio/a": repoEntry("garden", t3: "1", path: "/a")]),
                         "B": proj("gardens", ["sergio/b": repoEntry("gardens", t3: "2", path: "/b")])]).map { Set($0.repos.keys) } == ["sergio/a"])
        #expect(section(["G": proj("garden]", ["sergio/g": repoEntry("garden]")])]) == nil)
    }

    @Test func aRepoOfConfigsOwnBusinessStays() {
        let s = section(["Shop": proj("Shop", ["sergio/shop-new": repoEntry("Shop")])])
        #expect(s?.businesses.isEmpty == true && s?.repos["sergio/shop-new"] != nil)
    }

    @Test func repoNamesClashWithConfigWhateverTheCase() {
        #expect(section(["Garden": proj("garden", ["Sergio/Shop": repoEntry("garden")])])?.repos.isEmpty ?? true)
        #expect(section(["Garden": proj("garden", ["not a repo": repoEntry("garden")])])?.repos.isEmpty ?? true)
        #expect(section(["Garden": proj("garden", ["sergio/x": repoEntry("garden", builder: "claudeAgent")])])?.repos.isEmpty ?? true)
    }

    @Test func problemsSayWhyBeforeLock() {
        let mine = AddedProject(business: "gardens", wip: 9, repos: ["Sergio/Shop": repoEntry("gardens", t3: "p-shop")])
        let others = ["Old": proj("garden", ["sergio/o": repoEntry("garden", t3: "9", path: "/o")])]
        let problems = addedProblems(mine, project: "Garden", projects: others, configBusinesses: ["shop"], configRepos: ["sergio/shop"], configTaken: ["p-shop"])
        #expect(problems.contains { $0.contains("WIP") })
        #expect(problems.contains { $0.contains("garden") && $0.contains("final s") })
        #expect(problems.contains { $0.contains("Sergio/Shop") })
        #expect(problems.contains { $0.contains("p-shop") })
        let fine = AddedProject(business: "Garden", wip: 2, repos: ["sergio/garden": repoEntry("garden")])
        #expect(addedProblems(fine, project: "Garden", projects: [:], configBusinesses: ["shop"], configRepos: ["sergio/shop"], configTaken: []).isEmpty)
    }

    @Test func servedReposAreOnlyThoseTheKitTakes() {
        let projects = ["Garden": proj("garden", wip: 7, ["sergio/g": repoEntry("garden", path: "relative")]), "Tools": proj("tools", ["sergio/t": repoEntry("tools", t3: "t", path: "/t")])]
        #expect(Set(acceptedAddedRepos(projects, configBusinesses: [], configRepos: [], configTaken: []).keys) == ["sergio/t"])
    }
}

// Joins review: upgrade in place, Stop building, kit placeholders, history before the first push.
@Suite struct ProjectJoinsTests {
    private func settings() -> AppSettings {
        var s = AppSettings()
        s.models[.builder] = ModelPick(provider: "claudeAgent", model: "opus")
        s.models[.verifier] = ModelPick(provider: "codex", model: "gpt-x")
        return s
    }
    private func sheetWith(_ repos: [(String, String)]) -> ProjectSheet {
        var s = ProjectSheet(name: "Glass Orchard", business: "glass orchard")
        s.repos = repos.map { SheetRepo(folder: $0.0, github: $0.1, createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false) }
        return s
    }

    @Test func aSecondAddKeepsTheEarlierRepos() {
        let first = addedProject(from: sheetWith([("/Users/s/a", "example-org/a")]), settings: settings(), configPicks: [:])
        let second = addedProject(from: sheetWith([("/Users/s/b", "example-org/b")]), settings: settings(), configPicks: [:])
        let merged = mergedAdded(second, into: first)
        #expect(Set(merged.repos.keys) == ["example-org/a", "example-org/b"])
        #expect(merged.repos["example-org/b"]?.t3Project == nil && merged.building)
        var stopped = first; stopped.building = false
        #expect(Set(mergedAdded(second, into: stopped).repos.keys) == ["example-org/b"]) // after Stop building, registered afresh
    }

    @Test func afterStopBuildingTheProjectCanBeRegisteredAgain() {
        var s9 = ProjectStep9(); s9.business = "glass orchard"
        s9.added = addedProject(from: sheetWith([("/Users/s/a", "example-org/a")]), settings: settings(), configPicks: [:])
        s9.added?.building = false
        let e = existingProject(name: "Glass Orchard", cards: 2, vaultFolder: nil, vaultRepo: nil, configData: nil, added: ["Glass Orchard": s9],
                                folders: ["/Users/s/a"], home: URL(fileURLWithPath: "/Users/s"), ignoresCase: { _ in false })
        #expect(e.business == nil && e.repos.isEmpty)
        let sheet = draftSheet(name: "Glass Orchard", detected: [DetectedRepo(folder: "/Users/s/a", github: "example-org/a", isGit: true, requiredChecks: ["b"])], existing: e, owner: "example-org")
        #expect(setupPlan(sheet).first { $0.kind == .dispatcher }?.state == .waiting)
        // Another project's stopped repo is not taken either.
        let other = existingProject(name: "Other", cards: 0, vaultFolder: nil, vaultRepo: nil, configData: nil, added: ["Glass Orchard": s9],
                                    folders: ["/Users/s/a"], home: URL(fileURLWithPath: "/Users/s"), ignoresCase: { _ in false })
        #expect(other.takenRepos.isEmpty)
    }

    @Test func aRepoWithNoRemoteMustBeCreated() {
        var sheet = ProjectSheet(name: "Glass", business: "glass")
        sheet.repos = [SheetRepo(folder: "/w/glass", github: "example-org/glass", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)]
        let problems = sheetProblems(sheet, otherBusinesses: [], otherRepos: [:], detected: [DetectedRepo(folder: "/w/glass", isGit: true, baseHasCommits: true)])
        #expect(problems.contains { $0.contains("Create it on GitHub") })
    }

    @Test func aSetFromPlaceholderIsRefusedAsTheKitDoes() {
        var sheet = sheetWith([("/Users/s/a", "example-org/a")])
        sheet.repos[0].repoRules = "- Never print SET_FROM_ENV values."
        let a = addedProject(from: sheet, settings: settings(), configPicks: [:])
        #expect(addedProblems(a, project: "Glass Orchard", projects: [:], configBusinesses: [], configRepos: [], configTaken: []).contains { $0.contains("SET_FROM_") })
        var s9 = ProjectStep9(); s9.added = a
        #expect(acceptedAddedRepos(["Glass Orchard": s9], configBusinesses: [], configRepos: [], configTaken: []).isEmpty)
    }

    @Test func waitingCardsOfTheSheetsReposAreCounted() {
        func task(_ list: ListKind, _ repo: String?, project: String = "Glass") -> TaskItem {
            TaskItem(id: UUID().uuidString, shortLink: "x", url: URL(string: "https://example.com")!, project: project, title: "t", list: list, status: "", running: false, repo: repo)
        }
        var sheet = ProjectSheet(name: "Glass", business: "glass")
        sheet.repos = [SheetRepo(folder: "/w/g", github: "example-org/glass", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)]
        let tasks = [task(.toDo, "example-org/glass"), task(.ready, "Example-Org/Glass"), task(.building, "example-org/glass"),
                     task(.toDo, "example-org/other"), task(.toDo, "example-org/glass", project: "Else"), task(.toDo, nil)]
        #expect(waitingBuildable(tasks, sheet: sheet) == 2)
        #expect(sheetNotes(sheet, detected: [], waiting: 2).contains("2 waiting cards of this project become buildable."))
        #expect(!sheetNotes(sheet, detected: [], waiting: 0).contains { $0.contains("waiting cards") })
    }

    @Test func historyIsCheckedBeforeTheFirstPush() throws {
        let w = FileManager.default.temporaryDirectory.appendingPathComponent("hist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: w.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        func sh(_ c: String) -> CommandResult { ProcessRunner().run(["bash", "-c", c], in: w) }
        try FileManager.default.copyItem(atPath: FileManager.default.currentDirectoryPath + "/scripts/check-private.sh", toPath: w.appendingPathComponent("scripts/check-private.sh").path)
        _ = sh("git init -q -b main && git config user.email a@b && git config user.name a && printf 'Zanzibarco\\n' > .private-words && echo .private-words > .gitignore")
        _ = sh("echo 'client zanzibarco notes' > a.md && git add -A && git commit -qm one && echo clean > a.md && git commit -qam two")
        let bad = sh("git rev-parse --short HEAD~1").out.trimmingCharacters(in: .whitespacesAndNewlines)
        final class R: CommandRunner, @unchecked Sendable {
            var pushed = false
            func run(_ a: [String], in d: URL) -> CommandResult {
                if a.first == "gh" { return CommandResult(status: 0, out: "PRIVATE\n", err: "") }
                if a.starts(with: ["git", "push"]) { pushed = true; return CommandResult(status: 0, out: "", err: "") }
                return ProcessRunner().run(a, in: d)
            }
        }
        let r = R()
        do { _ = try pushBase(folder: w.path, repo: "example-org/hist", branch: "main", hasPrivacyCheck: true, runner: r); Issue.record("pushed a history with a private word") }
        catch {
            #expect("\(error)".contains(bad))
            #expect(!"\(error)".lowercased().contains("zanzibarco"))
        }
        #expect(!r.pushed)
        // A word inside another word is not a hit (whole words only).
        _ = sh("rm -rf .git && git init -q -b main && git config user.email a@b && git config user.name a && echo 'xzanzibarcox' > a.md && git add -A && git commit -qm one")
        _ = try pushBase(folder: w.path, repo: "example-org/hist", branch: "main", hasPrivacyCheck: true, runner: r)
        #expect(r.pushed)
    }

    @Test func untrackedFilesAreNotDirty() throws {
        let w = FileManager.default.temporaryDirectory.appendingPathComponent("dirty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: w, withIntermediateDirectories: true)
        _ = ProcessRunner().run(["bash", "-c", "git init -q -b main && git config user.email a@b && git config user.name a && echo a > a && git add a && git commit -qm one && echo b > untracked"], in: w)
        #expect(detectFolder(w, runner: ProcessRunner()).dirty == false)
        _ = ProcessRunner().run(["bash", "-c", "echo changed > a"], in: w)
        #expect(detectFolder(w, runner: ProcessRunner()).dirty == true)
    }
}
