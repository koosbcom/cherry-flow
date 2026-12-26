import Foundation
import Testing
@testable import CherryCore

// CF-603: "Build for real" makes a private repository, then the app adds the project and opens New Feature with the idea
// and the preview, never creating or starting a card (S4). The button shows only on a Mac with a dispatcher (S5).

/// Answers each command with the next result queued for the first matching prefix; the last result repeats.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var rules: [([String], [CommandResult])]
    var commands: [[String]] = []
    init(_ rules: [([String], [CommandResult])]) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        guard let i = rules.firstIndex(where: { args.starts(with: $0.0) }) else { return CommandResult(status: 0, out: "", err: "") }
        let results = rules[i].1
        if results.count > 1 { rules[i].1.removeFirst() }
        return results[0]
    }
    func ran(_ prefix: [String]) -> Bool { commands.contains { $0.starts(with: prefix) } }
}
private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }
private let notFound = fail("GraphQL: Could not resolve to a Repository with the name 'ana/x'. (repository)")
/// GitHub's configured default branch for a new repository.
private let branch: ([String], [CommandResult]) = (["gh", "api"], [ok("main\n")])

private func tempFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("build-for-real-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A store holding a first run that reached the preview.
private func storeAtPreview(_ folder: URL) throws -> FirstRunStore {
    let store = FirstRunStore(folder: folder)
    try store.save(FirstRunState(step: .preview, idea: "Como Uber, mas para cavalos", kind: .phone, look: "dark",
                                 provider: "claude", startedAt: noon, updatedAt: noon))
    return store
}

/// Nothing a card or a task could come from: only `gh repo` and `gh api user` run.
private func onlyGitHub(_ commands: [[String]]) -> Bool {
    commands.allSatisfy { c in
        let joined = c.joined(separator: " ").lowercased()
        let github = c.starts(with: ["gh", "repo"]) || c.starts(with: ["gh", "api", "user"])
            || (c.starts(with: ["gh", "api"]) && c.count > 2 && c[2].hasPrefix("repos/"))
        return github && !["card", "task", "trello", "t3", "cherry-flow", "dispatch", "issue", "pr "].contains { joined.contains($0) }
    }
}

@Suite struct BuildForRealTests {
    @Test("S4 the repository name comes from the idea") func nameFromIdea() {
        let plan = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: [])
        #expect(plan.name == "como-uber-mas-para-cavalos")
        #expect(plan.repo == "ana/como-uber-mas-para-cavalos")
        #expect(plan.project == "como-uber-mas-para-cavalos")
    }

    @Test("S4 accents go, words join with hyphens, at most 40 characters") func nameRules() {
        #expect(buildForRealRepoName("Café & Pão: entrega já!") == "cafe-pao-entrega-ja")
        let long = buildForRealRepoName("Um aplicativo para organizar a agenda de passeios de cavalos no fim de semana")
        #expect(long.count <= 40)
        #expect(!long.hasSuffix("-") && !long.hasPrefix("-"))
        #expect(long.hasPrefix("um-aplicativo-para-organizar"))
        #expect(buildForRealRepoName("!!!") == "my-idea")
    }

    @Test("S4 a taken name gets -2, then -3, case ignored") func takenName() {
        let one = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: ["Como-Uber-Mas-Para-Cavalos"])
        #expect(one.name == "como-uber-mas-para-cavalos-2")
        let two = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana",
                                   taken: ["como-uber-mas-para-cavalos", "como-uber-mas-para-cavalos-2"])
        #expect(two.name == "como-uber-mas-para-cavalos-3")
        #expect(two.project == two.name)
        let long = buildForRealPlan(idea: String(repeating: "cavalo ", count: 10), owner: "ana",
                                    taken: [buildForRealRepoName(String(repeating: "cavalo ", count: 10))])
        #expect(long.name.count <= 40)
        #expect(long.name.hasSuffix("-2"))
    }

    @Test("S4 the description holds the idea, kind, look and the preview sentence") func description() {
        let plan = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: [], kind: .phone, look: "dark")
        #expect(plan.featureDescription.hasPrefix("Como Uber, mas para cavalos"))
        #expect(plan.featureDescription.contains("Phone app"))
        #expect(plan.featureDescription.contains("Dark and elegant"))
        #expect(plan.featureDescription.contains("The attached preview shows the screens."))
    }

    @Test("S4 the plan reads the saved state, and keeps a repository saved before") func planFromState() {
        var state = FirstRunState(step: .preview, idea: "Como Uber, mas para cavalos", kind: .web, look: "nature", startedAt: noon, updatedAt: noon)
        let fresh = buildForRealPlan(state: state, owner: "ana", taken: [])
        #expect(fresh.repo == "ana/como-uber-mas-para-cavalos")
        #expect(fresh.featureDescription.contains("Website"))
        state.repo = "ana/como-uber-mas-para-cavalos-2"
        let resumed = buildForRealPlan(state: state, owner: "", taken: ["como-uber-mas-para-cavalos-2"])
        #expect(resumed.repo == "ana/como-uber-mas-para-cavalos-2")
        #expect(resumed.project == "como-uber-mas-para-cavalos-2")
    }

    @Test("S4 create then view says PRIVATE, and state.json keeps the repository as ours") func createsPrivate() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        let runner = FakeRunner([(["gh", "repo", "view"], [notFound, ok("PRIVATE\n")]), branch])
        let plan = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: [])
        let repo = try runBuildForReal(plan: plan, store: store, runner: runner)
        #expect(repo.fullName == "ana/como-uber-mas-para-cavalos")
        #expect(repo.owner == "ana" && repo.name == "como-uber-mas-para-cavalos" && repo.isPrivate)
        let repoName = "ana/como-uber-mas-para-cavalos"
        #expect(runner.commands == [
            ["gh", "repo", "view", repoName, "--json", "visibility", "-q", ".visibility"],
            ["gh", "repo", "create", repoName, "--private"],
            ["gh", "repo", "view", repoName, "--json", "visibility", "-q", ".visibility"],
            ["gh", "api", "repos/\(repoName)", "--jq", ".default_branch"],
        ])
        let saved = try #require(FirstRunStore(folder: folder).load())
        #expect(saved.repo == "ana/como-uber-mas-para-cavalos")
        #expect(saved.repoCreatedByUs == true)
        #expect(saved.idea == "Como Uber, mas para cavalos") // the rest of the answers stay
        #expect(onlyGitHub(runner.commands))
    }

    @Test("S4 state.json is written right after create, before GitHub is asked again") func savedBeforeNextStep() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        final class Watch: CommandRunner, @unchecked Sendable {
            let store: FirstRunStore
            var repoWhenAskedAgain: String?? = .none
            var views = 0
            init(_ store: FirstRunStore) { self.store = store }
            func run(_ args: [String], in dir: URL) -> CommandResult {
                if args.starts(with: ["gh", "api"]) { return ok("main") }
                guard args.starts(with: ["gh", "repo", "view"]) else { return ok() }
                views += 1
                if views == 1 { return notFound }
                repoWhenAskedAgain = .some(store.load()?.repo)
                return ok("PRIVATE")
            }
        }
        let runner = Watch(store)
        _ = try runBuildForReal(plan: buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: []), store: store, runner: runner)
        #expect(runner.repoWhenAskedAgain == .some("ana/como-uber-mas-para-cavalos"))
    }

    @Test("S4 nova tentativa depois de reabrir: no second create") func retryAfterReopen() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        // Create works, then GitHub can't say whether the repository is private: the run fails after the create.
        let first = FakeRunner([(["gh", "repo", "view"], [notFound, fail("timeout")]), branch])
        let plan = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: [])
        #expect(throws: BuildForRealFailure.repository) { try runBuildForReal(plan: plan, store: store, runner: first) }
        #expect(first.ran(["gh", "repo", "create"]))

        // The app is closed and opened again: a new store on the same folder, and a plan with another name.
        let reopened = FirstRunStore(folder: folder)
        let again = FakeRunner([(["gh", "repo", "view"], [ok("PRIVATE")]), branch])
        let other = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: ["como-uber-mas-para-cavalos"])
        let repo = try runBuildForReal(plan: other, store: reopened, runner: again)
        #expect(!again.ran(["gh", "repo", "create"]))
        #expect(repo.fullName == "ana/como-uber-mas-para-cavalos")
        #expect(reopened.load()?.repoCreatedByUs == true)
        #expect(onlyGitHub(first.commands + again.commands))
    }

    @Test("S4 a failed create saves nothing and shows no GitHub output") func createFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        let runner = FakeRunner([(["gh", "repo", "view"], [notFound]),
                                 (["gh", "repo", "create"], [fail("HTTP 422: name already exists on this account")])])
        let plan = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: [])
        #expect(throws: BuildForRealFailure.repository) { try runBuildForReal(plan: plan, store: store, runner: runner) }
        #expect(store.load()?.repo == nil)
        #expect(store.load()?.repoCreatedByUs == false)
    }

    @Test("S4 a repository saved but not made by Cherry Flow stays not ours") func savedNotOurs() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstRunStore(folder: folder)
        try store.save(FirstRunState(step: .preview, idea: "x", repo: "ana/x", repoCreatedByUs: false, startedAt: noon, updatedAt: noon))
        let runner = FakeRunner([(["gh", "repo", "view", "ana/x", "--json", "visibility"], [ok("PRIVATE")]),
                                 (["gh", "repo", "view", "ana/x", "--json", "isEmpty,owner"], [ok(#"{"isEmpty":true,"owner":{"login":"ana"}}"#)]), branch])
        _ = try runBuildForReal(plan: buildForRealPlan(idea: "x", owner: "ana", taken: []), store: store, runner: runner)
        // createdByUs false: createPrivateRepo checks it is empty and has the right owner.
        #expect(runner.ran(["gh", "repo", "view", "ana/x", "--json", "isEmpty,owner"]))
        #expect(store.load()?.repoCreatedByUs == false)
    }

    @Test("S4 the account is the one logged in, never an organization") func ownerLookup() throws {
        let runner = FakeRunner([(["gh", "api", "user"], [ok("ana\n")])])
        #expect(try buildForRealOwner(runner: runner) == "ana")
        #expect(runner.commands == [["gh", "api", "user", "--jq", ".login"]])
        let broken = FakeRunner([(["gh", "api", "user"], [fail("gh auth login")])])
        #expect(throws: BuildForRealFailure.account) { try buildForRealOwner(runner: broken) }
        let empty = FakeRunner([(["gh", "api", "user"], [ok("\n")])])
        #expect(throws: BuildForRealFailure.account) { try buildForRealOwner(runner: empty) }
    }

    @Test("S4 the names taken are the account's repositories") func takenLookup() throws {
        let runner = FakeRunner([(["gh", "repo", "list"], [ok("Como-Uber-Mas-Para-Cavalos\nlojinha\n")])])
        #expect(try buildForRealTaken(owner: "ana", runner: runner) == ["como-uber-mas-para-cavalos", "lojinha"])
        #expect(runner.commands.first?.starts(with: ["gh", "repo", "list", "ana"]) == true)
        #expect(onlyGitHub(runner.commands))
        let broken = FakeRunner([(["gh", "repo", "list"], [fail("HTTP 502")])])
        #expect(throws: BuildForRealFailure.account) { try buildForRealTaken(owner: "ana", runner: broken) }
    }

    @Test("F2 a saved repository GitHub can't see right now is never created again") func savedRepoLookupFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstRunStore(folder: folder)
        try store.save(FirstRunState(step: .preview, idea: "x", repo: "ana/x", repoCreatedByUs: true, startedAt: noon, updatedAt: noon))
        let runner = FakeRunner([(["gh", "repo", "view"], [fail("error connecting to api.github.com")]), branch])
        #expect(throws: BuildForRealFailure.repository) { try runBuildForReal(plan: buildForRealPlan(idea: "x", owner: "ana", taken: []), store: store, runner: runner) }
        #expect(!runner.ran(["gh", "repo", "create"]))
    }

    @Test("F2 a fresh name GitHub can't answer for is not created") func freshLookupFails() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        let runner = FakeRunner([(["gh", "repo", "view"], [fail("error connecting to api.github.com")]), branch])
        let plan = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: [])
        #expect(throws: BuildForRealFailure.repository) { try runBuildForReal(plan: plan, store: store, runner: runner) }
        #expect(!runner.ran(["gh", "repo", "create"]))
    }

    @Test("F2 created but state.json not written: the retry finds the same repository, with no second create") func createdButNotSaved() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        // state.json can't be written: a folder stands where the file goes.
        try FileManager.default.removeItem(at: store.file)
        try FileManager.default.createDirectory(at: store.file, withIntermediateDirectories: true)
        let first = FakeRunner([(["gh", "repo", "view"], [notFound, ok("PRIVATE")]), branch])
        let plan = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: [])
        #expect(throws: BuildForRealFailure.notSaved) { try runBuildForReal(plan: plan, store: store, runner: first) }
        #expect(first.commands.filter { $0.starts(with: ["gh", "repo", "create"]) }.count == 1)

        // The disk is fine again. The account now lists the repository, so a new plan would pick "-2".
        try FileManager.default.removeItem(at: store.file)
        try store.save(FirstRunState(step: .preview, idea: "Como Uber, mas para cavalos", startedAt: noon, updatedAt: noon))
        let reopened = FirstRunStore(folder: folder)
        let again = FakeRunner([(["gh", "repo", "view", "ana/como-uber-mas-para-cavalos", "--json", "visibility"], [ok("PRIVATE")]),
                                (["gh", "repo", "view", "ana/como-uber-mas-para-cavalos", "--json", "isEmpty,owner"], [ok(#"{"isEmpty":true,"owner":{"login":"ana"}}"#)]),
                                (["gh", "repo", "view"], [notFound]), branch])
        let next = buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: ["como-uber-mas-para-cavalos"])
        let repo = try runBuildForReal(plan: next, store: reopened, runner: again)
        #expect(repo.fullName == "ana/como-uber-mas-para-cavalos")
        #expect(!again.ran(["gh", "repo", "create"]))
        #expect(reopened.load()?.repo == "ana/como-uber-mas-para-cavalos")
        #expect(reopened.load()?.repoCreatedByUs == true)
    }

    @Test("F2 a repository recorded as created is only checked, never created again, even when GitHub can't find it") func savedRepoMissing() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstRunStore(folder: folder)
        try store.save(FirstRunState(step: .preview, idea: "x", repo: "ana/x", repoCreatedByUs: true, startedAt: noon, updatedAt: noon))
        let runner = FakeRunner([(["gh", "repo", "view"], [notFound]), branch])
        #expect(throws: BuildForRealFailure.repository) { try runBuildForReal(plan: buildForRealPlan(idea: "x", owner: "ana", taken: []), store: store, runner: runner) }
        #expect(!runner.ran(["gh", "repo", "create"]))
        #expect(store.load()?.repo == "ana/x")
    }

    @Test("F3 a name left chosen but never created is not adopted: GitHub having it means it is taken") func pendingNotAdopted() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        // An earlier run chose the name, then stopped before its create worked; someone else made it meanwhile.
        try saveBuildForRealProgress(BuildForRealProgress(repo: "ana/como-uber-mas-para-cavalos"), store: store)
        let runner = FakeRunner([(["gh", "repo", "view", "ana/como-uber-mas-para-cavalos", "--json", "visibility"], [ok("PRIVATE")]),
                                 (["gh", "repo", "view", "ana/como-uber-mas-para-cavalos", "--json", "isEmpty,owner"], [ok(#"{"isEmpty":true,"owner":{"login":"ana"}}"#)]),
                                 (["gh", "repo", "view", "ana/como-uber-mas-para-cavalos-2"], [notFound, ok("PRIVATE")]), branch])
        let repo = try runBuildForReal(plan: buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: []), store: store, runner: runner)
        #expect(repo.fullName == "ana/como-uber-mas-para-cavalos-2")
        #expect(!runner.ran(["gh", "repo", "view", "ana/como-uber-mas-para-cavalos", "--json", "isEmpty,owner"]))
        #expect(store.load()?.repo == "ana/como-uber-mas-para-cavalos-2")
    }

    @Test("F3 a fresh name taken meanwhile moves to the next suffix, never adopting it") func takenMeanwhile() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        let runner = FakeRunner([(["gh", "repo", "view", "ana/como-uber-mas-para-cavalos", "--json", "visibility"], [ok("PRIVATE")]),
                                 (["gh", "repo", "view", "ana/como-uber-mas-para-cavalos", "--json", "isEmpty,owner"], [ok(#"{"isEmpty":true,"owner":{"login":"ana"}}"#)]),
                                 (["gh", "repo", "view", "ana/como-uber-mas-para-cavalos-2"], [notFound, ok("PRIVATE")]), branch])
        let repo = try runBuildForReal(plan: buildForRealPlan(idea: "Como Uber, mas para cavalos", owner: "ana", taken: []), store: store, runner: runner)
        #expect(repo.fullName == "ana/como-uber-mas-para-cavalos-2")
        #expect(repo.name == "como-uber-mas-para-cavalos-2")
        #expect(runner.ran(["gh", "repo", "create", "ana/como-uber-mas-para-cavalos-2", "--private"]))
        #expect(!runner.ran(["gh", "repo", "create", "ana/como-uber-mas-para-cavalos", "--private"]))
        #expect(store.load()?.repo == "ana/como-uber-mas-para-cavalos-2")
    }

    @Test("F4 a name no project may have, or whose vault is taken, is skipped before anything is made") func projectNameRules() throws {
        #expect(buildForRealPlan(idea: "Other", owner: "ana", taken: []).name == "other-2")
        let runner = FakeRunner([(["gh", "repo", "list"], [ok("lojinha-vault\nhorses\n")])])
        let taken = try buildForRealTaken(owner: "ana", runner: runner)
        #expect(taken.contains("lojinha"))
        #expect(buildForRealPlan(idea: "Lojinha", owner: "ana", taken: taken).name == "lojinha-2")
    }

    @Test("F6 the repository carries GitHub's default branch") func defaultBranch() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try storeAtPreview(folder)
        let runner = FakeRunner([(["gh", "repo", "view"], [notFound, ok("PRIVATE")]), (["gh", "api", "repos/ana/x"], [ok("trunk\n")])])
        let repo = try runBuildForReal(plan: buildForRealPlan(idea: "x", owner: "ana", taken: []), store: store, runner: runner)
        #expect(repo.defaultBranch == "trunk")
        #expect(runner.ran(["gh", "api", "repos/ana/x", "--jq", ".default_branch"]))
    }

    @Test("F1 the checklist is planned with onboarding cards already skipped") func planSkipsCards() throws {
        let sheet = try addProjectSheet(from: [GitHubRepo(fullName: "ana/x", owner: "ana", name: "x", isPrivate: true, isArchived: false,
                                                          isFork: false, defaultBranch: "main")], project: "x").sheet
        let steps = buildForRealSetupPlan(sheet)
        let cards = try #require(steps.first { $0.kind == .onboardingCards })
        guard case .skipped = cards.state else { Issue.record("onboarding cards not skipped: \(cards.state)"); return }
        #expect(steps.map(\.kind) == setupPlan(sheet).map(\.kind))
    }

    @Test("F1 only a locked draft for this repository, with no cards made, is resumed") func draftMatches() throws {
        let repo = GitHubRepo(fullName: "ana/x", owner: "ana", name: "x", isPrivate: true, isArchived: false, isFork: false, defaultBranch: "main")
        let sheet = try addProjectSheet(from: [repo], project: "x").sheet
        var draft = ProjectDraft(id: "d", folders: [], created: noon)
        draft.sheet = sheet
        draft.locked = true
        draft.steps = buildForRealSetupPlan(sheet)
        #expect(buildForRealDraftMatches(draft, project: "x", repo: repo))
        #expect(!buildForRealDraftMatches(draft, project: "y", repo: repo))
        var unlocked = draft; unlocked.locked = false
        #expect(!buildForRealDraftMatches(unlocked, project: "x", repo: repo))
        var other = draft; other.sheet?.repos = try addProjectSheet(from: [repo, GitHubRepo(fullName: "ana/z", owner: "ana", name: "z", isPrivate: true, isArchived: false, isFork: false, defaultBranch: "main")], project: "x").sheet.repos
        #expect(!buildForRealDraftMatches(other, project: "x", repo: repo))
        // A same-name draft from Add project… plans onboarding cards: not this run's, so never resumed.
        var cards = draft; cards.steps = setupPlan(sheet)
        #expect(!buildForRealDraftMatches(cards, project: "x", repo: repo))
    }

    @Test("F5 the progress file keeps the repository being made and the feature started") func progressFile() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstRunStore(folder: folder)
        #expect(loadBuildForRealProgress(store) == BuildForRealProgress())
        try saveBuildForRealProgress(BuildForRealProgress(repo: "ana/x", feature: "f1"), store: store)
        #expect(loadBuildForRealProgress(FirstRunStore(folder: folder)) == BuildForRealProgress(repo: "ana/x", feature: "f1"))
    }

    @Test("F10 only the feature this run saved is reopened, and only at the start of its interview") func featureReuse() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ text: String) throws -> FeatureFile {
            let url = folder.appendingPathComponent(UUID().uuidString + "-" + name)
            try Data(text.utf8).write(to: url)
            return FeatureFile(name: name, path: url.path, bytes: Int64(text.utf8.count), addedAt: noon)
        }
        var draft = FeatureDraft(id: "f1", project: "x", description: "Idea", attachments: [], at: noon, language: .en)
        draft.files = [try file("home.html", "<p>A</p>")]
        let same = [try file("home.html", "<p>A</p>")]
        func reusable(_ d: FeatureDraft, saved: String?, project: String = "x", description: String = "Idea", files: [FeatureFile]? = nil) -> Bool {
            buildForRealFeatureReusable(d, saved: saved, project: project, description: description, files: files ?? same)
        }
        #expect(reusable(draft, saved: "f1"))
        // A draft just like it from another run, or under another id, is refused: a new feature is started.
        #expect(!reusable(draft, saved: "f2"))
        #expect(!reusable(draft, saved: nil))
        var other = draft; other.id = "f9"
        #expect(!reusable(other, saved: "f1"))
        #expect(!reusable(draft, saved: "f1", project: "y"))
        var answered = draft; answered.answers = [FeatureAnswer(question: "q1", chosen: ["A"], tookRecommendation: true, at: noon)]
        #expect(!reusable(answered, saved: "f1"))
        var locked = draft; locked.locked = true
        #expect(!reusable(locked, saved: "f1"))
        var planning = draft; planning.phase = .cards
        #expect(!reusable(planning, saved: "f1"))
        var archived = draft; archived.archivedAt = noon
        #expect(!reusable(archived, saved: "f1"))
    }

    @Test("F5 the saved feature is refused when the confirmed screens or description differ") func featureInputsDiffer() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ text: String) throws -> FeatureFile {
            let url = folder.appendingPathComponent(UUID().uuidString + "-" + name)
            try Data(text.utf8).write(to: url)
            return FeatureFile(name: name, path: url.path, bytes: Int64(text.utf8.count), addedAt: noon)
        }
        var draft = FeatureDraft(id: "f1", project: "x", description: "Idea", attachments: [], at: noon, language: .en)
        draft.files = [try file("home.html", "<p>A</p>")]
        // Preview A was built; then preview B was kept and confirmed: same id, still unanswered, but other screens.
        #expect(!buildForRealFeatureReusable(draft, saved: "f1", project: "x", description: "Idea", files: [try file("home.html", "<p>B</p>")]))
        #expect(!buildForRealFeatureReusable(draft, saved: "f1", project: "x", description: "Idea",
                                             files: [try file("home.html", "<p>A</p>"), try file("map.html", "<p>M</p>")]))
        #expect(!buildForRealFeatureReusable(draft, saved: "f1", project: "x", description: "Other idea", files: [try file("home.html", "<p>A</p>")]))
    }

    @Test("F11 the draft id is saved before the checklist is locked under it") func draftIdBeforeLock() throws {
        let model = try sourceLines("Sources/CherryFlow/AppModel+BuildForReal18.swift").joined(separator: "\n")
        let save = try #require(model.range(of: "progress.draft = draftID"))
        let lock = try #require(model.range(of: "lockProjectSheet(sheet, onboardingCards: false, draftID: draftID)"))
        #expect(save.lowerBound < lock.lowerBound)
        let add = try sourceLines("Sources/CherryFlow/AppModel+AddProject10.swift").joined(separator: "\n")
        #expect(add.contains("ProjectDraft(id: draftID ?? UUID().uuidString"))
    }

    @Test("F1 a registered project counts as built only after this run finished its checklist") func projectFinishedByRun() throws {
        let model = try sourceLines("Sources/CherryFlow/AppModel+BuildForReal18.swift").joined(separator: "\n")
        #expect(model.contains("progress.added == repo.fullName"))
        #expect(model.contains("progress.added = repo.fullName"))
    }

    @Test("F9 the project is found by its repository, under its current name") func projectByRepo() {
        var renamed = ProjectSettings(stages: [.prod])
        var step9 = ProjectStep9()
        step9.githubRepos = ["Ana/X"]
        renamed.step9 = step9
        var other = ProjectSettings(stages: [.prod])
        var otherStep9 = ProjectStep9()
        otherStep9.githubRepos = ["ana/y"]
        other.step9 = otherStep9
        let projects = ["Cavalos": renamed, "y": other, "x": ProjectSettings(stages: [.prod])]
        #expect(buildForRealProject(for: "ana/x", in: projects) == "Cavalos")
        #expect(buildForRealProject(for: "ana/z", in: projects) == nil)
    }

    @Test("F1 only the Add project… draft this run made is resumed; any other blocks and its name is taken") func onlyOwnDraft() throws {
        let model = try sourceLines("Sources/CherryFlow/AppModel+BuildForReal18.swift").joined(separator: "\n")
        #expect(model.contains("progress.draft"))
        #expect(model.contains("d.id == progress.draft"))
        #expect(model.contains("projectDraft?.sheet?.name"))
        #expect(model.contains("lockProjectSheet(sheet, onboardingCards: false, draftID: draftID)"))
        #expect(model.contains("buildForRealProject(for:"))
        let add = try sourceLines("Sources/CherryFlow/AppModel+AddProject10.swift").joined(separator: "\n")
        #expect(add.contains("d.steps = onboardingCards ? setupPlan(sheet) : buildForRealSetupPlan(sheet)"))
    }

    @Test("F5 the screens are taken when confirmed, and only the run's own feature is reopened") func screensBoundToRun() throws {
        let model = try sourceLines("Sources/CherryFlow/AppModel+BuildForReal18.swift").joined(separator: "\n")
        let start = try #require(model.range(of: "func buildForReal()"))
        let body = String(model[start.lowerBound...])
        let take = try #require(body.range(of: "buildForRealScreens("))
        let task = try #require(body.range(of: "Task {"))
        #expect(take.lowerBound < task.lowerBound)
        #expect(model.contains("progress.feature"))
        #expect(model.contains("buildForRealFeatureReusable("))
        #expect(model.contains("startFeature(id: id"))
        #expect(!model.contains("progress.project"))
        #expect(!model.contains("$0.description == description"))
    }

    @Test("S5 sem dispatcher, sem botão") func noDispatcherNoButton() {
        #expect(buildForRealButtonShown(dispatcherInstalled: false, onCherry: true) == false)
        #expect(buildForRealButtonShown(dispatcherInstalled: false, onCherry: false) == false)
        #expect(buildForRealButtonShown(dispatcherInstalled: true, onCherry: false) == false)
        #expect(buildForRealButtonShown(dispatcherInstalled: true, onCherry: true) == true)
    }

    @Test("S5 the preview's actions show the button only by the rule") func actionsUseRule() throws {
        let view = try sourceLines("Sources/CherryFlow/FirstRunPreviewStep.swift").joined(separator: "\n")
        let actions = try #require(view.range(of: "struct FirstRunPreviewActions"))
        let body = String(view[actions.lowerBound...].prefix(1500))
        #expect(body.contains("buildForRealShown"))
        let model = try sourceLines("Sources/CherryFlow/AppModel+BuildForReal18.swift").joined(separator: "\n")
        #expect(model.contains("buildForRealButtonShown(dispatcherInstalled:"))
        #expect(model.contains("onCherry: onCherry"))
    }

    @Test("S4 the app opens New Feature and never creates or starts a card") func appNeverStartsCards() throws {
        let model = try sourceLines("Sources/CherryFlow/AppModel+BuildForReal18.swift").joined(separator: "\n")
        #expect(model.contains("startFeature(id:"))
        #expect(model.contains("openFeatureFlow("))
        #expect(model.contains("onboardingCards: false"))
        for call in ["createTask(", "createFeature(", "createOnboardingCards(", "startTask(", "moveTask(", "lockFeature("] {
            #expect(!model.contains(call), "\(call)")
        }
    }

    @Test("S4 FirstRunBuild has no technical word and every line translated") func catalog() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/FirstRunBuild.xcstrings"))
        #expect(technicalWordsInCatalog(data) == [:])
        #expect(catalogProblems(data) == [])
        let strings = try #require(try catalogStrings()["FirstRunBuild"])
        #expect(plainValue(strings["probe"], "pt-BR") == "Português (Brasil)")
        #expect(plainValue(strings["Build for real"], "pt-BR") == "Construir de verdade")
        #expect(plainValue(strings["Try again"], "pt-BR") == "Tentar de novo")
        #expect(plainValue(strings["The attached preview shows the screens."], "pt-BR") == "A prévia anexada mostra as telas.")
    }

    @Test("S4 the app's build code has no text outside the catalog") func noBareText() throws {
        for file in ["Sources/CherryFlow/AppModel+BuildForReal18.swift", "Sources/CherryFlow/FirstRunPreviewStep.swift"] {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: "FirstRunBuild") == [], "\(file)")
        }
    }
}
