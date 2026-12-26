import Foundation
import Testing
@testable import CherryCore

// CF-602: what the clickable preview may open, and where the preview step picks up when the app opens again (S2, S3).
// Every idea and screen here is invented; nothing reaches the network.

@Suite struct PreviewNavigationTests {
    // MARK: previewNavigationAllowed

    @Test("CF-602 a screen inside the version folder and about:blank are allowed")
    func allowsScreensInsideTheVersion() throws {
        let (base, v1) = try versions()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(previewNavigationAllowed(v1.appendingPathComponent("tela-02.html"), versionFolder: v1))
        #expect(previewNavigationAllowed(try #require(URL(string: v1.appendingPathComponent("tela-02.html").absoluteString + "#topo")), versionFolder: v1))
        #expect(previewNavigationAllowed(try #require(URL(string: "about:blank")), versionFolder: v1))
    }

    @Test("CF-602 the web, data, javascript and other schemes are refused")
    func refusesOtherSchemes() throws {
        let (base, v1) = try versions()
        defer { try? FileManager.default.removeItem(at: base) }
        for text in ["https://exemplo.com", "http://exemplo.com/tela-02.html", "data:text/html,<h1>oi</h1>", "javascript:alert(1)",
                     "ftp://exemplo.com/tela-02.html", "about:config", "mailto:maria@exemplo.invalid"] {
            let url = try #require(URL(string: text))
            #expect(!previewNavigationAllowed(url, versionFolder: v1), "\(text)")
        }
    }

    @Test("CF-602 a path that leaves the folder, another version and an outside link are refused")
    func refusesPathsOutsideTheVersion() throws {
        let (base, v1) = try versions()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = v1.deletingLastPathComponent()
        let other = root.appendingPathComponent("outra", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("<p>fora</p>".utf8).write(to: other.appendingPathComponent("tela.html"))
        let escape = try #require(URL(string: v1.absoluteString + "../outra/tela.html"))
        #expect(!previewNavigationAllowed(escape, versionFolder: v1))
        #expect(!previewNavigationAllowed(root.appendingPathComponent("v2/tela-01.html"), versionFolder: v1))
        // A link inside the folder that points outside it.
        let link = v1.appendingPathComponent("tela-05.html")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other.appendingPathComponent("tela.html"))
        #expect(!previewNavigationAllowed(link, versionFolder: v1))
        // The folder itself, a missing file and a folder whose name only starts the same are not screens.
        #expect(!previewNavigationAllowed(v1, versionFolder: v1))
        #expect(!previewNavigationAllowed(v1.appendingPathComponent("tela-06.html"), versionFolder: v1))
        let lookalike = root.appendingPathComponent("v1-copia", isDirectory: true)
        try FileManager.default.createDirectory(at: lookalike, withIntermediateDirectories: true)
        try Data("<p>copia</p>".utf8).write(to: lookalike.appendingPathComponent("tela-01.html"))
        #expect(!previewNavigationAllowed(lookalike.appendingPathComponent("tela-01.html"), versionFolder: v1))
    }

    @Test("CF-602 the offline rules block every load, then let only local content through, one plain rule per scheme")
    func offlineRules() throws {
        let rules = try #require(try JSONSerialization.jsonObject(with: Data(previewOfflineRules.utf8)) as? [[String: [String: String]]])
        #expect(rules.first?["trigger"]?["url-filter"] == ".*")
        #expect(rules.first?["action"]?["type"] == "block")
        let allows = rules.dropFirst()
        #expect(allows.allSatisfy { $0["action"]?["type"] == "ignore-previous-rules" })
        let filters = allows.compactMap { $0["trigger"]?["url-filter"] }
        #expect(filters == ["^file:", "^about:", "^data:", "^blob:"])
        // WebKit's url-filter has no alternation or groups.
        #expect(rules.compactMap { $0["trigger"]?["url-filter"] }.allSatisfy { !$0.contains("|") && !$0.contains("(") })
        func passes(_ url: String) -> Bool {
            filters.contains { url.range(of: $0, options: .regularExpression) != nil }
        }
        #expect(passes("file:///tmp/v1/tela-01.html"))
        #expect(passes("about:blank"))
        #expect(passes("data:image/png;base64,AAAA"))
        for remote in ["https://exemplo.com/a.png", "http://exemplo.com/app.js", "wss://exemplo.com/socket", "//exemplo.com/a.css"] {
            #expect(!passes(remote), "\(remote)")
        }
    }

    // MARK: previewResume

    @Test("CF-602 S3 a generation left half done is retried with its ready screens, read back from new stores")
    func resumeRetriesGeneration() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        try FirstRunStore(folder: support).save(FirstRunState(step: .generating, idea: "Como Uber, mas para cavalos", kind: .phone,
                                                              look: "light", provider: "claudeAgent", startedAt: noon, updatedAt: noon))
        var history = PreviewHistory(root: PreviewHistory.folder(support: support))
        let v1 = try history.change()
        try writeScreens(["Início", "Cavalos perto", "Corrida"], ready: [1, 2], in: v1)

        let state = FirstRunStore(folder: support).load()
        let reread = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
        let ready = [PreviewScreen(file: "tela-01.html", title: "Início"), PreviewScreen(file: "tela-02.html", title: "Cavalos perto")]
        #expect(previewResume(state: state, history: reread) == .retryGeneration(version: "v1", readyScreens: ready))
    }

    @Test("CF-602 S2 the preview opens at the current version")
    func resumeShowsPreview() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        try FirstRunStore(folder: support).save(FirstRunState(step: .preview, idea: "Como Uber, mas para cavalos", startedAt: noon, updatedAt: noon))
        var history = PreviewHistory(root: PreviewHistory.folder(support: support))
        try writeScreens(["Início", "Cavalos perto", "Corrida"], ready: [1, 2, 3], in: try history.change())
        try history.change()
        try history.undo()

        let reread = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
        #expect(previewResume(state: FirstRunStore(folder: support).load(), history: reread) == .showPreview(version: "v1"))
    }

    @Test("CF-602 with no history the generation starts")
    func resumeStartsWithoutHistory() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let generating = FirstRunState(step: .generating, idea: "Como Uber, mas para cavalos", startedAt: noon, updatedAt: noon)
        let empty = try PreviewHistory.load(root: PreviewHistory.folder(support: support))
        #expect(previewResume(state: generating, history: nil) == .startGeneration)
        #expect(previewResume(state: generating, history: empty) == .startGeneration)
        #expect(previewResume(state: nil, history: nil) == .startGeneration)
        var preview = generating
        preview.step = .preview
        #expect(previewResume(state: preview, history: empty) == .startGeneration)
    }

    // MARK: Generation picked up after reopening

    @Test("CF-602 S3 retry on a new generation goes on in the folder left behind")
    func retryOnANewGeneration() async throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        var history = PreviewHistory(root: PreviewHistory.folder(support: support))
        let v1 = try history.change()
        try writeScreens(["Início", "Cavalos perto", "Corrida"], ready: [1], in: v1)
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Cavalos perto", "Corrida"], ends: true, write: [2, 3])])
        let generation = PreviewGeneration(driver: driver, folder: v1, prompt: "faça", model: "", effort: .medium, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.retry()
        #expect(await events.next() == .screenReady(index: 2, title: "Cavalos perto"))
        #expect(await events.next() == .screenReady(index: 3, title: "Corrida"))
        #expect(await events.next() == .finished)
        #expect(driver.prompts.last?.contains("tela-01.html") == true)
    }

    // MARK: Readiness

    @Test("CF-602 a screen linking to one still being written counts as ready while generating, not in the preview")
    func readinessWhileGenerating() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        var history = PreviewHistory(root: PreviewHistory.folder(support: support))
        let v1 = try history.change()
        try writeScreens(["Início", "Cavalos perto", "Corrida"], ready: [1], in: v1, linkTo: "tela-02.html")
        let first = PreviewScreen(file: "tela-01.html", title: "Início")
        #expect(previewReadyScreens(in: v1) == [first])
        #expect(previewScreens(in: v1) == [])
        #expect(previewEntryScreen(in: v1) == nil)
        let generating = FirstRunState(step: .generating, idea: "Como Uber, mas para cavalos", startedAt: noon, updatedAt: noon)
        #expect(previewResume(state: generating, history: history) == .retryGeneration(version: "v1", readyScreens: [first]))
    }

    @Test("CF-602 the entry screen is the first approved one, never a refused tela-01")
    func entryScreenIsApproved() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        var history = PreviewHistory(root: PreviewHistory.folder(support: support))
        let v1 = try history.change()
        try writeScreens(["Início", "Cavalos perto", "Corrida"], ready: [1, 2, 3], in: v1)
        #expect(previewEntryScreen(in: v1) == PreviewScreen(file: "tela-01.html", title: "Início"))
        try Data(#"<html><body><img src="https://exemplo.com/a.png"></body></html>"#.utf8).write(to: v1.appendingPathComponent("tela-01.html"))
        // Every screen links to tela-01, so none passes now.
        #expect(previewEntryScreen(in: v1) == nil)
    }

    // MARK: Pending change

    @Test("CF-602 S2 a change left unfinished is read back only while its draft is current")
    func pendingChangeRoundTrip() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = PreviewHistory.folder(support: support)
        var history = PreviewHistory(root: root)
        try writeScreens(["Início", "Cavalos perto", "Corrida"], ready: [1, 2, 3], in: try history.change())
        try history.change()
        let pending = PreviewPendingChange(version: "v2", from: "v1", request: "Botão maior")
        try pending.save(root: root)
        let reread = try PreviewHistory.load(root: root)
        #expect(PreviewPendingChange.load(root: root, history: reread) == pending)
        try history.undo()
        #expect(PreviewPendingChange.load(root: root, history: try PreviewHistory.load(root: root)) == nil)
        PreviewPendingChange.clear(root: root)
        #expect(!FileManager.default.fileExists(atPath: PreviewPendingChange.file(root: root).path))
    }

    @Test("CF-602 S2 a change's request is on disk before its draft is current, and nothing stays pending if it fails")
    func pendingBeforeDraft() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let root = PreviewHistory.folder(support: support)
        var history = PreviewHistory(root: root)
        try writeScreens(["Início", "Cavalos perto", "Corrida"], ready: [1, 2, 3], in: try history.change())
        #expect(history.nextVersion == "v2")
        // Reopening between the two writes: the request is saved, history.json still has v1 current, so nothing is pending
        // and the shown version is v1.
        try PreviewPendingChange(version: history.nextVersion, from: "v1", request: "Botão maior").save(root: root)
        let between = try PreviewHistory.load(root: root)
        #expect(between.current == "v1")
        #expect(PreviewPendingChange.load(root: root, history: between) == nil)

        let started = try PreviewPendingChange.begin(request: "Botão maior", history: &history)
        #expect(started.pending == PreviewPendingChange(version: "v2", from: "v1", request: "Botão maior"))
        #expect(started.folder.lastPathComponent == "v2")
        let reread = try PreviewHistory.load(root: root)
        #expect(reread.current == "v2")
        #expect(PreviewPendingChange.load(root: root, history: reread) == started.pending)

        // When the draft cannot be made, the request is cleared again.
        var broken = PreviewHistory(root: root.appendingPathComponent("tela-nao-pasta.html"))
        try Data("x".utf8).write(to: broken.root)
        #expect(throws: (any Error).self) { try PreviewPendingChange.begin(request: "Outra", history: &broken) }
        #expect(!FileManager.default.fileExists(atPath: PreviewPendingChange.file(root: broken.root).path))
    }

    // MARK: PreviewRun

    @MainActor @Test("CF-602 stop waits for a cancel still interrupting the AI before the next run begins")
    func stopWaitsForCancel() async throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let folder = PreviewHistory.folder(support: support).appendingPathComponent("v1", isDirectory: true)
        let gate = Gate()
        let driver = GatedInterruptDriver(FakePreviewDriver(runs: [.init(titles: ["Início", "Cavalos perto", "Corrida"], ends: false, write: [1])]),
                                          gate: gate)
        let nextDriver = FakePreviewDriver(runs: [.init(titles: ["Início", "Cavalos perto", "Corrida"], ends: true, write: [2, 3])])
        var oldEvents: [PreviewEvent] = []
        let old = PreviewRun(generation: PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "", effort: .medium,
                                                           clock: FakePreviewClock()), after: nil) { oldEvents.append($0) }
        old.start()
        try await until { oldEvents.contains(.screenReady(index: 1, title: "Início")) }
        old.cancel() // the interrupt now waits on the gate
        var stopped = false
        let stopping = Task { @MainActor in
            await old.stop()
            stopped = true
        }
        var events: [PreviewEvent] = []
        let next = PreviewRun(generation: PreviewGeneration(driver: nextDriver, folder: folder, prompt: "faça", model: "", effort: .medium,
                                                            clock: FakePreviewClock()), after: stopping) { events.append($0) }
        next.retry()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(!stopped)
        #expect(nextDriver.prompts.isEmpty, "the replacement began while the old AI was still being interrupted")
        await gate.open()
        try await until { events.contains(.finished) }
        #expect(stopped)
        #expect(nextDriver.cwds == [folder])
    }

    @MainActor @Test("CF-602 Try again after a failure runs through to the end on the same listener")
    func runRetriesAfterFailure() async throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let folder = PreviewHistory.folder(support: support).appendingPathComponent("v1", isDirectory: true)
        let clock = FakePreviewClock()
        let driver = FakePreviewDriver(runs: [
            .init(titles: ["Início", "Cavalos perto", "Corrida"], ends: false, write: [1]),
            .init(titles: ["Início", "Cavalos perto", "Corrida"], ends: true, write: [2, 3]),
        ])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "", effort: .medium, clock: clock)
        var events: [PreviewEvent] = []
        let run = PreviewRun(generation: generation, after: nil) { events.append($0) }
        run.start()
        try await until { events.contains(.screenReady(index: 1, title: "Início")) }
        clock.advance(by: 10 * 60 + 1)
        try await until { events.contains(.failed(.timedOut)) }
        #expect(!run.running)
        run.retry()
        #expect(run.running)
        try await until { events.contains(.finished) }
        #expect(!run.running)
        #expect(events.contains(.screenReady(index: 3, title: "Corrida")))
    }

    @MainActor @Test("CF-602 Try again after Cancel runs through to the end on the same listener")
    func runRetriesAfterCancel() async throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let folder = PreviewHistory.folder(support: support).appendingPathComponent("v1", isDirectory: true)
        let driver = FakePreviewDriver(runs: [
            .init(titles: ["Início", "Cavalos perto", "Corrida"], ends: false, write: [1]),
            .init(titles: ["Início", "Cavalos perto", "Corrida"], ends: true, write: [2, 3]),
        ])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "", effort: .medium, clock: FakePreviewClock())
        var events: [PreviewEvent] = []
        let run = PreviewRun(generation: generation, after: nil) { events.append($0) }
        run.start()
        try await until { events.contains(.screenReady(index: 1, title: "Início")) }
        run.cancel()
        try await until { events.contains(.cancelled) }
        #expect(!run.running)
        run.retry()
        try await until { events.contains(.finished) }
        #expect(events.filter { $0 == .cancelled }.count == 1)
        #expect(events.contains(.screenReady(index: 3, title: "Corrida")))
    }

    @MainActor @Test("CF-602 Cancel while the attempt waits for the previous one to stop keeps it from ever beginning")
    func cancelWhileQueued() async throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let folder = PreviewHistory.folder(support: support).appendingPathComponent("v1", isDirectory: true)
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Cavalos perto", "Corrida"], ends: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "", effort: .medium, clock: FakePreviewClock())
        let gate = Gate()
        let previous = Task { await gate.wait() }
        var events: [PreviewEvent] = []
        let run = PreviewRun(generation: generation, after: previous) { events.append($0) }
        run.start()
        #expect(run.running)
        run.cancel()
        #expect(!run.running)
        #expect(events == [.cancelled])
        await gate.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(driver.prompts.isEmpty)
        #expect(events == [.cancelled])
    }

    @MainActor @Test("CF-602 a new run waits for the one it replaces to stop")
    func newRunWaitsForTheOldOne() async throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let folder = PreviewHistory.folder(support: support).appendingPathComponent("v1", isDirectory: true)
        // Each generation has its own driver, as agentDriver(for:) gives the app.
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Cavalos perto", "Corrida"], ends: false, write: [1])])
        let nextDriver = FakePreviewDriver(runs: [.init(titles: ["Início", "Cavalos perto", "Corrida"], ends: true, write: [2, 3])])
        let old = PreviewRun(generation: PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "", effort: .medium,
                                                           clock: FakePreviewClock()), after: nil) { _ in }
        old.start()
        try await until { FileManager.default.fileExists(atPath: folder.appendingPathComponent("tela-01.html").path) }
        let stopping = Task { await old.stop() }
        var events: [PreviewEvent] = []
        let next = PreviewRun(generation: PreviewGeneration(driver: nextDriver, folder: folder, prompt: "faça", model: "", effort: .medium,
                                                            clock: FakePreviewClock()), after: stopping) { events.append($0) }
        next.retry()
        try await until { events.contains(.finished) }
        #expect(stopping.isCancelled == false)
        #expect(driver.interrupts == 1)
        #expect(nextDriver.cwds == [folder])
        #expect(nextDriver.prompts.first?.contains("tela-01.html") == true)
    }
}

/// Waits up to 5 seconds for `condition`.
@MainActor private func until(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<1000 where !condition() { try await Task.sleep(nanoseconds: 5_000_000) }
    #expect(condition())
}

/// A driver whose interrupt waits until the test opens the gate, like an AI slow to stop.
private final class GatedInterruptDriver: AgentDriver, @unchecked Sendable {
    let inner: FakePreviewDriver
    let gate: Gate
    init(_ inner: FakePreviewDriver, gate: Gate) {
        self.inner = inner
        self.gate = gate
    }
    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        try await inner.start(prompt: prompt, cwd: cwd, model: model, effort: effort, access: access)
    }
    func send(_ text: String) async throws { try await inner.send(text) }
    func answer(requestId: String, text: String) async throws { try await inner.answer(requestId: requestId, text: text) }
    func interrupt() async {
        await gate.wait()
        await inner.interrupt()
    }
    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        try await inner.resume(sessionID: sessionID, cwd: cwd, model: model, effort: effort, access: access)
    }
}

/// Holds a task until the test opens it.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

// MARK: Helpers

private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("preview-navigation-\(UUID().uuidString)", isDirectory: true)
}

/// A temporary `<support>` with `first-run/preview/v1` and `v2`, each holding two screens.
private func versions() throws -> (base: URL, v1: URL) {
    let base = temporaryRoot()
    let root = PreviewHistory.folder(support: base)
    for version in ["v1", "v2"] {
        try writeScreens(["Início", "Cavalos perto"], ready: [1, 2], in: root.appendingPathComponent(version, isDirectory: true))
    }
    return (base, root.appendingPathComponent("v1", isDirectory: true))
}

/// Writes `telas.json` listing every title, and the screens in `ready` (1-based).
private func writeScreens(_ titles: [String], ready: [Int], in folder: URL, linkTo link: String = "tela-01.html") throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let entries = titles.enumerated().map { ["file": String(format: "tela-%02d.html", $0.offset + 1), "title": $0.element] }
    try JSONSerialization.data(withJSONObject: entries).write(to: folder.appendingPathComponent("telas.json"), options: .atomic)
    for index in ready {
        let title = titles[index - 1]
        let html = """
        <!doctype html><html lang="pt-BR"><head><meta charset="utf-8"><title>\(title)</title></head>
        <body><h1>\(title)</h1><p>Joana Exemplo pediu um cavalo.</p><a href="\(link)">Início</a></body></html>
        """
        try Data(html.utf8).write(to: folder.appendingPathComponent(String(format: "tela-%02d.html", index)))
    }
}
