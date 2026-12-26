import Foundation
import Testing
@testable import CherryCore

/// Every idea, screen and title here is invented. The fake driver writes files only inside `cwd` (except the one test that
/// writes outside on purpose); nothing reaches the network.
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
        #expect(change.contains("pt-BR"))
        #expect(previewFixPrompt(problems: ["tela-02.html": ["is missing"]], language: "pt-BR").contains("pt-BR"))
    }

    // MARK: previewProblems

    @Test("CF-599 previewProblems refuses an external image and accepts a self-contained screen")
    func problems() {
        let bad = #"<html><body><img src="https://imagens.exemplo.invalid/muda.png"></body></html>"#
        #expect(!previewProblems(html: bad).isEmpty)
        #expect(previewProblems(html: screen("Início")).isEmpty)
    }

    @Test("CF-599 previewProblems refuses every way out to the network and every non-page", arguments: [
        #"<html><body><a href="http://exemplo.invalid">x</a></body></html>"#,
        #"<html><body><img src='//cdn.exemplo.invalid/a.png'></body></html>"#,
        #"<html><body><script src="app.js"></script></body></html>"#,
        "<html><body><script>fetch('/api')</script></body></html>",
        "<html><body><script>new XMLHttpRequest()</script></body></html>",
        "<html><body><script>new WebSocket('ws://x')</script></body></html>",
        #"<html><body><iframe srcdoc="oi"></iframe></body></html>"#,
        #"<html><body><img srcset="a.png 1x, https://cdn.exemplo.invalid/b.png 2x"></body></html>"#,
        #"<html><body><img src="foto.png"></body></html>"#,
        #"<html><body><a href="rascunho.html">x</a></body></html>"#,
        #"<html><body><a href="../fora/tela-01.html">x</a></body></html>"#,
        "",
        "   \n ",
        "só texto, sem página",
    ])
    func problemsEach(html: String) {
        #expect(!previewProblems(html: html).isEmpty)
    }

    @Test("CF-599 previewProblems accepts anchors, data and screen links")
    func problemsAllowed() {
        let html = ##"<html><body><a href="#topo">a</a><a href="tela-02.html#x">b</a><img src="data:image/png;base64,AAAA"><a href="mailto:maria@exemplo.invalid">c</a></body></html>"##
        #expect(previewProblems(html: html).isEmpty)
    }

    @Test("CF-599 previewProblems refuses a screen over 512 KB")
    func problemsSize() {
        let big = "<html><body>" + String(repeating: "a", count: 512 * 1024) + "</body></html>"
        #expect(!previewProblems(html: big).isEmpty)
    }

    @Test("CF-599 a screen that links to a screen missing from telas.json is not valid")
    func unlistedLink() throws {
        let folder = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeScreens(["Início", "Lista", "Detalhe"], in: folder)
        try Data(screen("Lista", link: "tela-05.html").utf8).write(to: folder.appendingPathComponent("tela-02.html"))
        #expect(previewScreens(in: folder).map(\.title) == ["Início", "Detalhe"])
    }

    @Test("CF-599 a screen that links to a listed but refused screen is not valid")
    func refusedTarget() throws {
        let folder = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeScreens(["Início", "Lista", "Detalhe", "Vazia"], in: folder)
        try Data().write(to: folder.appendingPathComponent("tela-04.html"))
        try Data(screen("Lista", link: "tela-04.html").utf8).write(to: folder.appendingPathComponent("tela-02.html"))
        #expect(previewScreens(in: folder).map(\.title) == ["Início", "Detalhe"])
    }

    // MARK: Manifest

    @Test("CF-599 more than 6 screens keeps the first 6 entries")
    func keepsSix() throws {
        let folder = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeScreens((1...6).map { "Tela \($0)" }, in: folder)
        #expect(previewScreens(in: folder).count == 6)
    }

    @Test("CF-599 the cap applies to the original entries, and only tela-01 to tela-06 count")
    func capBeforeFilter() throws {
        let folder = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = ["tela-01.html", "tela-00.html", "tela-03.html", "tela-04.html", "tela-05.html", "tela-06.html", "tela-02.html"]
        let entries = files.map { ["file": $0, "title": $0] }
        try JSONSerialization.data(withJSONObject: entries).write(to: folder.appendingPathComponent("telas.json"))
        for file in files { try Data(screen(file).utf8).write(to: folder.appendingPathComponent(file)) }
        #expect(previewScreens(in: folder).map(\.file) == ["tela-01.html", "tela-03.html", "tela-04.html", "tela-05.html", "tela-06.html"])
    }

    @Test("CF-599 a screen name must match whole, with nothing after it")
    func wholeName() throws {
        let folder = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeScreens(["Início", "Lista", "Detalhe"], in: folder)
        let entries = [["file": "tela-01.html", "title": "Início"], ["file": "tela-03.html\n", "title": "Detalhe"]]
        try JSONSerialization.data(withJSONObject: entries).write(to: folder.appendingPathComponent("telas.json"))
        #expect(previewScreens(in: folder, validOnly: false).map(\.file) == ["tela-01.html"])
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

    @Test("CF-599 undo goes back to the version a change started from")
    func undoToOrigin() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        try history.change()
        try history.change()
        try history.save()
        try history.undo()
        #expect(history.current == "v1")
        let v3 = try history.change()
        #expect(v3.lastPathComponent == "v3")
        try history.undo()
        #expect(history.current == "v1")
        #expect(try PreviewHistory.load(root: root).current == "v1")
        #expect(history.versions == ["v1", "v2", "v3"])
    }

    @Test("CF-599 a change that cannot write the history leaves everything as it was")
    func changeFailureKeepsHistory() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        try history.change()
        try history.change()
        try history.undo()
        // A folder where history.json goes makes the atomic write fail.
        try FileManager.default.removeItem(at: history.file)
        try FileManager.default.createDirectory(at: history.file, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try history.change() }
        #expect(history.versions == ["v1", "v2"])
        #expect(history.current == "v1")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("v2").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("v3").path))
    }

    @Test("CF-599 a change whose copy fails leaves everything as it was")
    func changeCopyFailureKeepsHistory() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        let v1 = try history.change()
        try writeScreens(["Início", "Lista", "Detalhe"], in: v1)
        let before = try Data(contentsOf: history.file)
        let halfCopy: (URL, URL) throws -> Void = { _, target in
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        #expect(throws: (any Error).self) { try history.change(copying: halfCopy, removing: { _ in }) }
        #expect(history.versions == ["v1"])
        #expect(history.current == "v1")
        #expect(try Data(contentsOf: history.file) == before)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("v2").path))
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

    @Test("CF-599 a restart that cannot delete a version keeps history.json")
    func restartFailureKeepsHistory() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        let v1 = try history.change()
        try writeScreens(["Início", "Lista", "Detalhe"], in: v1)
        try history.change()
        let refuseV1: (URL) throws -> Void = { url in
            if url.lastPathComponent == "v1" { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }
        #expect(throws: PreviewHistoryError.restartIncomplete(["v1"])) { try history.restart(removing: refuseV1) }
        #expect(history.versions == ["v1", "v2"])
        #expect(history.current == "v2")
        #expect(FileManager.default.fileExists(atPath: history.file.path))
        let reopened = try PreviewHistory.load(root: root)
        #expect(reopened.versions == ["v1"])
        #expect(reopened.current == "v1")
        try history.restart()
        #expect(!FileManager.default.fileExists(atPath: v1.path))
        #expect(!FileManager.default.fileExists(atPath: history.file.path))
    }

    @Test("CF-599 a restart that cannot list the folder keeps everything")
    func restartListingFailureKeepsHistory() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        try history.change()
        // An orphan the history no longer lists, as a failed change can leave.
        let orphan = root.appendingPathComponent("v9", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        let before = try Data(contentsOf: history.file)
        #expect(throws: CocoaError.self) {
            try history.restart(listing: { _ in throw CocoaError(.fileReadNoPermission) }, removing: { try FileManager.default.removeItem(at: $0) })
        }
        #expect(history.versions == ["v1"])
        #expect(try Data(contentsOf: history.file) == before)
        #expect(FileManager.default.fileExists(atPath: orphan.path))
        try history.restart()
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(!FileManager.default.fileExists(atPath: history.file.path))
    }

    @Test("CF-599 a restart that cannot reach the folder keeps everything")
    func restartUnreachableKeepsHistory() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        let v1 = try history.change()
        let before = try Data(contentsOf: history.file)
        // The folder holding the preview cannot be read: neither "missing" nor "empty".
        let unreachable: (URL) throws -> Bool = { _ in throw CocoaError(.fileReadNoPermission) }
        #expect(throws: CocoaError.self) { try history.restart(exists: unreachable, removing: { try FileManager.default.removeItem(at: $0) }) }
        #expect(history.versions == ["v1"])
        #expect(history.current == "v1")
        #expect(try Data(contentsOf: history.file) == before)
        #expect(FileManager.default.fileExists(atPath: v1.path))
        #expect(try PreviewHistory.load(root: root).current == "v1")
    }

    @Test("CF-599 only a confirmed missing path counts as absent")
    func pathExists() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try previewPathExists(root) == false)
        #expect(try previewPathExists(root.appendingPathComponent("v1/history.json")) == false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #expect(try previewPathExists(root) == true)
    }

    @Test("CF-599 restart also deletes a version a change could not delete")
    func restartSweepsOrphans() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var history = try PreviewHistory.load(root: root)
        try history.change()
        let v2 = try history.change()
        try history.undo()
        try history.change(removing: { _ in throw CocoaError(.fileWriteNoPermission) })
        #expect(history.versions == ["v1", "v3"])
        #expect(FileManager.default.fileExists(atPath: v2.path))
        try history.restart()
        #expect(!FileManager.default.fileExists(atPath: v2.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    // MARK: Generation

    @Test("S1 telas aparecem uma a uma")
    func screensOneByOne() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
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
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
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

    @Test("CF-599 at the end only valid screens and telas.json stay in the folder")
    func strayFilesRemoved() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, stray: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        for _ in 1...3 { _ = await events.next() }
        #expect(await events.next() == .finished)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(left == ["tela-01.html", "tela-02.html", "tela-03.html", "telas.json"])
    }

    @Test("CF-599 fewer than 3 valid screens fails as an invalid response")
    func tooFew() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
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
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: false, write: [1])])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        await generation.cancel()
        #expect(await events.next() == .cancelled)
        #expect(driver.interrupts == 1)
    }

    @Test("CF-599 cancel while the session opens keeps the turn from starting")
    func cancelWhileOpening() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, slowOpen: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        await generation.cancel()
        #expect(await events.next() == .cancelled)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(driver.turns == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("telas.json").path))
    }

    @Test("CF-599 the 10-minute limit also holds while the session opens")
    func timeoutWhileOpening() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let clock = FakePreviewClock()
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, slowOpen: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: clock)
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        clock.advance(by: 10 * 60 + 1)
        #expect(await events.next() == .failed(.timedOut))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(driver.turns == 0)
    }

    @Test("CF-599 past 10 minutes it times out and retry goes on from screen 2")
    func timeoutAndRetry() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let clock = FakePreviewClock()
        let driver = FakePreviewDriver(runs: [
            .init(titles: ["Início", "Lista", "Detalhe"], ends: false, write: [1]),
            .init(titles: ["Início", "Lista", "Detalhe"], ends: true, write: [2, 3]),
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
        // Each attempt has its own session; the first was closed, so the late interrupt confirmation never reached the retry.
        #expect(driver.cwds == [folder, folder])
        #expect(driver.prompts.last?.contains("tela-01.html") == true)
    }

    @Test("CF-599 retry keeps a valid screen that was written but not reported yet")
    func retryKeepsUnreported() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let clock = FakePreviewClock()
        let driver = FakePreviewDriver(runs: [
            .init(titles: ["Início", "Lista", "Detalhe"], ends: false, write: [2]),
            .init(titles: ["Início", "Lista", "Detalhe"], ends: true, write: [1, 3]),
        ])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: clock)
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        while !FileManager.default.fileExists(atPath: folder.appendingPathComponent("tela-02.html").path) {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        clock.advance(by: 10 * 60 + 1)
        #expect(await events.next() == .failed(.timedOut))
        await generation.retry()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        #expect(await events.next() == .screenReady(index: 2, title: "Lista"))
        #expect(await events.next() == .screenReady(index: 3, title: "Detalhe"))
        #expect(await events.next() == .finished)
        #expect(driver.prompts.last?.contains("tela-02.html") == true)
    }

    @Test("CF-599 a changed screen is reported while the copied ones stay as they were")
    func changeReportsEditedScreen() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        try writeScreens(["Início", "Lista", "Detalhe"], in: folder)
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista de mudas", "Detalhe"], ends: false, write: [2])])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "mude", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        // Arrives during the turn, which never ends in this run.
        #expect(await events.next() == .screenReady(index: 2, title: "Lista de mudas"))
        await generation.cancel()
        #expect(await events.next() == .cancelled)
    }

    @Test("CF-599 a write outside the version folder fails the generation")
    func outsideWrite() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, outside: "../../fuga.txt")])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        for _ in 1...3 { _ = await events.next() }
        #expect(await events.next() == .failed(.invalidResponse))
        #expect(await generation.outsideWrites == ["fuga.txt"])
    }

    @Test("CF-599 a write outside the version folder is caught on cancel too")
    func outsideWriteOnCancel() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: false, write: [1], outside: "../history.json")])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        #expect(await events.next() == .screenReady(index: 1, title: "Início"))
        while !FileManager.default.fileExists(atPath: base.appendingPathComponent("first-run/preview/history.json").path) {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        await generation.cancel()
        #expect(await events.next() == .cancelled)
        #expect(await generation.outsideWrites == ["preview", "preview/history.json"])
    }

    @Test("CF-599 cancel before the first turn starts keeps it from ever starting")
    func cancelBeforeFirstTurn() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, pendingFirstTurn: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        while driver.cwds.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        await generation.cancel()
        #expect(await events.next() == .cancelled)
        driver.releaseFirstTurn()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(driver.turns == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("telas.json").path))
    }

    @Test("CF-599 cancel before the first turn never lets it start, over many runs")
    func cancelBeforeFirstTurnRepeated() async throws {
        for _ in 1...20 {
            let (base, folder) = versionFolder()
            defer { try? FileManager.default.removeItem(at: base) }
            let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, pendingFirstTurn: true)])
            let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
            var events = generation.events.makeAsyncIterator()
            await generation.start()
            while driver.cwds.isEmpty { await Task.yield() }
            await generation.cancel()
            #expect(await events.next() == .cancelled)
            driver.releaseFirstTurn()
            #expect(driver.turns == 0)
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("telas.json").path))
        }
    }

    @Test("CF-599 a timeout before the first turn starts keeps it from ever starting")
    func timeoutBeforeFirstTurn() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let clock = FakePreviewClock()
        let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true, pendingFirstTurn: true)])
        let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: clock)
        var events = generation.events.makeAsyncIterator()
        await generation.start()
        while driver.cwds.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        clock.advance(by: 10 * 60 + 1)
        #expect(await events.next() == .failed(.timedOut))
        driver.releaseFirstTurn()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(driver.turns == 0)
    }

    @Test("CF-599 each screen written once is reported once")
    func reportedOnce() async throws {
        for _ in 1...10 {
            let (base, folder) = versionFolder()
            defer { try? FileManager.default.removeItem(at: base) }
            let driver = FakePreviewDriver(runs: [.init(titles: ["Início", "Lista", "Detalhe"], ends: true)])
            let generation = PreviewGeneration(driver: driver, folder: folder, prompt: "faça", model: "sonnet", effort: .low, clock: FakePreviewClock())
            var events = generation.events.makeAsyncIterator()
            await generation.start()
            var seen: [PreviewEvent] = []
            while let event = await events.next() {
                seen.append(event)
                if event == .finished || event == .cancelled { break }
                if case .failed = event { break }
            }
            #expect(seen == [.screenReady(index: 1, title: "Início"), .screenReady(index: 2, title: "Lista"), .screenReady(index: 3, title: "Detalhe"), .finished])
        }
    }

    @Test("CF-599 a quota event fails with the quota cause")
    func quota() async throws {
        let (base, folder) = versionFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let driver = FakePreviewDriver(runs: [.init(titles: [], ends: false, final: .quota(resetsAt: nil))])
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
}

// MARK: Helpers

private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("first-run-preview-\(UUID().uuidString)", isDirectory: true)
}

/// A temporary `<support>` and its `first-run/preview/v1`, laid out as the app lays it out.
private func versionFolder() -> (base: URL, folder: URL) {
    let base = temporaryRoot()
    return (base, PreviewHistory.folder(support: base).appendingPathComponent("v1", isDirectory: true))
}

private func screen(_ title: String, external: Bool = false, link: String = "tela-01.html") -> String {
    let image = external ? #"<img src="https://imagens.exemplo.invalid/a.png">"# : ""
    return """
    <!doctype html><html lang="pt-BR"><head><meta charset="utf-8"><title>\(title)</title>
    <style>body{font-family:sans-serif}</style></head>
    <body><h1>\(title)</h1><p>Maria Exemplo trocou 3 mudas.</p>\(image)<a href="\(link)">Início</a>
    <script>document.querySelector('h1').addEventListener('click',()=>{})</script></body></html>
    """
}

private func fileName(_ index: Int) -> String { String(format: "tela-%02d.html", index) }

private func writeManifest(_ titles: [String], in folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let entries = titles.enumerated().map { ["file": fileName($0.offset + 1), "title": $0.element] }
    try JSONSerialization.data(withJSONObject: entries).write(to: folder.appendingPathComponent("telas.json"), options: .atomic)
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

/// Writes screens into `cwd` the way an AI would: the list first, then one screen at a time. It keeps the real drivers'
/// contract: one session at a time (`start` refuses while one is open, and a closed session is let go a moment later, as
/// Claude does), `interrupt` stops a running turn and confirms it late, a first turn may wait for the session to be ready
/// (as Codex and Antigravity do) and is dropped when the session closes first, and `send` starts a turn in the open session.
final class FakePreviewDriver: AgentDriver, @unchecked Sendable {
    struct Run {
        var titles: [String]
        var ends: Bool
        /// Screens to write, 1-based; all by default.
        var write: [Int]?
        var external: Set<Int> = []
        var final: AgentEvent?
        /// `start` waits until it is cancelled, then throws, like a driver still probing the CLI.
        var slowOpen = false
        /// `start` returns at once and the turn begins when the test calls `releaseFirstTurn()`, if the session is still open.
        var pendingFirstTurn = false
        /// A file written outside `cwd`, relative to it.
        var outside: String?
        /// Also writes a file that is not a screen.
        var stray = false
    }

    struct Busy: Error {}

    private let lock = NSLock()
    private var runs: [Run]
    private var continuation: AsyncStream<AgentEvent>.Continuation?
    private var sessionID = 0
    /// Sessions whose stream ended; set at once, while the driver lets the session go a moment later.
    private var ended = Set<Int>()
    private var pending: (() -> Void)?
    private var folder: URL?
    private var turn: Task<Void, Never>?
    private var _cwds: [URL] = []
    private var _prompts: [String] = []
    private var _sent: [String] = []
    private var _interrupts = 0
    private var _turns = 0

    init(runs: [Run]) { self.runs = runs }

    var cwds: [URL] { lock.withLock { _cwds } }
    var prompts: [String] { lock.withLock { _prompts } }
    var sent: [String] { lock.withLock { _sent } }
    var interrupts: Int { lock.withLock { _interrupts } }
    var turns: Int { lock.withLock { _turns } }

    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        let slow: Bool = try lock.withLock {
            guard continuation == nil else { throw Busy() }
            return runs.first?.slowOpen == true
        }
        if slow {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 2_000_000) }
            throw CancellationError()
        }
        let (stream, continuation) = AsyncStream<AgentEvent>.makeStream()
        let (run, id): (Run, Int) = try lock.withLock {
            guard self.continuation == nil else { throw Busy() }
            _cwds.append(cwd)
            _prompts.append(prompt)
            self.continuation = continuation
            sessionID += 1
            folder = cwd
            return (runs.removeFirst(), sessionID)
        }
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.ended.insert(id) }
            // Like Claude, the session is let go a moment after its stream ends.
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000)
                self?.close(id)
            }
            self?.lock.withLock { self?.turn?.cancel() }
        }
        if run.pendingFirstTurn {
            lock.withLock {
                pending = { [weak self] in
                    guard let self, self.lock.withLock({ !self.ended.contains(id) }) else { return }
                    self.begin(run, in: cwd, continuation: continuation)
                }
            }
        } else {
            begin(run, in: cwd, continuation: continuation)
        }
        return stream
    }

    /// Lets a waiting first turn begin, as a driver does once its session is ready.
    func releaseFirstTurn() {
        let start = lock.withLock { () -> (() -> Void)? in
            defer { pending = nil }
            return pending
        }
        start?()
    }

    private func close(_ id: Int) {
        lock.withLock {
            guard sessionID == id else { return }
            continuation = nil
            turn?.cancel()
            turn = nil
            sessionID += 1
        }
    }

    private func begin(_ run: Run, in cwd: URL, continuation: AsyncStream<AgentEvent>.Continuation) {
        let task = Task {
            if !run.titles.isEmpty { try? writeManifest(run.titles, in: cwd) }
            for i in run.write ?? Array(run.titles.indices.map { $0 + 1 }) {
                try? await Task.sleep(nanoseconds: 5_000_000)
                if Task.isCancelled { return }
                let html = screen(run.titles[i - 1], external: run.external.contains(i))
                try? Data(html.utf8).write(to: cwd.appendingPathComponent(fileName(i)), options: .atomic)
            }
            if run.stray { try? Data("rascunho".utf8).write(to: cwd.appendingPathComponent("rascunho.html")) }
            if let outside = run.outside {
                try? Data("fuga".utf8).write(to: cwd.appendingPathComponent(outside).standardizedFileURL)
            }
            if let final = run.final { continuation.yield(final) }
            if run.ends {
                self.lock.withLock { self.turn = nil }
                continuation.yield(.turnEnded(isError: false, text: "pronto"))
            }
        }
        lock.withLock {
            _turns += 1
            turn = task
        }
    }

    func send(_ text: String) async throws {
        let (continuation, folder): (AsyncStream<AgentEvent>.Continuation?, URL?) = try lock.withLock {
            guard turn == nil else { throw Busy() }
            _sent.append(text)
            return (self.continuation, self.folder)
        }
        guard let continuation, let folder else { throw Busy() }
        // Fixes only the listed screens that are missing or refused.
        for entry in previewScreens(in: folder, validOnly: false) {
            let file = folder.appendingPathComponent(entry.file)
            if !previewFileProblems(file).isEmpty {
                try Data(screen(entry.title).utf8).write(to: file, options: .atomic)
            }
        }
        continuation.yield(.turnEnded(isError: false, text: "corrigido"))
    }

    func answer(requestId: String, text: String) async throws {}

    /// Stops a running turn and confirms it a little later. With no turn running (a first turn still waiting), it does
    /// nothing, as Codex and Antigravity do.
    func interrupt() async {
        let (active, continuation): (Task<Void, Never>?, AsyncStream<AgentEvent>.Continuation?) = lock.withLock {
            _interrupts += 1
            defer { turn = nil }
            return (turn, self.continuation)
        }
        guard let active else { return }
        active.cancel()
        Task {
            try? await Task.sleep(nanoseconds: 10_000_000)
            continuation?.yield(.turnEnded(isError: true, text: "interrompido"))
        }
    }

    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        AsyncStream { $0.finish() }
    }
}
