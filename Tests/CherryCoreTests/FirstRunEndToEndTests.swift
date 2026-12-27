import Foundation
import Testing
@testable import CherryCore

// CF-604: the first run from start to end on CherryCore, with a fake AI (FakePreviewDriver), a fake clock, a fake shell and
// temporary folders. Nothing reaches the network or an account. Every idea, screen, account and repository is invented.

@Suite struct FirstRunEndToEndTests {
    @Test("S1 conta nova: da ideia à prévia, com 3 telas antes de 15 minutos")
    func ideaToPreview() async throws {
        let support = try supportFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        let store = FirstRunStore(folder: support)

        // A new Mac: no dispatcher, no projects, nothing saved.
        #expect(firstRunLaunch(arguments: [], dispatcherInstalled: false, hasProjects: false, state: store.load()) == .open(.idea))

        // Every answer is saved as it is given, the way the screens save it.
        var state = FirstRunState(startedAt: noon, updatedAt: noon)
        state.idea = idea
        state.step = .kind
        try store.save(state)
        state.kind = .phone
        state.step = .look
        try store.save(state)
        state.look = "colorful"
        state.step = .ai
        try store.save(state)

        // ChatGPT is already connected (a fake state): it comes first, ready, and picking it moves on.
        let choices = firstRunAIChoices(states: [.codex: .connected])
        let chatGPT = try #require(choices.first)
        #expect(chatGPT.label == "ChatGPT")
        #expect(chatGPT.ready)
        #expect(firstRunAIMayFinish(open: true, step: FirstRunStore(folder: support).load()?.step))
        state.provider = chatGPT.provider.rawValue
        state.step = .generating
        try store.save(state)
        let saved = try #require(FirstRunStore(folder: support).load())
        #expect(saved == state)
        #expect(saved.step == .generating)

        // The preview step starts the first version and the fake AI writes 3 valid screens into it.
        var history = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
        #expect(previewResume(state: saved, history: history) == .startGeneration)
        let folder = try history.change()
        #expect(folder.lastPathComponent == "v1")
        let clock = FakePreviewClock()
        let started = clock.now()
        let driver = FakePreviewDriver(runs: [.init(titles: titles, ends: true)])
        let provider = try #require(saved.provider.flatMap(AgentProvider.init(rawValue:)))
        let generation = PreviewGeneration(
            driver: driver, folder: folder,
            prompt: previewPrompt(idea: saved.idea, kind: previewKindText(saved.kind), look: previewLookText(saved.look)),
            model: previewModel(for: provider), effort: .medium, clock: clock)
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        var ready: [PreviewEvent] = []
        for _ in titles.indices {
            let event = await events.next()
            ready.append(try #require(event))
            // Each screen takes the fake AI two minutes.
            clock.advance(by: 2 * 60)
        }
        #expect(ready == titles.enumerated().map { .screenReady(index: $0.offset + 1, title: $0.element) })
        #expect(await events.next() == .finished)
        #expect(clock.now().timeIntervalSince(started) < 15 * 60)
        #expect(driver.cwds == [folder])
        #expect(driver.prompts.first?.contains(idea) == true)
        #expect(await generation.outsideWrites == [])

        state.step = .preview
        try store.save(state)
        #expect(history.currentScreens.map(\.title) == titles)

        // The preview opens its own 3 screens and never the web.
        for screen in history.currentScreens {
            #expect(previewNavigationAllowed(folder.appendingPathComponent(screen.file), versionFolder: folder), "\(screen.file)")
        }
        #expect(!previewNavigationAllowed(try #require(URL(string: "https://exemplo.invalid/cavalos")), versionFolder: folder))

        // No first-run screen shows a technical word.
        for table in ["FirstRun", "FirstRunAI", "FirstRunPreview"] {
            let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/\(table).xcstrings"))
            #expect(technicalWordsInCatalog(data) == [:], "\(table)")
        }
    }

    @Test("S2 mudar e desfazer, e a reabertura volta à v1")
    func changeAndUndo() async throws {
        let support = try supportFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        let store = FirstRunStore(folder: support)
        try store.save(answered(step: .preview))
        var history = try await readyPreview(support: support)
        #expect(history.current == "v1")

        // Change: the AI edits a draft copy, which becomes v2 only once it passes the check.
        let draft = try previewBeginEdit(history: history)
        let changed = ["Início", "Mapa de cavalos", "Corrida"]
        let driver = FakePreviewDriver(runs: [.init(titles: changed, ends: true)])
        let generation = PreviewGeneration(driver: driver, folder: draft, prompt: previewChangePrompt(request: "Mostre um mapa"),
                                           model: "default", effort: .medium, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        var outcome: PreviewEditOutcome?
        while outcome == nil, let event = await events.next() {
            outcome = previewEndEdit(event, draft: draft, history: &history)
        }
        #expect(outcome == .applied(version: "v2"))
        #expect(history.versions == ["v1", "v2"])
        #expect(history.current == "v2")
        #expect(history.currentScreens.map(\.title) == changed)

        try history.undo()
        #expect(history.current == "v1")
        #expect(history.currentScreens.map(\.title) == titles)

        // The app is opened again: a new store and a history read from disk.
        let reopened = FirstRunStore(folder: support).load()
        let reread = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
        #expect(reread.current == "v1")
        #expect(reread.currentScreens.map(\.title) == titles)
        #expect(firstRunLaunch(arguments: [], dispatcherInstalled: false, hasProjects: false, state: reopened) == .overviewIdea)
        #expect(previewResume(state: reopened, history: reread) == .showPreview(version: "v1"))
    }

    @Test("S3 retomar: o passo e as respostas voltam, e a geração interrompida continua sem perder telas")
    func resume() async throws {
        let support = try supportFolder()
        defer { try? FileManager.default.removeItem(at: support) }

        // Saved on the look step, then the app quits.
        var atLook = FirstRunState(step: .look, idea: idea, kind: .phone, startedAt: noon, updatedAt: noon)
        try FirstRunStore(folder: support).save(atLook)
        let reread = try #require(FirstRunStore(folder: support).load())
        #expect(reread == atLook)
        #expect(reread.step == .look && reread.idea == idea && reread.kind == .phone)
        #expect(firstRunLaunch(arguments: [], dispatcherInstalled: false, hasProjects: false, state: reread) == .open(.look))
        #expect(firstRunLaunch(arguments: [], dispatcherInstalled: true, hasProjects: false, state: reread) == .overviewContinue)

        // The rest of the answers, then a generation that quits after one screen.
        atLook.look = "nature"
        atLook.provider = AgentProvider.codex.rawValue
        atLook.step = .generating
        try FirstRunStore(folder: support).save(atLook)
        var history = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
        let folder = try history.change()
        let first = FakePreviewDriver(runs: [.init(titles: titles, ends: false, write: [1])])
        let interrupted = PreviewGeneration(driver: first, folder: folder, prompt: "faça", model: "default", effort: .medium,
                                            clock: FakePreviewClock())
        var firstEvents = interrupted.events.makeAsyncIterator()
        await interrupted.start()
        #expect(await firstEvents.next() == .screenReady(index: 1, title: titles[0]))
        await interrupted.cancel() // the app quits
        #expect(await firstEvents.next() == .cancelled)

        // Opened again: a new store and history read from disk say to retry v1, keeping the screen made.
        let reopened = try #require(FirstRunStore(folder: support).load())
        #expect(reopened.step == .generating)
        let rereadHistory = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
        let resume = previewResume(state: reopened, history: rereadHistory)
        #expect(resume == .retryGeneration(version: "v1", readyScreens: [PreviewScreen(file: "tela-01.html", title: titles[0])]))
        guard case .retryGeneration(let version, _) = resume else { return }

        let again = FakePreviewDriver(runs: [.init(titles: titles, ends: true, write: [2, 3])])
        let retry = PreviewGeneration(driver: again, folder: rereadHistory.folder(of: version), prompt: "faça", model: "default",
                                      effort: .medium, clock: FakePreviewClock())
        var events = retry.events.makeAsyncIterator()
        await retry.retry()
        #expect(await events.next() == .screenReady(index: 2, title: titles[1]))
        #expect(await events.next() == .screenReady(index: 3, title: titles[2]))
        #expect(await events.next() == .finished)
        #expect(again.prompts.first?.contains("tela-01.html") == true)
        #expect(rereadHistory.currentScreens.map(\.title) == titles)
    }

    @Test("S4 construir de verdade: repositório privado, retomada sem segundo create, e nenhum card")
    func buildForReal() async throws {
        let support = try supportFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        try FirstRunStore(folder: support).save(answered(step: .preview))
        let history = try await readyPreview(support: support)
        #expect(canBuildForReal(dispatcherInstalled: true))

        let repoName = "ana/como-uber-mas-para-cavalos"
        let runner = FakeRunner([
            (["gh", "api", "user"], [ok("ana\n")]),
            (["gh", "repo", "list"], [ok("outra-ideia\n")]),
            // The name is free, then after the create GitHub says it is private.
            (["gh", "repo", "view"], [notFound, ok("PRIVATE\n")]),
            (["gh", "api", "repos/"], [ok("main\n")]),
        ])
        let store = FirstRunStore(folder: support)
        let state = try #require(store.load())
        let owner = try buildForRealOwner(runner: runner)
        let plan = buildForRealPlan(state: state, owner: owner, taken: try buildForRealTaken(owner: owner, runner: runner))
        #expect(plan.repo == repoName)
        let repo = try runBuildForReal(plan: plan, store: store, runner: runner, now: noon)
        #expect(repo.fullName == repoName && repo.isPrivate)
        #expect(runner.commands.contains(["gh", "repo", "create", repoName, "--private"]))
        let create = try #require(runner.commands.firstIndex(of: ["gh", "repo", "create", repoName, "--private"]))
        #expect(runner.commands[(create + 1)...].first == ["gh", "repo", "view", repoName, "--json", "visibility", "-q", ".visibility"])
        let saved = try #require(FirstRunStore(folder: support).load())
        #expect(saved.repo == repoName && saved.repoCreatedByUs)

        // Another try after the app opens again: a new store, and the saved repository is only checked.
        let again = FakeRunner([(["gh", "repo", "view"], [ok("PRIVATE\n")]), (["gh", "api", "repos/"], [ok("main\n")])])
        let reopened = FirstRunStore(folder: support)
        let retryPlan = buildForRealPlan(state: try #require(reopened.load()), owner: "ana", taken: ["como-uber-mas-para-cavalos"])
        let same = try runBuildForReal(plan: retryPlan, store: reopened, runner: again, now: noon)
        #expect(same.fullName == repoName)
        #expect(!again.ran(["gh", "repo", "create"]))

        // New Feature starts with the idea and the preview's screens attached.
        #expect(plan.featureDescription.hasPrefix(idea))
        #expect(plan.featureDescription.contains("The attached preview shows the screens."))
        let version = try #require(history.saved ?? history.current)
        let folder = history.folder(of: version)
        let files = try previewScreens(in: folder).map { screen in
            let url = folder.appendingPathComponent(screen.file)
            let bytes = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)
            return FeatureFile(name: screen.file, path: url.path, bytes: bytes.int64Value, addedAt: noon)
        }
        var feature = FeatureDraft(id: "f-cavalos", project: plan.project, description: plan.featureDescription, at: noon)
        for file in files {
            let attached = feature.attach(file, now: noon)
            #expect(attached)
        }
        #expect(feature.files.map(\.name) == ["tela-01.html", "tela-02.html", "tela-03.html"])
        #expect(buildForRealFeatureReusable(feature, saved: "f-cavalos", project: plan.project, description: plan.featureDescription,
                                            files: files))

        // Only GitHub's repository commands ran: nothing creates or starts a card.
        for command in runner.commands + again.commands {
            #expect(command.first == "gh", "\(command)")
            #expect(command.count > 1 && ["repo", "api"].contains(command[1]), "\(command)")
            let joined = command.joined(separator: " ").lowercased()
            for word in ["card", "task", "trello", "issue", "pr ", "dispatch", "cherry-flow"] {
                #expect(!joined.contains(word), "\(command)")
            }
        }
    }

    @Test("S5 abertura normal: Mac com dispatcher não abre a primeira execução, e sem dispatcher não há construir de verdade")
    func normalLaunch() {
        #expect(firstRunLaunch(arguments: [], dispatcherInstalled: true, hasProjects: false, state: nil) == FirstRunLaunch.none)
        #expect(firstRunLaunch(arguments: [], dispatcherInstalled: true, hasProjects: true, state: nil) == FirstRunLaunch.none)
        #expect(canBuildForReal(dispatcherInstalled: false) == false)
        #expect(buildForRealButtonShown(dispatcherInstalled: false, onCherry: true) == false)
    }
}

// MARK: Helpers

private let idea = "Como Uber, mas para cavalos"
private let titles = ["Início", "Escolha o cavalo", "Corrida"]

private func supportFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("first-run-e2e-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Every answer given, ChatGPT picked, at `step`.
private func answered(step: FirstRunStep) -> FirstRunState {
    FirstRunState(step: step, idea: idea, kind: .phone, look: "colorful", provider: AgentProvider.codex.rawValue,
                  startedAt: noon, updatedAt: noon)
}

/// A preview with its first version written by the fake AI, as S1 leaves it.
private func readyPreview(support: URL) async throws -> PreviewHistory {
    var history = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
    let folder = try history.change()
    let generation = PreviewGeneration(driver: FakePreviewDriver(runs: [.init(titles: titles, ends: true)]), folder: folder,
                                       prompt: "faça", model: "default", effort: .medium, clock: FakePreviewClock())
    var events = generation.events.makeAsyncIterator()
    await generation.start()
    while let event = await events.next() {
        if event == .finished { break }
        guard case .screenReady = event else { throw PreviewSetupFailed(event: event) }
    }
    #expect(history.currentScreens.map(\.title) == titles)
    return history
}

private struct PreviewSetupFailed: Error { let event: PreviewEvent }

/// Answers each command with the next result queued for the first matching prefix; the last result repeats.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var rules: [([String], [CommandResult])]
    private var _commands: [[String]] = []
    init(_ rules: [([String], [CommandResult])]) { self.rules = rules }
    var commands: [[String]] { lock.withLock { _commands } }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        lock.withLock {
            _commands.append(args)
            guard let i = rules.firstIndex(where: { rule in
                args.count >= rule.0.count && zip(args, rule.0).allSatisfy { $0.hasPrefix($1) && ($0 == $1 || $1.hasSuffix("/")) }
            }) else { return CommandResult(status: 0, out: "", err: "") }
            let results = rules[i].1
            if results.count > 1 { rules[i].1.removeFirst() }
            return results[0]
        }
    }
    func ran(_ prefix: [String]) -> Bool { commands.contains { $0.starts(with: prefix) } }
}

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private let notFound = CommandResult(status: 1, out: "",
                                     err: "GraphQL: Could not resolve to a Repository with the name 'ana/como-uber-mas-para-cavalos'. (repository)")
