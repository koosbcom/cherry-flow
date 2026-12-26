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
private func writeScreens(_ titles: [String], ready: [Int], in folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let entries = titles.enumerated().map { ["file": String(format: "tela-%02d.html", $0.offset + 1), "title": $0.element] }
    try JSONSerialization.data(withJSONObject: entries).write(to: folder.appendingPathComponent("telas.json"), options: .atomic)
    for index in ready {
        let title = titles[index - 1]
        let html = """
        <!doctype html><html lang="pt-BR"><head><meta charset="utf-8"><title>\(title)</title></head>
        <body><h1>\(title)</h1><p>Joana Exemplo pediu um cavalo.</p><a href="tela-01.html">Início</a></body></html>
        """
        try Data(html.utf8).write(to: folder.appendingPathComponent(String(format: "tela-%02d.html", index)))
    }
}
