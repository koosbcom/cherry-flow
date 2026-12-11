import Foundation
import Testing
@testable import CherryCore

// Step 8: the vault sync that the app runs off the main actor: create (and import) vaults, write events, commit each, push in batches.

private final class Gh: CommandRunner, @unchecked Sendable {
    var created: [String] = []
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.prefix(3) == ["gh", "repo", "view"] { return CommandResult(status: 0, out: "PRIVATE\n", err: "") }
        if args.prefix(3) == ["gh", "repo", "create"] { created.append(args[3]); return CommandResult(status: 1, out: "", err: "GraphQL: organization rules forbid it") }
        return ProcessRunner().run(args, in: dir)
    }
}
private func temp(_ n: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(n)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
}
private func card(_ id: String, list: ListKind?, phase: Phase?, events: [PhaseEvent]) -> VaultCardInput {
    VaultCardInput(id: id, project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront", pr: nil, phase: phase, list: list,
                   created: nil, started: nil, done: nil, head: nil, ledger: [], events: events)
}

@Suite(.serialized) struct VaultSyncTests {
    @Test("events become notes in a new vault, one commit each; nothing waits once written") func writesAndCommits() async throws {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json")
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Gh())
        await sync.observe([card("CF-1", list: .building, phase: .building, events: [])], features: [:], now: noon)
        await sync.observe([card("CF-1", list: .done, phase: .done, events: history("CF-1", [(5, .verifying), (4, .approval), (1, .done)]))],
                           features: ["Storefront": [VaultIndexFeature(name: "Saved cart", status: "Ready to try")]], now: noon)
        await sync.add(answerEvent(project: "Storefront", card: "CF-1", option: "Fix only these", text: "F3", at: noon, seq: 1))
        let problems = await sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
        #expect(problems.isEmpty)
        let v = root.appendingPathComponent("Storefront")
        let log = ProcessRunner().run(["git", "log", "--format=%s"], in: v).out
        #expect(log == "CF-1: answered\nCF-1: done\nCF-1: review round 1 PASS\nStorefront: vault created\n")
        #expect(try String(contentsOf: v.appendingPathComponent("INDEX.md"), encoding: .utf8).contains("[[Features/Saved cart]] · Ready to try"))
        #expect(await sync.status().first { $0.project == "Storefront" }?.pending == 0)
        #expect(await sync.takeDigests() == ["CF-1"])
        // Reloaded from its file, it remembers what it wrote.
        let again = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Gh())
        #expect(await again.status().first { $0.project == "Storefront" }?.pending == 0)
    }

    @Test("a project in imports.json gets its old vault copied in before its first note") func imports() async throws {
        let root = try temp("vaults"), old = try temp("old"), file = try temp("support").appendingPathComponent("vault-sync.json")
        try "# Old\n".write(to: old.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
        try Data(#"{"Storefront": "\#(old.path)"}"#.utf8).write(to: root.appendingPathComponent("imports.json"))
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Gh())
        await sync.add(lockEvent(project: "Storefront", feature: "Saved cart", draft: "f1", at: noon))
        _ = await sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
        #expect(try String(contentsOf: root.appendingPathComponent("Storefront/INDEX.md"), encoding: .utf8).hasPrefix("# Old\n"))
        #expect(await sync.state.imported == ["Storefront"])
    }

    @Test("a refused repo creation says why and keeps the vault local") func refused() async throws {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json"), gh = Gh()
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: gh)
        await sync.add(lockEvent(project: "Storefront", feature: "Saved cart", draft: "f1", at: noon))
        _ = await sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
        let why = await sync.createRepo(project: "Storefront", owner: "acme")
        #expect(why?.contains("organization rules forbid it") == true)
        #expect(gh.created == ["acme/storefront-vault"])
        #expect(await sync.status().first?.repo == nil)
        #expect(await sync.push(now: noon.addingTimeInterval(400)).isEmpty) // no remote: nothing to push
    }

    @Test("R144 known projects and those imports.json names get their vault before any event") func ensure() async throws {
        let root = try temp("vaults"), old = try temp("old"), file = try temp("support").appendingPathComponent("vault-sync.json")
        try "# Old\n".write(to: old.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
        try Data(#"{"Quiet": "\#(old.path)"}"#.utf8).write(to: root.appendingPathComponent("imports.json"))
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Gh())
        await sync.ensure(["Storefront"])
        for p in ["Storefront", "Quiet"] { #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(p)/.git").path)) }
        #expect(try String(contentsOf: root.appendingPathComponent("Quiet/INDEX.md"), encoding: .utf8).hasPrefix("# Old\n"))
    }
}
