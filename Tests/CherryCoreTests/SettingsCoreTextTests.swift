import Foundation
import Testing
@testable import CherryCore

// CF-222: the text CherryCore builds for the Settings window (VaultRelocate.swift, VaultSync.swift, ModelRouting.swift)
// goes through coreText's "Settings" table. Settings.swift builds no text. Hooks are scoped with withCoreText, never
// CoreText.install, because suites run in parallel.

/// Prefixes every value from the Settings table with `PT:`, and leaves other tables alone.
private let marked: CoreTextHook = { key, table in table == "Settings" ? "PT:" + key : key }

/// Answers git and gh without running them: there is an origin, `gh repo view` says PUBLIC, `git clone` fails, anything else
/// works quietly.
private final class Fake: CommandRunner, @unchecked Sendable {
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.prefix(3) == ["gh", "repo", "view"] { return CommandResult(status: 0, out: "PUBLIC\n", err: "") }
        if args == ["git", "remote"] { return CommandResult(status: 0, out: "origin\n", err: "") }
        if args.prefix(2) == ["git", "clone"] { return CommandResult(status: 128, out: "", err: "fatal: repository not found") }
        return CommandResult(status: 0, out: "", err: "")
    }
}

/// Progress lines, from any thread.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock(); private var lines: [String] = []
    func add(_ l: String) { lock.lock(); lines.append(l); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

private func temp(_ n: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(n)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
}

private func allMarked(_ texts: [String], sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(!texts.isEmpty, sourceLocation: sourceLocation)
    for t in texts { #expect(t.hasPrefix("PT:"), "\(t)", sourceLocation: sourceLocation) }
}

@Suite struct SettingsCoreTextTests {
    @Test("CF-222 every folder problem's explanation") func explanations() {
        let problems: [VaultFolderProblem] = [
            .cloudSynced("Dropbox"), .insideLibrary, .nested("/x"), .containsRepoOrVault(VaultFolderProblem.tooManyFolders),
            .containsRepoOrVault("/x/y"), .otherRemote(""), .otherRemote("acme/other"), .notEmpty, .notWritable, .sameFolder,
        ]
        allMarked(withCoreText(marked) { problems.map(\.explanation) })
        allMarked(withCoreText(marked) { [VaultRelocateError.refused([.notEmpty]).description] })
        #expect(VaultFolderProblem.nested("/x").explanation.hasPrefix("This folder is inside /x,")) // no hook: English as before
    }

    @Test("CF-222 what blocks a move: Obsidian, a git lock, a push") func blockers() throws {
        let vault = try temp("vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent(".git"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: vault.appendingPathComponent(".git/index.lock").path, contents: Data())
        let found = withCoreText(marked) { vaultMoveBlockers(vault: vault, obsidianRunning: true, pushing: true) }
        #expect(found.count == 3)
        allMarked(found)
    }

    @Test("CF-222 a move on one disk and across disks: progress, and the note when the old folder changed") func relocator() throws {
        let relocator = VaultRelocator(runner: Fake(), sameVolume: false)
        let old = try temp("old"), new = try temp("parent").appendingPathComponent("vault")
        try Data("a".utf8).write(to: old.appendingPathComponent("note.md"))
        let lines = Lines()
        let (plan, notes): (VaultMovePlan?, [String]) = try withCoreText(marked) {
            let plan = try relocator.place(from: old, to: new) { lines.add($0) }
            if let parked = plan?.parked { try Data("b".utf8).write(to: parked.appendingPathComponent("late.md")) }
            return (plan, plan.map(relocator.finish) ?? [])
        }
        #expect(plan?.parked != nil)
        allMarked(lines.all)
        allMarked(notes)

        let same = VaultRelocator(runner: Fake(), sameVolume: true), moved = Lines()
        let old2 = try temp("old"), new2 = try temp("parent").appendingPathComponent("vault")
        _ = try withCoreText(marked) { try same.place(from: old2, to: new2) { moved.add($0) } }
        allMarked(moved.all)
    }

    @Test("CF-222 a failed move and a failed adoption say why") func failures() throws {
        let relocator = VaultRelocator(runner: Fake(), sameVolume: false)
        let old = try temp("old"), new = try temp("parent").appendingPathComponent("vault")
        let parked = vaultParking(old)
        try FileManager.default.createDirectory(at: parked, withIntermediateDirectories: true)
        let move = withCoreText(marked) { () -> String in
            do { _ = try relocator.place(from: old, to: new) { _ in }; return "" } catch { return "\(error)" }
        }
        allMarked([move])

        let lines = Lines()
        let adopt = withCoreText(marked) { () -> String in
            do { _ = try relocator.adopt(try temp("empty"), remote: "https://github.com/acme/x.git") { lines.add($0) }; return "" } catch { return "\(error)" }
        }
        allMarked([adopt])
        allMarked(lines.all)
    }

    @Test("CF-222 the vault sync: a refused or busy move, a repo that is not private, a move in progress") func sync() async throws {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json")
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake())
        await sync.ensure(["Storefront"])
        let current = await sync.folder("Storefront")
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        let refused: String = await withCoreText(marked) {
            do { _ = try await sync.relocate("Storefront", to: current, mode: .move, obsidianRunning: false); return "" } catch { return "\(error)" }
        }
        allMarked([refused])
        let busy: String = await withCoreText(marked) {
            do { _ = try await sync.relocate("Storefront", to: try temp("new").appendingPathComponent("v"), mode: .move, obsidianRunning: true); return "" }
            catch { return "\(error)" }
        }
        allMarked([busy])
        // A repo that is not private: the push refuses, and the status line says why.
        #expect(await sync.createRepo(project: "Storefront", owner: "acme") == nil)
        await withCoreText(marked) { _ = await sync.push(now: Date(), force: true) }
        allMarked(await sync.status().compactMap(\.problem))
    }

    @Test("CF-222 every kind of models problem") func models() {
        let sonnet = ModelPick(provider: "claudeAgent", model: "sonnet"), opus = ModelPick(provider: "claudeAgent", model: "opus")
        let sol = ModelPick(provider: "codex", model: "gpt-6.2-sol"), neon = ModelPick(provider: "antigravity", model: "gemini-4-neon")
        var s = AppSettings()
        s.models[.builder] = opus; s.models[.verifier] = sonnet                          // the verifier on the builder's provider
        s.models[.planner] = ModelPick(provider: "codex", model: "gpt-0", effort: .xhigh) // an effort codex does not take, an unknown model
        s.models[.brief] = ModelPick(provider: "antigravity", model: "gemini-4-neon", effort: .low) // no efforts at all
        s.models.fallback["planner"] = [sol, neon, opus, ModelPick(provider: "fourthai", model: "f-1")] // too many, codex twice
        s.quota.down = 0.5; s.quota.up = 0.4; s.quota.coolDownMinutes = -1
        var r = RepoSettings(); r.models = ["decider": opus]; s.repos["acme/garden"] = r
        var garden = ProjectStep9(); garden.wip = 2; garden.graphify = true; garden.vaultPath = "/a"; garden.models = ["builder": sol, "planner": sol]
        var gardens = ProjectStep9(); gardens.wip = 3; gardens.graphify = false; gardens.vaultPath = "/b"; gardens.models = ["builder": neon]
        let config = ["acme/garden": ["builder": opus]]
        let found = withCoreText(marked) {
            modelSettingsProblems(s, projects: ["Garden": garden, "Gardens": gardens], known: ["codex": ["gpt-6.2-sol"]],
                                  businessOf: { _ in "garden" }, configPicks: config)
        }
        #expect(found.count >= 10)
        allMarked(found)
        // The places and scopes inside a problem are translated too.
        #expect(found.contains { $0.contains("PT:the %@") || $0.contains("PT:the ") })
        var band = AppSettings(); band.quota.down = 2
        let outside = withCoreText(marked) { modelSettingsProblems(band, projects: [:], known: nil) }
        #expect(outside == ["PT:The quota band must lie between 0 % and 100 %."])
        // No hook: today's English, the percent signs included.
        #expect(modelSettingsProblems(band, projects: [:], known: nil) == ["The quota band must lie between 0 % and 100 %."])
        s = AppSettings(); s.quota.down = 0.5; s.quota.up = 0.4
        #expect(modelSettingsProblems(s, projects: [:], known: nil)
                == ["The quota band must switch down below a smaller share than the one it comes back above (now 50 % and 40 %)."])
    }
}
