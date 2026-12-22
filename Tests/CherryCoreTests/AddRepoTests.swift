import Foundation
import Testing
@testable import CherryCore

// CF-422: Settings › Projects › <project> › Repos › Add repo… runs only the per-repo setup steps for a project that already exists.
// Every name here is invented.
@Suite struct AddRepoTests {
    @Test("S5 a repository selected on GitHub needs no local checkout")
    func remoteOnlyRepo() {
        var row = addRepoRow(github: "orchard/web", baseBranch: "develop")
        #expect(row.folder.isEmpty)
        #expect(row.baseBranch == "develop")
        #expect(!row.createRemote)
        #expect(addRepoProblems([row], project: "Garden", detected: [], otherRepos: [:], configRepos: [], configTaken: []).isEmpty)
        #expect(repoSetupPlan([row], project: "Garden", existing: ExistingProject()).map(\.kind) == [.t3Workspace, .dispatcher])
        row.t3Project = "workspace-id"
        let project = addedWithNewRepos([row], into: nil, business: "garden", wip: 2, existing: ExistingProject(),
                                        settings: settings(), configPicks: [:])
        #expect(project.repos[row.github]?.localPath == "")
        #expect(project.repos[row.github]?.t3Project == "workspace-id")
        #expect(project.repos[row.github]?.baseBranch == "develop")
    }

    private func row(_ folder: String, _ github: String, create: Bool = false, t3: String? = nil) -> SheetRepo {
        SheetRepo(folder: folder, github: github, createRemote: create, baseBranch: "main", requireCi: false, needsRequiredCheck: create, t3Project: t3)
    }
    private func settings() -> AppSettings {
        var s = AppSettings()
        s.models[.builder] = ModelPick(provider: "claudeAgent", model: "opus")
        s.models[.verifier] = ModelPick(provider: "codex", model: "gpt-x")
        return s
    }
    private func added(_ repos: [String: String], business: String = "orchard", wip: Int = 3) -> AddedProject {
        var sheet = ProjectSheet(name: "Orchard", business: business)
        sheet.wip = wip
        sheet.repos = repos.sorted { $0.key < $1.key }.map { row($0.value, $0.key, t3: "t3-\($0.key)") }
        return addedProject(from: sheet, settings: settings(), configPicks: [:])
    }

    @Test("T1 a row with no origin plans create, push, T3, dispatcher and onboarding cards, in that order, and nothing of the project")
    func repoOnlyPlan() {
        let steps = repoSetupPlan([row("/w/orchard-api", "example-org/orchard-api", create: true)], project: "Orchard", existing: ExistingProject())
        #expect(steps.map(\.kind) == [.createRemote(repo: "example-org/orchard-api"), .push(repo: "example-org/orchard-api"),
                                      .t3Project(folder: "/w/orchard-api"), .dispatcher, .onboardingCards])
        #expect(steps.first { $0.kind == .createRemote(repo: "example-org/orchard-api") }?.state == .needsApproval)
        #expect(steps.first { $0.kind == .push(repo: "example-org/orchard-api") }?.state == .needsApproval)
        #expect(!steps.contains { [.settings, .vault, .starterNote].contains($0.kind) })
    }

    @Test("T2 the T3 step is skipped when T3 already has the folder")
    func t3Skipped() {
        var e = ExistingProject()
        e.t3Projects["/w/orchard-api"] = "t3-orchard"
        let steps = repoSetupPlan([row("/w/orchard-api", "example-org/orchard-api")], project: "Orchard", existing: e)
        guard case .skipped? = steps.first(where: { $0.kind == .t3Project(folder: "/w/orchard-api") })?.state else {
            Issue.record("T3 step not skipped: \(steps)"); return
        }
        #expect(steps.map(\.kind) == [.t3Project(folder: "/w/orchard-api"), .dispatcher, .onboardingCards])
    }

    @Test("T3 each refusal shows under the row's github key")
    func refusalsPerRow() {
        let rows = [
            row("/w/plain", "example-org/plain", create: true),             // not a git repo
            row("/w/shared", "example-org/shared"),                          // used by another project
            row("/w/served", "example-org/served"),                          // already in config.json
            row("/w/mirror", "example-org/mirror"),                          // origin elsewhere
            row("/w/fresh", "fresh", create: true),                          // owner empty
            row("/w/fine", "example-org/fine"),
        ]
        let detected = [
            DetectedRepo(folder: "/w/plain", isGit: false),
            DetectedRepo(folder: "/w/shared", github: "example-org/shared", isGit: true),
            DetectedRepo(folder: "/w/served", github: "example-org/served", isGit: true),
            DetectedRepo(folder: "/w/mirror", github: "example-org/mirror", otherRemote: "https://git.example.net/mirror.git", isGit: true),
            DetectedRepo(folder: "/w/fresh", isGit: true),
            DetectedRepo(folder: "/w/fine", github: "example-org/fine", isGit: true),
        ]
        let p = addRepoProblems(rows, project: "Orchard", detected: detected, otherRepos: ["example-org/shared": "Meadow"],
                                configRepos: ["example-org/served"], configTaken: [])
        #expect(p["example-org/plain"]?.contains { $0.contains("not a git repo") } == true, "\(p)")
        #expect(p["example-org/shared"]?.contains { $0.contains("already used by Meadow") } == true, "\(p)")
        #expect(p["example-org/served"]?.contains { $0.contains("config.json already has example-org/served") } == true, "\(p)")
        #expect(p["example-org/mirror"]?.contains { $0.contains("origin points elsewhere") } == true, "\(p)")
        #expect(p["fresh"]?.contains { $0.contains("Owner on GitHub is empty") } == true, "\(p)")
        #expect(p["example-org/fine"] == nil, "\(p)")
        #expect(p.count == 5)
    }

    @Test("T4 the new repo is merged into the project's added section: old {a} plus new {b} is {a, b}; business and WIP stay")
    func mergeKeepsOld() {
        let old = added(["example-org/a": "/w/a"], business: "orchard", wip: 3)
        let merged = addedWithNewRepos([row("/w/b", "example-org/b", t3: "t3-b")], into: old, business: "orchard", wip: 3,
                                       existing: ExistingProject(), settings: settings(), configPicks: [:])
        #expect(Set(merged.repos.keys) == ["example-org/a", "example-org/b"])
        #expect(merged.repos["example-org/a"] == old.repos["example-org/a"])
        #expect(merged.business == "orchard" && merged.wip == 3 && merged.building)
        #expect(merged.repos["example-org/b"]?.t3Project == "t3-b" && merged.repos["example-org/b"]?.level == "C" && merged.repos["example-org/b"]?.autoMerge == false)
        // A config.json project with no added section gets one holding only its repos, under config.json's business.
        let fresh = addedWithNewRepos([row("/w/b", "example-org/b", t3: "t3-b")], into: nil, business: "meadow", wip: 2,
                                      existing: ExistingProject(), settings: settings(), configPicks: [:])
        #expect(Set(fresh.repos.keys) == ["example-org/b"] && fresh.business == "meadow" && fresh.repos["example-org/b"]?.business == "meadow")
    }

    @Test("T5 after Stop building the result is the refusal and no plan")
    func stoppedRefuses() {
        var old = added(["example-org/a": "/w/a"])
        old.building = false
        let start = addRepoStart([row("/w/b", "example-org/b", create: true)], project: "Orchard", added: old, configBusiness: nil, sample: false,
                                 existing: ExistingProject())
        #expect(start.refusal == "Orchard stopped building. Start it again with Add project… to add repos.")
        #expect(start.steps.isEmpty)
        #expect(addRepoGate(project: "Orchard", added: old, configBusiness: nil, sample: false) == .stopped)
        // The other refusals, and the open case.
        #expect(addRepoGate(project: "Orchard", added: nil, configBusiness: nil, sample: true) == .sample)
        #expect(addRepoGate(project: "Orchard", added: nil, configBusiness: nil, sample: false) == .unregistered)
        #expect(addRepoGate(project: "Orchard", added: nil, configBusiness: "orchard", sample: false) == .open)
        #expect(addRepoGate(project: "Orchard", added: added(["example-org/a": "/w/a"]), configBusiness: nil, sample: false) == .open)
        #expect(addRepoRefusal(.sample, project: "Orchard") == "Sample board: nothing is registered for real")
        #expect(addRepoRefusal(.unregistered, project: "Orchard")?.contains("Add project…") == true)
        #expect(addRepoRefusal(.open, project: "Orchard") == nil)
        let open = addRepoStart([row("/w/b", "example-org/b", create: true)], project: "Orchard", added: added(["example-org/a": "/w/a"]),
                                configBusiness: nil, sample: false, existing: ExistingProject())
        #expect(open.refusal == nil && open.steps.count == 5)
    }

    @Test("T6 sources are labelled config.json, added or from its cards, and another project's repo is left out")
    func sources() {
        var mine = ProjectStep9(); mine.added = added(["example-org/added": "/w/added"], business: "orchard")
        var theirs = ProjectStep9(); theirs.added = added(["example-org/theirs": "/w/theirs"], business: "meadow")
        let served: Set<String> = ["example-org/config", "example-org/added", "example-org/card", "example-org/theirs", "example-org/other-config"]
        let list = projectRepoSources(project: "Orchard", business: "orchard", served: served,
                                      configRepos: ["example-org/config": "orchard", "example-org/other-config": "meadow"],
                                      projects: ["Orchard": mine, "Meadow": theirs],
                                      cardRepos: ["example-org/card", "example-org/theirs", "example-org/other-config"])
        #expect(list == [ProjectRepo(repo: "example-org/added", source: .added), ProjectRepo(repo: "example-org/card", source: .cards),
                         ProjectRepo(repo: "example-org/config", source: .config)])
        #expect(RepoSource.config.label == "config.json")
        #expect(RepoSource.added.label == "added in Cherry Flow")
        #expect(RepoSource.cards.label == "from its cards")
    }

    @Test("T7 after the merge the plan check's repos hold the new repo")
    func planCheckCountsIt() {
        var s9 = ProjectStep9(); s9.added = added(["example-org/a": "/w/a"])
        let before = acceptedAddedRepos(["Orchard": s9], configBusinesses: [], configRepos: [], configTaken: [])
        #expect(!planCheckRepos(project: "Orchard", served: Array(before.keys), cardRepos: [], added: Set(s9.added.map { Array($0.repos.keys) } ?? [])).contains("example-org/b"))
        s9.added = addedWithNewRepos([row("/w/b", "example-org/b", t3: "t3-b")], into: s9.added, business: "orchard", wip: 3,
                                     existing: ExistingProject(), settings: settings(), configPicks: [:])
        let served = acceptedAddedRepos(["Orchard": s9], configBusinesses: [], configRepos: [], configTaken: [])
        let repos = planCheckRepos(project: "Orchard", served: Array(served.keys), cardRepos: [], added: Set(s9.added.map { Array($0.repos.keys) } ?? []))
        #expect(Set(repos) == ["example-org/a", "example-org/b"])
    }
}
