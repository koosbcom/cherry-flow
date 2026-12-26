import Foundation
import Testing
@testable import CherryCore

/// Every idea, screen and title here is invented. The fake driver writes files only inside `cwd`; nothing reaches the network.
@Suite struct FirstRunPreviewTests {
    // MARK: Prompts

    @Test("CF-599 the preview prompt asks for 3 to 6 offline screens and the list first")
    func promptRules() {
        let prompt = previewPrompt(idea: "Um app para trocar mudas entre vizinhos", kind: "mobile app", look: "calm and green", language: "pt-BR")
        #expect(prompt.contains("Um app para trocar mudas entre vizinhos"))
        #expect(prompt.contains("3 to 6"))
        #expect(prompt.contains("tela-01.html"))
        #expect(prompt.contains("telas.json"))
        #expect(prompt.contains("pt-BR"))
        #expect(prompt.contains("invented"))
        #expect(prompt.contains("relative links"))
        #expect(prompt.contains("before"))
        #expect(prompt.contains("http"))
        let change = previewChangePrompt(request: "Deixe o botão maior")
        #expect(change.contains("Deixe o botão maior"))
        #expect(change.contains("telas.json"))
    }

    // MARK: previewProblems

    @Test("CF-599 previewProblems refuses an external image and accepts a self-contained screen")
    func problems() {
        let bad = #"<html><body><img src="https://imagens.exemplo.invalid/muda.png"></body></html>"#
        #expect(!previewProblems(html: bad).isEmpty)
        #expect(previewProblems(html: screen("Início")).isEmpty)
    }

    @Test("CF-599 previewProblems refuses every way out to the network", arguments: [
        #"<a href="http://exemplo.invalid">x</a>"#,
        #"<img src='//cdn.exemplo.invalid/a.png'>"#,
        #"<script src="app.js"></script>"#,
        "<script>fetch('/api')</script>",
        "<script>new XMLHttpRequest()</script>",
        "<script>new WebSocket('ws://x')</script>",
        #"<iframe srcdoc="oi"></iframe>"#,
    ])
    func problemsEach(html: String) {
        #expect(!previewProblems(html: html).isEmpty)
    }

    @Test("CF-599 previewProblems refuses a screen over 512 KB")
    func problemsSize() {
        let big = "<html><body>" + String(repeating: "a", count: 512 * 1024) + "</body></html>"
        #expect(!previewProblems(html: big).isEmpty)
    }

    // MARK: History

    @Test("S2 mudar e desfazer")
    func changeAndUndo() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        let v1 = try history.change()
        #expect(v1.lastPathComponent == "v1")
        try writeScreens(["Início", "Lista", "Detalhe"], in: v1)

        let v2 = try history.change()
        #expect(v2.lastPathComponent == "v2")
        #expect(history.current == "v2")
        #expect(FileManager.default.fileExists(atPath: v2.appendingPathComponent("tela-02.html").path))

        try history.undo()
        #expect(history.current == "v1")

        let reopened = try PreviewHistory.load(root: root)
        #expect(reopened.current == "v1")
        #expect(reopened.currentScreens.map(\.title) == ["Início", "Lista", "Detalhe"])
    }

    @Test("CF-599 save keeps the current version after a reopen")
    func save() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        _ = try history.change()
        try history.save()
        _ = try history.change()
        let reopened = try PreviewHistory.load(root: root)
        #expect(reopened.saved == "v1")
        #expect(reopened.current == "v2")
        #expect(reopened.versions == ["v1", "v2"])
    }

    @Test("CF-599 restart deletes the folders and history.json")
    func restart() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        let v1 = try history.change()
        let v2 = try history.change()
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("history.json").path))
        try history.restart()
        #expect(!FileManager.default.fileExists(atPath: v1.path))
        #expect(!FileManager.default.fileExists(atPath: v2.path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("history.json").path))
        #expect(history.versions.isEmpty && history.current == nil && history.saved == nil)
        #expect(try PreviewHistory.load(root: root).versions.isEmpty)
    }

    // MARK: Generation

    @Test("S1 telas aparecem uma a uma")
    func screensOneByOne() async throws {
        let folder = temporaryRoot().appendingPathComponent("v1")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        #expect(await events.next() == .screenReady(index: 2, title: "Lista"))
        #expect(await events.next() == .screenReady(index: 3, title: "Detalhe"))
        #expect(await events.next() == .finished)
        #expect(driver.cwds == [folder])
    }

    @Test("CF-599 a refused screen is not ready and gets another try")
    func refusedScreenRetried() async throws {
        let folder = temporaryRoot().appendingPathComponent("v1")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, external: [2])])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        #expect(await events.next() == .screenReady(index: 2, title: "Lista"))
        #expect(await events.next() == .screenReady(index: 3, title: "Detalhe"))
        #expect(await events.next() == .finished)
        #expect(driver.sent.count == 1)
        #expect(driver.sent.first?.contains("tela-02.html") == true)
    }

    @Test("CF-599 fewer than 3 valid screens fails as an invalid response")
    func tooFew() async throws {
        let folder = temporaryRoot().appendingPathComponent("v1")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista"], ends: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        #expect(await events.next() == .screenReady(index: 2, title: "Lista"))
        #expect(await events.next() == .failed(.invalidResponse))
    }

    @Test("CF-599 cancel interrupts the AI and reports cancelled")
    func cancel() async throws {
        let folder = temporaryRoot().appendingPathComponent("v1")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: false, writes: 1)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        await generation.cancel()
        #expect(await events.next() == .cancelled)
        #expect(driver.interrupts == 1)
    }

    @Test("CF-599 past 10 minutes it times out and retry goes on from screen 2")
    func timeoutAndRetry() async throws {
        let folder = temporaryRoot().appendingPathComponent("v1")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let clock = FakePreviewClock()
        let driver = FakePreviewDriver(runs: [
            .init(titles: ["Início", "Lista", "Detalhe"], ends: false, writes: 1),
            .init(titles: ["Início", "Lista", "Detalhe"], ends: true, from: 2),
        ])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: clock)
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        clock.advance(by: 10 * 60 + 1)
        #expect(await events.next() == .failed(.timedOut))
        #expect(driver.interrupts == 1)

        await generation.retry()
        #expect(await events.next() == .screenReady(index: 2, title: "Lista"))
        #expect(await events.next() == .screenReady(index: 3, title: "Detalhe"))
        #expect(await events.next() == .finished)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("tela-01.html").path))
        #expect(driver.cwds == [folder, folder])
        #expect(driver.prompts.last?.contains("tela-01.html") == true)
    }

    @Test("CF-599 a quota event fails with the quota cause")
    func quota() async throws {
        let folder = temporaryRoot().appendingPathComponent("v1")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let driver = FakePreviewDriver(runs: [.init(titles: [], ends: false, writes: 0, final: .quota(resetsAt: nil))])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .failed(.quota))
    }

    @Test("CF-599 a connection error fails as no connection", arguments: ["getaddrinfo ENOTFOUND api.exemplo.invalid", "The network connection was lost."])
    func noConnection(message: String) {
        #expect(previewFailure(for: message) == .noConnection)
        #expect(previewFailure(for: "You've hit your usage limit") == .quota)
        #expect(previewFailure(for: "garbled") == .invalidResponse)
    }

    @Test("CF-599 more than 6 screens keeps the first 6")
    func keepsSix() throws {
        let folder = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeScreens((1...8).map { "Tela \($0)" }, in: folder)
        #expect(previewScreens(in: folder).count == 6)
    }
}

// MARK: Helpers

private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("first-run-preview-\(UUID().uuidString)", isDirectory: true)
}

private func screen(_ title: String, external: Bool = false) -> String {
    let image = external ? #"<img src="https://imagens.exemplo.invalid/a.png">"# : ""
    return """
    <!doctype html><html lang="pt-BR"><head><meta charset="utf-8"><title>\(title)</title>
    <style>body{font-family:sans-serif}</style></head>
    <body><h1>\(title)</h1><p>Maria Exemplo trocou 3 mudas.</p>\(image)<a href="tela-01.html">Início</a>
    <script>document.querySelector('h1').addEventListener('click',()=>{})</script></body></html>
    """
}

private func fileName(_ index: Int) -> String { String(format: "tela-%02d.html", index) }

private func writeManifest(_ titles: [String], in folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let entries = titles.enumerated().map { ["file": fileName($0.offset + 1), "title": $0.element] }
    try JSONSerialization.data(withJSONObject: entries).write(to: folder.appendingPathComponent("telas.json"))
}

private func writeScreens(_ titles: [String], in folder: URL) throws {
    try writeManifest(titles, in: folder)
    for (i, title) in titles.enumerated() {
        try Data(screen(title).utf8).write(to: folder.appendingPathComponent(fileName(i + 1)))
    }
}

/// A clock the test moves by hand.
final class FakePreviewClock: PreviewClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = noon

    func now() -> Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
    func sleep() async { try? await Task.sleep(nanoseconds: 2_000_000) }
}

/// Writes screens into `cwd` the way an AI would: the list first, then one screen at a time.
final class FakePreviewDriver: AgentDriver, @unchecked Sendable {
    struct Run {
        var titles: [String]
        var ends: Bool
        var writes: Int?
        var from = 1
        var external: Set<Int> = []
        var final: AgentEvent?
    }

    private let lock = NSLock()
    private var runs: [Run]
    private var continuation: AsyncStream<AgentEvent>.Continuation?
    private var folder: URL?
    private var _cwds: [URL] = []
    private var _prompts: [String] = []
    private var _sent: [String] = []
    private var _interrupts = 0

    init(runs: [Run]) { self.runs = runs }

    var cwds: [URL] { lock.withLock { _cwds } }
    var prompts: [String] { lock.withLock { _prompts } }
    var sent: [String] { lock.withLock { _sent } }
    var interrupts: Int { lock.withLock { _interrupts } }

    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        let run: Run = lock.withLock {
            _cwds.append(cwd)
            _prompts.append(prompt)
            self.continuation = continuation
            folder = cwd
            return runs.removeFirst()
        }
        Task {
            if !run.titles.isEmpty { try? writeManifest(run.titles, in: cwd) }
            let last = min(run.titles.count, (run.from - 1) + (run.writes ?? run.titles.count))
            if run.from <= last {
                for i in run.from...last {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    let html = screen(run.titles[i - 1], external: run.external.contains(i))
                    try? Data(html.utf8).write(to: cwd.appendingPathComponent(fileName(i)), options: .atomic)
                }
            }
            if let final = run.final { continuation.yield(final) }
            if run.ends { continuation.yield(.turnEnded(isError: false, text: "pronto")) }
        }
        return stream
    }

    func send(_ text: String) async throws {
        let (continuation, folder): (AsyncStream<AgentEvent>.Continuation?, URL?) = lock.withLock {
            _sent.append(text)
            return (self.continuation, self.folder)
        }
        guard let folder else { return }
        // Fixes every listed screen that still reaches the network.
        let titles = previewScreens(in: folder, validOnly: false).map(\.title)
        for (i, title) in titles.enumerated() {
            try Data(screen(title).utf8).write(to: folder.appendingPathComponent(fileName(i + 1)), options: .atomic)
        }
        continuation?.yield(.turnEnded(isError: false, text: "corrigido"))
    }

    func answer(requestId: String, text: String) async throws {}

    func interrupt() async { lock.withLock { _interrupts += 1 } }

    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        AsyncStream { $0.finish() }
    }
}
