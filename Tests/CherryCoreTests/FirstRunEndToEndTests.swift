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
        // Fake time moves on its own every time the generation looks at the folder, whether or not anyone reads the events.
        let clock = TickingClock(step: 2)
        let started = clock.now()
        let driver = FakePreviewDriver(runs: [.init(titles: titles, ends: true)])
        let provider = try #require(saved.provider.flatMap(AgentProvider.init(rawValue:)))
        let generation = PreviewGeneration(
            driver: driver, folder: folder,
            prompt: previewPrompt(idea: saved.idea, kind: previewKindText(saved.kind), look: previewLookText(saved.look)),
            model: previewModel(for: provider), effort: .medium, clock: clock)
        let log = EventLog(generation.events, clock: clock)
        defer { log.stop() }
        await generation.start()
        let expected = titles.enumerated().map { PreviewEvent.screenReady(index: $0.offset + 1, title: $0.element) } + [.finished]
        try #require(await log.wait(for: expected.count) == expected)
        // `.finished` arrived, and it arrived before 15 minutes of fake time had passed.
        let finishedAt = try #require(log.times.last)
        #expect(finishedAt.timeIntervalSince(started) < 15 * 60)
        #expect(clock.ticks > 0)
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
        let log = EventLog(generation.events)
        defer { log.stop() }
        await generation.start()
        // Only the screen the change rewrote is reported; the copied ones stay as they were.
        let edited: [PreviewEvent] = [.screenReady(index: 2, title: changed[1]), .finished]
        let events = await log.wait(for: edited.count)
        try #require(events == edited)
        var outcome: PreviewEditOutcome?
        for event in events where outcome == nil {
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
        let firstLog = EventLog(interrupted.events)
        defer { firstLog.stop() }
        await interrupted.start()
        try #require(await firstLog.wait(for: 1) == [.screenReady(index: 1, title: titles[0])])
        await interrupted.cancel() // the app quits
        try #require(await firstLog.wait(for: 2) == [.screenReady(index: 1, title: titles[0]), .cancelled])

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
        let log = EventLog(retry.events)
        defer { log.stop() }
        await retry.retry()
        try #require(await log.wait(for: 3) == [
            .screenReady(index: 2, title: titles[1]), .screenReady(index: 3, title: titles[2]), .finished,
        ])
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
        let visibility = ["gh", "repo", "view", repoName, "--json", "visibility", "-q", ".visibility"]
        let branch = ["gh", "api", "repos/\(repoName)", "--jq", ".default_branch"]
        let firstScript: [([String], CommandResult)] = [
            (["gh", "api", "user", "--jq", ".login"], ok("ana\n")),
            (["gh", "repo", "list", "ana", "--limit", "4000", "--json", "name", "--jq", ".[].name"], ok("outra-ideia\n")),
            // The name is free, the create works, then GitHub says it is private.
            (visibility, notFound),
            (["gh", "repo", "create", repoName, "--private"], ok()),
            (visibility, ok("PRIVATE\n")),
            (branch, ok("main\n")),
        ]
        let runner = FakeRunner(firstScript)
        let store = FirstRunStore(folder: support)
        let state = try #require(store.load())
        let owner = try buildForRealOwner(runner: runner)
        let plan = buildForRealPlan(state: state, owner: owner, taken: try buildForRealTaken(owner: owner, runner: runner))
        #expect(plan.repo == repoName)
        let repo = try runBuildForReal(plan: plan, store: store, runner: runner, now: noon)
        #expect(repo.fullName == repoName && repo.isPrivate)
        // Exactly the planned commands, in order: the private create, then the PRIVATE read. Nothing else ran.
        #expect(runner.commands == firstScript.map(\.0))
        #expect(runner.unexpected == [])
        #expect(runner.left == [])
        let saved = try #require(FirstRunStore(folder: support).load())
        #expect(saved.repo == repoName && saved.repoCreatedByUs)

        // Another try after the app opens again: a new store, and the saved repository is only checked.
        let againScript: [([String], CommandResult)] = [(visibility, ok("PRIVATE\n")), (branch, ok("main\n"))]
        let again = FakeRunner(againScript)
        let reopened = FirstRunStore(folder: support)
        let retryPlan = buildForRealPlan(state: try #require(reopened.load()), owner: "ana", taken: ["como-uber-mas-para-cavalos"])
        let same = try runBuildForReal(plan: retryPlan, store: reopened, runner: again, now: noon)
        #expect(same.fullName == repoName)
        #expect(again.commands == againScript.map(\.0)) // no create
        #expect(again.unexpected == [])
        #expect(again.left == [])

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

        // Both runs ran only the scripted GitHub repository commands above, so nothing created or started a card.
        for command in runner.commands + again.commands {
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
    let log = EventLog(generation.events)
    defer { log.stop() }
    await generation.start()
    let expected = titles.enumerated().map { PreviewEvent.screenReady(index: $0.offset + 1, title: $0.element) } + [.finished]
    try #require(await log.wait(for: expected.count) == expected)
    #expect(history.currentScreens.map(\.title) == titles)
    return history
}

/// Reads a generation's events in its own task, with the fake time each one arrived at. Every wait has a real-time bound, so
/// an event that never comes fails the test instead of hanging it.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [PreviewEvent] = []
    private var _times: [Date] = []
    private var reader: Task<Void, Never>?

    init(_ stream: AsyncStream<PreviewEvent>, clock: (any PreviewClock)? = nil) {
        reader = Task { [weak self] in
            for await event in stream {
                let at = clock?.now() ?? noon
                self?.lock.withLock {
                    self?._events.append(event)
                    self?._times.append(at)
                }
            }
        }
    }

    var events: [PreviewEvent] { lock.withLock { _events } }
    var times: [Date] { lock.withLock { _times } }

    /// The first `count` events, or fewer when they have not all come within `seconds` of real time: only a ceiling, long
    /// enough for a slow machine running the whole suite at once. Stops early on a
    /// failure or a cancel that was not asked for, so the caller's comparison fails at once.
    func wait(for count: Int, seconds: Double = 60) async -> [PreviewEvent] {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline {
            let seen = events
            if seen.count >= count { return Array(seen.prefix(count)) }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return events
    }

    func stop() { reader?.cancel() }
}

/// A fake clock that moves `step` seconds every time the generation waits to look at the folder again, so fake time passes
/// on its own while the AI works, as on a real Mac.
private final class TickingClock: PreviewClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = noon
    private var _ticks = 0
    private let step: TimeInterval

    init(step: TimeInterval) { self.step = step }

    var ticks: Int { lock.withLock { _ticks } }
    func now() -> Date { lock.withLock { current } }
    func sleep() async {
        try? await Task.sleep(nanoseconds: 2_000_000)
        lock.withLock {
            current += step
            _ticks += 1
        }
    }
}

/// Answers only the commands in its script, in order. Any other command, or one out of order, is recorded as unexpected
/// and fails, so nothing the test did not plan for can pass as a success.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [([String], CommandResult)]
    private var _commands: [[String]] = []
    private var _unexpected: [[String]] = []
    init(_ script: [([String], CommandResult)]) { self.script = script }
    var commands: [[String]] { lock.withLock { _commands } }
    var unexpected: [[String]] { lock.withLock { _unexpected } }
    /// Script entries never run.
    var left: [[String]] { lock.withLock { script.map(\.0) } }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        lock.withLock {
            _commands.append(args)
            guard let next = script.first, next.0 == args else {
                _unexpected.append(args)
                return CommandResult(status: 1, out: "", err: "unexpected command")
            }
            script.removeFirst()
            return next.1
        }
    }
}

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private let notFound = CommandResult(status: 1, out: "",
                                     err: "GraphQL: Could not resolve to a Repository with the name 'ana/como-uber-mas-para-cavalos'. (repository)")
