import Foundation
import Testing
@testable import CherryCore

// Step 8, Part B (R145): the one-time copy of a project's old vault into its managed vault. The map of old vaults comes from a
// file the step-8 kit writes, so no real path or name is in the code.

private func temp(_ n: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(n)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
private func put(_ text: String, _ path: String, in u: URL) throws {
    let f = u.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: f, atomically: true, encoding: .utf8)
}

@Suite struct VaultImportTests {
    @Test("R145 files and folders are copied, .obsidian too, .git never; the old vault is not touched") func copies() throws {
        let old = try temp("old"), new = try temp("new").appendingPathComponent("Storefront")
        try put("# Old index\nSee [[System Overview]].\n", "INDEX.md", in: old)
        try put("Overview\n", "00 Overview/System Overview.md", in: old)
        try put("{}", ".obsidian/app.json", in: old)
        try put("ref: refs/heads/main\n", ".git/HEAD", in: old)
        let before = try FileManager.default.subpathsOfDirectory(atPath: old.path).sorted()
        #expect(try importVault(from: old, into: new) == 3)
        #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent("00 Overview/System Overview.md").path))
        #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent(".obsidian/app.json").path))
        #expect(!FileManager.default.fileExists(atPath: new.appendingPathComponent(".git").path))
        #expect(try FileManager.default.subpathsOfDirectory(atPath: old.path).sorted() == before)
    }

    @Test("R145/R136 an imported INDEX.md keeps its text and gains the index block at the end") func keepsIndex() throws {
        let old = try temp("old"), new = try temp("new").appendingPathComponent("Storefront")
        try put("# Old index\nSee [[System Overview]].\n", "INDEX.md", in: old)
        _ = try importVault(from: old, into: new)
        #expect(try createVault(at: new, project: "Storefront", fs: LocalVaultFiles()) == ["INDEX.md", ".gitignore", "Decisions log.md"])
        let text = try String(contentsOf: new.appendingPathComponent("INDEX.md"), encoding: .utf8)
        #expect(text.hasPrefix("# Old index\nSee [[System Overview]].\n"))
        #expect(text.hasSuffix("<!-- cherry-flow:begin index -->\n<!-- cherry-flow:end index -->\n"))
    }

    @Test("R145 the map is read from imports.json, and a project already imported is not imported again") func map() throws {
        let data = Data(#"{"Storefront": "~/Old/Storefront Vault", "Fleet": "/abs/Fleet"}"#.utf8)
        let map = try vaultImportMap(data, home: URL(fileURLWithPath: "/Users/s"))
        #expect(map == ["Storefront": URL(fileURLWithPath: "/Users/s/Old/Storefront Vault"), "Fleet": URL(fileURLWithPath: "/abs/Fleet")])
        #expect(pendingImports(map, done: ["Fleet"], known: ["Storefront", "Fleet", "Deals"]).map(\.project) == ["Storefront"])
        #expect(pendingImports(map, done: [], known: ["Deals"]).isEmpty)
    }

    @Test("R145 a vault that already has notes is never imported over") func notOverExisting() throws {
        let old = try temp("old"), new = try temp("new")
        try put("x\n", "a.md", in: old); try put("mine\n", "b.md", in: new)
        #expect(throws: VaultWriteError.self) { try importVault(from: old, into: new) }
    }
}
