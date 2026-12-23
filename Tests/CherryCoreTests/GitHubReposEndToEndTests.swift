import Foundation
import Testing
@testable import CherryCore

@Suite struct GitHubReposEndToEndTests {
    @Test("S1 buscar e adicionar dois repos mostra ambos no hover")
    func addProjectAndShowRepos() throws {
        let fixture = try GitHubRepoFixture()
        let result = loadGitHubRepos(tools: fixture.tools, runner: fixture.runner)
        guard case .repos(let repos) = result else {
            Issue.record("Expected the fake GitHub response, got \(result)")
            return
        }
        #expect(Set(repos.map(\.owner)) == ["owner", "moss", "reed"])
        let selected = filterGitHubRepos(repos, query: "CATALOG")
        let names = ["moss/catalog-tools", "owner/catalog"]
        #expect(selected.map(\.fullName) == names)

        let (prepared, settings) = try project(from: selected)
        let added = try #require(settings.step9?.added)
        #expect(added.repos.keys.sorted() == names)
        #expect(added.repos.values.allSatisfy { $0.localPath.isEmpty })
        #expect(prepared.steps.map(\.kind) == [.settings, .vault, .t3Workspace, .dispatcher, .onboardingCards, .starterNote])

        let saved = try reload(settings, in: fixture.root)
        #expect(hoverRepos(saved).map(\.name) == names)
        #expect(hoverRepos(saved).map(\.url.absoluteString) == names.map { "https://github.com/\($0)" })
    }

    @Test("S2 migrar projects.json mostra o repo e preserva a pasta local")
    func migrateLegacyProject() throws {
        let fixture = try GitHubRepoFixture()
        let checkout = fixture.root.appendingPathComponent("legacy checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        let file = checkout.appendingPathComponent("draft.txt")
        let contents = Data("Local draft\n".utf8)
        try contents.write(to: file)
        let pick = ResolvedPick(provider: "codex", model: "fixture")
        let legacy = AddedRepo(business: "garden", t3Project: "workspace", localPath: checkout.path,
                               baseBranch: "main", requireCi: false, builder: pick, verifier: pick)
        var step = ProjectStep9()
        step.added = AddedProject(business: "garden", wip: 1, repos: ["owner/x": legacy])
        var settings = ProjectSettings(stages: [.prod])
        settings.step9 = step
        let loaded = try reload(settings, in: fixture.root)
        #expect(loaded.step9?.githubRepos == nil)

        let migration = migrateAllProjects(projects: ["Garden": loaded], added: [:], configRepos: [:],
                                           businessOf: { _ in "garden" }, now: noon)
        #expect(migration.changed)
        let migrated = try #require(migration.projects["Garden"])
        let saved = try reload(migrated, in: fixture.root)
        #expect(hoverRepos(saved).map(\.name) == ["owner/x"])
        #expect(saved.step9?.added?.repos["owner/x"]?.localPath == checkout.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: checkout.path) == ["draft.txt"])
        #expect(try Data(contentsOf: file) == contents)
    }

    @Test("S4 entrevista usa o clone do projeto e apaga a pasta ao terminar")
    func interviewCloneLifecycle() async throws {
        let fixture = try GitHubRepoFixture()
        try fixture.seed()
        let result = loadGitHubRepos(tools: fixture.tools, runner: fixture.runner)
        guard case .repos(let repos) = result else { throw FixtureError.command("\(result)") }
        let (_, settings) = try project(from: filterGitHubRepos(repos, query: "owner/catalog"))
        let step = try #require(reload(settings, in: fixture.root).step9)
        #expect(step.added?.repos["owner/catalog"]?.localPath == "")
        let projectRepos = sessionCloneRepos(step: step)
        #expect(projectRepos == ["owner/catalog"])
        let start = try #require(sessionCloneEvent(for: .interviewStarted("draft-1", projectRepos)))
        let session = fixture.sessionRunner
        let started = await session.run(sessionCloneActions(event: start, root: fixture.clones))
        let clone = try #require(started.paths.first?.path)
        #expect(started.paths.map(\.repo) == projectRepos)
        #expect(clone.lastPathComponent == "cf-interview-draft-1-owner-catalog")
        #expect(try String(contentsOf: clone.appendingPathComponent("README.md"), encoding: .utf8) == "Initial checkout\n")
        let prompt = interviewerPrompt(project: "Garden", description: "Add plant labels", attachments: [], repos: [],
                                       history: "", clonePaths: started.paths)
        #expect(prompt.contains(clone.path))

        let end = sessionCloneEvents(for: .draftDiscarded("draft-1"))
            .flatMap { sessionCloneActions(event: $0, root: fixture.clones, previousRepos: projectRepos) }
        let finished = await session.run(end)
        #expect(finished.removals.contains(.removed(path: clone.path)))
        #expect(!FileManager.default.fileExists(atPath: clone.path))
    }

    @Test("S4 varredura mantém o clone de tarefa ativa")
    func launchSweepKeepsTaskClone() async throws {
        let fixture = try GitHubRepoFixture()
        try fixture.seed()
        let task = createClone(kind: .task(card: "T1"), repo: "owner/x", root: fixture.clones, tools: fixture.tools)
        guard case .created(let taskPath) = task else { throw FixtureError.command("\(task)") }
        let session = fixture.sessionRunner
        let event = try #require(sessionCloneEvent(for: .chatOpened("old", ["owner/x"])))
        let leftover = await session.run(sessionCloneActions(event: event, root: fixture.clones))
        let chatPath = try #require(leftover.paths.first?.path)
        #expect(chatPath.lastPathComponent == "cf-chat-old-owner-x")
        #expect(FileManager.default.fileExists(atPath: chatPath.path))
        #expect(try fixture.git(["status", "--porcelain"], at: taskPath).isEmpty)

        let open = openSessionKeys(drafts: [], conversations: [])
        let sweep = await session.run(sessionCloneActions(event: .appLaunched(open: open), root: fixture.clones))
        #expect(sweep.removals == [.removed(path: chatPath.path)])
        #expect(!FileManager.default.fileExists(atPath: chatPath.path))
        #expect(try fixture.git(["status", "--porcelain"], at: taskPath).isEmpty)
    }

    @Test("S5 remover repo com dois cards grava avisos e a pausa para o kit")
    func removeRepoWithOpenCards() throws {
        let fixture = try GitHubRepoFixture()
        let repo = "owner/x"
        let board = buildSnapshot(trello: [
            TrelloList(name: "Ready", cards: [card("T1", "[Garden] Plant labels", desc: "Repo: owner/x"),
                                             card("T2", "[Garden] Watering", desc: "Repo: OWNER/x")]),
            TrelloList(name: "Done", cards: [card("T3", "[Garden] Seed tray", desc: "Repo: owner/x")])
        ], dispatcher: DispatcherData(), t3: nil, now: noon)
        let opened = openCards(of: repo, cards: board.tasks)
        #expect(repoRemovalAlert(repo: repo, openCards: opened)?.message == "2 open cards use owner/x")

        var step = ProjectStep9()
        step.githubRepos = [repo]
        try step.applyRepoRemoval(repo, actions: repoRemovalActions(repo: repo, project: "Garden", openCards: opened, now: noon))
        var settings = ProjectSettings(stages: [.prod])
        settings.step9 = step
        let saved = try reload(settings, in: fixture.root)
        let persisted = try #require(saved.step9)
        #expect(hoverRepos(saved).isEmpty)
        #expect(persisted.removedRepos == [repo: noon])
        let note = repoRemovedNote(repo: repo, project: "Garden")
        #expect(persisted.pendingRepoRemovalNotices == [
            RepoRemovalNotice(card: "id-T1", text: note), RepoRemovalNotice(card: "id-T2", text: note)
        ])

        let overrides = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": persisted], vaultFolders: [:],
                                            configRepos: [repo], businessOf: { _ in "garden" })
        let file = fixture.root.appendingPathComponent("dispatcher-overrides.json")
        try JSONEncoder().encode(overrides).write(to: file)
        let fixtureFile = packageRoot.appendingPathComponent("kits/task-clone/fixtures/removed-override.json")
        let expected = try JSONDecoder().decode(DispatcherOverrides.self, from: Data(contentsOf: fixtureFile))
        let actual = try JSONDecoder().decode(DispatcherOverrides.self, from: Data(contentsOf: file))
        #expect(actual == expected)
    }
}

private func project(from repos: [GitHubRepo]) throws -> ((sheet: ProjectSheet, steps: [SetupStep]), ProjectSettings) {
    let prepared = try addProjectSheet(from: repos, project: "Garden")
    var step = ProjectStep9()
    step.added = addedProject(from: prepared.sheet, settings: AppSettings(), configPicks: [:])
    step.githubRepos = githubReposToSave(from: prepared.sheet, keeping: [])
    var settings = ProjectSettings(stages: [.prod])
    settings.step9 = step
    return (prepared, settings)
}

private func reload(_ settings: ProjectSettings, in root: URL) throws -> ProjectSettings {
    let file = root.appendingPathComponent("projects.json")
    var book = ProjectBook()
    book.projects["Garden"] = settings
    try JSONEncoder().encode(book).write(to: file)
    let saved = try JSONDecoder().decode(ProjectBook.self, from: Data(contentsOf: file))
    return try #require(saved.projects["Garden"])
}

private func hoverRepos(_ settings: ProjectSettings) -> [HoverCardRepoLink] {
    projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: false,
                     repos: settings.step9?.githubRepos ?? []).facts.flatMap(\.repoLinks)
}

private enum FixtureError: Error {
    case command(String)
}

private final class GitHubRepoFixture {
    let root: URL
    let runner = ProcessRunner(environment: [
        "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ALLOW_PROTOCOL": "file"
    ])
    var tools: ToolPaths { ToolPaths(roots: [root.path, "/usr/bin"]) }
    var clones: URL { root.appendingPathComponent("clones", isDirectory: true) }
    var sessionRunner: SessionCloneRunner { SessionCloneRunner(root: clones, tools: tools, cleanupRunner: runner) }

    init() throws {
        let files = FileManager.default
        root = files.temporaryDirectory.appendingPathComponent("repo-e2e-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        do {
            let fake = root.appendingPathComponent("gh")
            try files.copyItem(at: packageRoot.appendingPathComponent("kits/task-clone/fixtures/fake-gh.sh"), to: fake)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
            try files.createSymbolicLink(at: root.appendingPathComponent("git"), withDestinationURL: fake)
        } catch {
            try? files.removeItem(at: root)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func seed() throws {
        let result = runner.run([root.appendingPathComponent("gh").path, "seed", "fixture"], in: root)
        try #require(result.status == 0, Comment(rawValue: result.err))
    }

    func git(_ args: [String], at dir: URL) throws -> String {
        let result = runner.run(["/usr/bin/git"] + args, in: dir)
        try #require(result.status == 0, Comment(rawValue: result.err))
        return result.out
    }
}
