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

    @Test("CF-222 F1 a saved vault problem shows in the language of whoever reads it, old English files included") func savedProblems() async throws {
        let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json")
        let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake())
        await sync.ensure(["Storefront"])
        #expect(await sync.createRepo(project: "Storefront", owner: "acme") == nil)
        _ = await sync.push(now: Date(), force: true) // English, no hook
        let saved = await sync.status().compactMap(\.problem)
        #expect(saved.count == 1)
        let english = try #require(saved.first)
        #expect(english.hasSuffix(" is public, not private: nothing is pushed to it."))
        let repo = String(english[..<(try #require(english.range(of: " is public"))).lowerBound])
        let reopened = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake())
        let shown = await withCoreText(marked) { await reopened.status().compactMap(\.problem) }
        #expect(shown == ["PT:\(repo) is PT:public, not private: nothing is pushed to it."])
        let plain = await VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: Fake()).status().compactMap(\.problem)
        #expect(plain == [english])

        // A file from before problems were facts holds text in the language shown then. Cherry Flow's own problems are read
        // back as facts and written in today's language; other text shows as it was saved.
        let old = #"{"problems":{"A":"Conflict with GitHub: resolve it in the vault folder; pushes wait until then.","B":"Push failed: rejected","C":"acme/v is public, not private: nothing is pushed to it.","D":"/v holds files but is not a git repo, so Cherry Flow does not make it a vault by itself.","E":"INDEX.md had no usable block"}}"#
        let state = try JSONDecoder().decode(VaultSyncState.self, from: Data(old.utf8))
        #expect(state.problems["A"] == .conflict && state.problems["E"] == .saved("INDEX.md had no usable block"))
        let again = try JSONDecoder().decode(VaultSyncState.self, from: JSONEncoder().encode(state))
        #expect(again.problems == state.problems)
        let inPT = withCoreText(marked) { state.problems.mapValues(\.text) }
        #expect(inPT["A"] == "PT:Conflict with GitHub: resolve it in the vault folder; pushes wait until then.")
        #expect(inPT["B"] == "PT:Push failed: rejected")
        #expect(inPT["C"] == "PT:acme/v is PT:public, not private: nothing is pushed to it.")
        #expect(inPT["D"] == "PT:/v holds files but is not a git repo, so Cherry Flow does not make it a vault by itself.")
        #expect(inPT["E"] == "INDEX.md had no usable block")
        #expect(state.problems["D"]?.text == "/v holds files but is not a git repo, so Cherry Flow does not make it a vault by itself.")

        // Saved in Portuguese by a build that wrote text: read back as facts and shown in English with no hook.
        let pt: CoreTextHook = { key, table in
            guard table == "Settings" else { return key }
            switch key {
            case "%@ is %@, not private: nothing is pushed to it.": return "%@ é %@, não privado: nada é enviado para ele."
            case "public": return "público"
            case "Push failed: %@": return "O envio falhou: %@"
            case "The vault folder %@ is missing. Pick it again in Settings.": return "A pasta do vault %@ sumiu. Escolha-a de novo em Configurações."
            default: return key
            }
        }
        let written = ["acme/v é público, não privado: nada é enviado para ele.", "O envio falhou: rejected",
                       "A pasta do vault /v sumiu. Escolha-a de novo em Configurações."]
        let facts: [VaultProblem] = withCoreText(pt) { written.compactMap { VaultProblem.fact(saved: $0) } }
        #expect(facts == [.notPrivate(repo: "acme/v", visibility: "public"), .pushFailed("rejected"),
                          .message(key: "The vault folder %@ is missing. Pick it again in Settings.", args: ["/v"])])
        let shownPT: [String] = withCoreText(pt) { written.map { VaultProblem.saved($0).text } }
        #expect(shownPT == written)
        // With no hook at all (English), Portuguese text saved earlier is still read back, and shown in English.
        #expect(written.map { VaultProblem.saved($0).text } == ["acme/v is public, not private: nothing is pushed to it.", "Push failed: rejected",
                                                                 "The vault folder /v is missing. Pick it again in Settings."])
        let ptFile = #"{"problems":{"A":"O envio falhou: rejected"}}"#
        #expect(try JSONDecoder().decode(VaultSyncState.self, from: Data(ptFile.utf8)).problems == ["A": .pushFailed("rejected")])
        #expect(facts.map(\.text) == ["acme/v is public, not private: nothing is pushed to it.", "Push failed: rejected",
                                       "The vault folder /v is missing. Pick it again in Settings."])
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

    @Test("CF-222 F1 the Portuguese forms used to read old files match the Settings catalog") func savedInPortugueseMatchesCatalog() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Settings.xcstrings")
        let strings = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
        for (key, value) in VaultProblem.savedInPortuguese {
            let unit = (((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
            #expect(unit?["value"] as? String == value, "\(key)")
        }
        #expect(Set(VaultProblem.savedKeys).isSubset(of: Set(VaultProblem.savedInPortuguese.keys)))
    }
}
