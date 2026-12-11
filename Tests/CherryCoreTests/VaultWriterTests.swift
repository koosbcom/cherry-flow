import Foundation
import Testing
@testable import CherryCore

// Step 8, Part B (R142–R144): writing an event's changes into a vault folder, safely.

private func tempVault() throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
private func read(_ u: URL, _ path: String) -> String? { try? String(contentsOf: u.appendingPathComponent(path), encoding: .utf8) }
private let cardFacts = VaultCardFacts(id: "CF-301", project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront",
                                       pr: nil, phase: "done", created: ago(60), started: ago(50), done: ago(1), reviews: [], decisions: [], discarded: false)

/// Changes the file between the writer's read and its replace, `times` times.
private final class Meddler: VaultFileSystem, @unchecked Sendable {
    let real = LocalVaultFiles(); var times: Int; var replaces = 0
    init(times: Int) { self.times = times }
    func read(_ url: URL) throws -> VaultFile? { try real.read(url) }
    func replace(_ url: URL, with text: String, expecting: VaultFile?) throws -> Bool {
        replaces += 1
        if times > 0 { times -= 1; try (try String(contentsOf: url, encoding: .utf8) + "typed by Sergio\n").write(to: url, atomically: true, encoding: .utf8) }
        return try real.replace(url, with: text, expecting: expecting)
    }
    func createFolder(_ url: URL) throws { try real.createFolder(url) }
}

@Suite struct VaultWriterTests {
    @Test("R144 a new vault gets INDEX.md, its folders and .gitignore; a second run changes nothing") func create() throws {
        let v = try tempVault()
        #expect(try createVault(at: v, project: "Storefront", fs: LocalVaultFiles()) == ["INDEX.md", ".gitignore", "Decisions log.md"])
        #expect(read(v, "INDEX.md")!.contains("<!-- cherry-flow:begin index -->"))
        #expect(read(v, ".gitignore") == ".obsidian/workspace.json\n.obsidian/workspaces.json\n.DS_Store\n")
        #expect(FileManager.default.fileExists(atPath: v.appendingPathComponent("Cards").path))
        #expect(FileManager.default.fileExists(atPath: v.appendingPathComponent("Features").path))
        #expect(try createVault(at: v, project: "Storefront", fs: LocalVaultFiles()).isEmpty)
    }

    @Test("R142 an event's changes land in their notes; the same event again writes nothing") func applyAndSkip() throws {
        let v = try tempVault(); _ = try createVault(at: v, project: "Storefront", fs: LocalVaultFiles())
        let e = VaultEvent(id: "CF-301/done", project: "Storefront", message: "CF-301: done",
                           changes: [.card(cardFacts), .log(line: "- merged %%CF-301/merge%%", id: "CF-301/merge"),
                                     .index(features: [VaultIndexFeature(name: "Saved cart", status: "Ready to try")], done: ["CF-301"])], at: noon)
        let r = try applyVaultEvent(e, vault: v, fs: LocalVaultFiles(), on: noon)
        #expect(r.written == ["Cards/CF-301.md", "Decisions log.md", "INDEX.md"])
        #expect(read(v, "Cards/CF-301.md")!.contains("Phase: done"))
        #expect(read(v, "Decisions log.md")!.hasSuffix("- merged %%CF-301/merge%%\n"))
        #expect(try applyVaultEvent(e, vault: v, fs: LocalVaultFiles(), on: noon).written.isEmpty)
    }

    @Test("R142 a note changed between read and write is read again, and his edit survives") func changedUnderUs() throws {
        let v = try tempVault(); _ = try createVault(at: v, project: "Storefront", fs: LocalVaultFiles())
        let m = Meddler(times: 2)
        let e = VaultEvent(id: "i", project: "Storefront", message: "m", changes: [.index(features: [], done: ["CF-9"])], at: noon)
        #expect(try applyVaultEvent(e, vault: v, fs: m, on: noon).written == ["INDEX.md"])
        #expect(m.replaces == 3)
        let text = read(v, "INDEX.md")!
        #expect(text.contains("typed by Sergio\ntyped by Sergio\n") && text.contains("[[Cards/CF-9]]"))
    }

    @Test("R142 after 3 tries the write fails, so the journal retries it later") func givesUp() throws {
        let v = try tempVault(); _ = try createVault(at: v, project: "Storefront", fs: LocalVaultFiles())
        let e = VaultEvent(id: "i", project: "Storefront", message: "m", changes: [.index(features: [], done: ["CF-9"])], at: noon)
        #expect(throws: VaultWriteError.self) { try applyVaultEvent(e, vault: v, fs: Meddler(times: 9), on: noon) }
    }

    @Test("R132 a digest replaces only its block; with no card note it waits") func digest() throws {
        let v = try tempVault(); _ = try createVault(at: v, project: "Storefront", fs: LocalVaultFiles())
        let d = VaultEvent(id: "CF-301/digest", project: "Storefront", message: "CF-301: digest", changes: [.digest(card: "CF-301", text: "Saved per account.")], at: noon)
        #expect(throws: VaultWriteError.self) { try applyVaultEvent(d, vault: v, fs: LocalVaultFiles(), on: noon) }
        _ = try applyVaultEvent(VaultEvent(id: "c", project: "Storefront", message: "m", changes: [.card(cardFacts)], at: noon), vault: v, fs: LocalVaultFiles(), on: noon)
        _ = try applyVaultEvent(d, vault: v, fs: LocalVaultFiles(), on: noon)
        #expect(read(v, "Cards/CF-301.md")!.contains("<!-- cherry-flow:begin digest -->\nSaved per account.\n<!-- cherry-flow:end digest -->"))
    }

    @Test("R130 a feature's note file name has no path separators") func featurePath() {
        #expect(featureNotePath("Checkout v2/beta: EU") == "Features/Checkout v2-beta- EU.md")
    }
}
