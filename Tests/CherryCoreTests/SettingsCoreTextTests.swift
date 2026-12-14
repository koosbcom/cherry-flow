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
    /// `git fsck` fails with no words, so the check falls back to its exit status.
    var failFsck = false
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if failFsck, args.prefix(2) == ["git", "fsck"] { return CommandResult(status: 1, out: "", err: "") }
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
        allMarked(await withCoreText(marked) { await sync.status().compactMap(\.problem) })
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

    /// A sync file holding one problem of each kind, `.pushFailed("")` included, with a repo per project so `status()` lists them.
    private static let kinds: [String: VaultProblem] = [
        "A": .conflict, "B": .notPrivate(repo: "acme/b", visibility: "public"), "C": .pushFailed(""), "D": .pushFailed("rejected"),
        "E": .message(key: "The vault folder %@ is missing. Pick it again in Settings.", args: ["/v"]),
    ]
    private func savedSync(hook: CoreTextHook?) async throws -> (root: URL, file: URL) {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json")
        // A real push saves its problem: gh says the repo is public.
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake())
        await sync.ensure(["Storefront"])
        #expect(await sync.createRepo(project: "Storefront", owner: "acme") == nil)
        if let hook { await withCoreText(hook) { _ = await sync.push(now: Date(), force: true) } } else { _ = await sync.push(now: Date(), force: true) }
        // Then one problem of each kind, saved the same way.
        let save = {
            var state = try JSONDecoder().decode(VaultSyncState.self, from: Data(contentsOf: file))
            for (project, problem) in Self.kinds { state.problems[project] = problem; state.repos[project] = "acme/\(project)" }
            try JSONEncoder().encode(state).write(to: file)
        }
        if let hook { try withCoreText(hook, save) } else { try save() }
        return (root, file)
    }

    private func problems(_ root: URL, _ file: URL) async -> [String: String] {
        let statuses = await VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake()).status()
        return Dictionary(uniqueKeysWithValues: statuses.compactMap { s in s.problem.map { (s.project, $0) } })
    }

    @Test("CF-222 F1 (a) a problem saved with no hook shows translated when reopened under the hook") func savedThenTranslated() async throws {
        let (root, file) = try await savedSync(hook: nil)
        let shown = await withCoreText(marked) { await problems(root, file) }
        #expect(shown.count == 6)
        allMarked(Array(shown.values))
        #expect(shown["C"] == "PT:Push failed: ")
        #expect(shown["B"] == "PT:acme/b is PT:public, not private: nothing is pushed to it.")
    }

    @Test("CF-222 F1 (b) a problem saved under the hook shows in plain English when reopened without it") func savedThenEnglish() async throws {
        let (root, file) = try await savedSync(hook: marked)
        let shown = await problems(root, file)
        #expect(shown.count == 6)
        #expect(!shown.values.contains { $0.contains("PT:") })
        #expect(shown["A"] == "Conflict with GitHub: resolve it in the vault folder; pushes wait until then.")
        #expect(shown["B"] == "acme/b is public, not private: nothing is pushed to it.")
        #expect(shown["C"] == "Push failed: ")
        #expect(shown["D"] == "Push failed: rejected")
        #expect(shown["E"] == "The vault folder /v is missing. Pick it again in Settings.")
        #expect(shown["Storefront"]?.hasSuffix(" is public, not private: nothing is pushed to it.") == true)
    }

    @Test("CF-222 F1 (c) a problem saved as plain text by an older build decodes and shows unchanged") func legacyText() async throws {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json")
        let old = "Conflict with GitHub: resolve it in the vault folder; pushes wait until then."
        try Data(#"{"repos":{"Storefront":"acme/s"},"problems":{"Storefront":"\#(old)"}}"#.utf8).write(to: file)
        let state = try JSONDecoder().decode(VaultSyncState.self, from: Data(contentsOf: file))
        #expect(state.problems == ["Storefront": .text(old)])
        #expect(await problems(root, file) == ["Storefront": old])
        #expect(await withCoreText(marked) { await problems(root, file) } == ["Storefront": old])
    }

    @Test("CF-222 F1 a problem the vault itself raises is kept as a fact") func readyProblem() async throws {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json")
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake())
        let folder = await sync.folder("Storefront")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("loose.md")) // files, no git: not made a vault
        await sync.ensure(["Storefront"])
        let english = await sync.status().first { $0.project == "Storefront" }?.problem
        #expect(english?.hasSuffix("holds files but is not a git repo, so Cherry Flow does not make it a vault by itself.") == true)
        allMarked(await withCoreText(marked) { await sync.status().compactMap(\.problem) })
    }

    @Test("CF-222 F2 a move, an adoption and a busy vault through VaultSync keep the hook in their file work") func throughSync() async throws {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json")
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake())
        await sync.ensure(["Storefront"])
        let old = await sync.folder("Storefront")
        try FileManager.default.createDirectory(at: old.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: old.appendingPathComponent("note.md"))
        let lines = Lines()
        _ = try await withCoreText(marked) {
            try await sync.relocate("Storefront", to: try temp("other").appendingPathComponent("v"), mode: .move, obsidianRunning: false,
                                    sameVolume: false) { lines.add($0) }
        }
        #expect(lines.all.count >= 4) // set aside, copy, check, remove
        allMarked(lines.all)

        let adopted = Lines()
        let notes = try await withCoreText(marked) {
            try await sync.relocate("Storefront", to: try temp("adopt").appendingPathComponent("v"), mode: .adopt, obsidianRunning: false) { adopted.add($0) }
        }
        allMarked(notes) // no repo: the old vault stays where it is

        await sync.pause("Storefront")
        let busy = await withCoreText(marked) { await sync.createRepo(project: "Storefront", owner: "acme") }
        allMarked([busy ?? ""])
        await sync.resume("Storefront")
    }

    @Test("CF-222 F4 role and effort names in a models problem follow the language; providers and models do not") func roleWords() {
        var s = AppSettings()
        s.models[.planner] = ModelPick(provider: "codex", model: "gpt-6.2-sol", effort: .xhigh)
        let pt = withCoreText(marked) { modelSettingsProblems(s, projects: [:], known: nil) }
        #expect(pt.count == 1)
        #expect(pt[0].contains("PT:xhigh") && pt[0].contains("PT:planner") && pt[0].contains("PT:low, PT:medium, PT:high") && pt[0].hasPrefix("PT:"))
        #expect(pt[0].contains("codex"))
        #expect(modelSettingsProblems(s, projects: [:], known: nil)
                == ["codex takes only the efforts low, medium, high, not xhigh (chosen for the planner)."])
    }

    @Test("CF-222 F5 a visibility and git's missing words are translated; git's own words are not") func fragments() throws {
        let p = VaultProblem.notPrivate(repo: "acme/v", visibility: "internal")
        #expect(withCoreText(marked) { p.text } == "PT:acme/v is PT:internal, not private: nothing is pushed to it.")
        #expect(p.text == "acme/v is internal, not private: nothing is pushed to it.")
        #expect(VaultProblem.notPrivate(repo: "acme/v", visibility: "secret").text.contains("secret"))

        let runner = Fake(); runner.failFsck = true
        let old = try temp("old"), new = try temp("parent").appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: old.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let said = withCoreText(marked) { () -> String in
            do { _ = try VaultRelocator(runner: runner, sameVolume: true).place(from: old, to: new) { _ in }; return "" } catch { return "\(error)" }
        }
        #expect(said.hasPrefix("PT:") && said.contains("PT:git fsck found a problem: PT:status 1"))
    }

    @Test("CF-222 F7 the copy-check counts are grouped by locale once translated, plain digits in English") func counts() {
        let key = "The copy has %@ files and folders, the old folder %@."
        #expect(shownCount(12345, key) == "12345")
        #expect(withCoreText(marked) { shownCount(12345, key) } == shownNumber(12345))
        #expect(withCoreText({ _, _ in "A cópia tem %@ arquivos e pastas; a pasta antiga, %@." }) { shownCount(12345, key) }
                == shownNumber(12345))
    }
}
