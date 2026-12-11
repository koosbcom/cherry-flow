import Foundation
import Testing
@testable import CherryCore

// Reviewer's adversarial tests for step 9 part 1. Each test asserts the SAFE outcome; a failure is a finding.

private final class Runner: CommandRunner, @unchecked Sendable {
    var bare: URL?
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.prefix(3) == ["gh", "repo", "view"] { return CommandResult(status: 0, out: "PRIVATE\n", err: "") }
        if args.prefix(3) == ["gh", "repo", "create"], let bare {
            return ProcessRunner().run(["git", "remote", "add", "origin", bare.path], in: dir)
        }
        return ProcessRunner().run(args, in: dir)
    }
}

private func temp(_ n: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("atk-\(n)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
}
@discardableResult private func git(_ args: String..., in dir: URL) -> CommandResult { ProcessRunner().run(["git"] + args, in: dir) }
private func exists(_ u: URL, _ rel: String = "") -> Bool { FileManager.default.fileExists(atPath: rel.isEmpty ? u.path : u.appendingPathComponent(rel).path) }
private func read(_ u: URL) -> String { (try? String(contentsOf: u, encoding: .utf8)) ?? "<missing>" }

private func setUp(repo: Bool = true, project: String = "Storefront", root: URL? = nil, bare: URL? = nil) async throws -> (sync: VaultSync, runner: Runner, old: URL, bare: URL, root: URL) {
    let root = try root ?? temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json"), r = Runner()
    let bare = try bare ?? { let b = try temp("bare"); git("init", "-q", "--bare", "-b", "main", in: b); return b }()
    r.bare = bare
    let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: r)
    await sync.add(lockEvent(project: project, feature: "Saved cart", draft: "f1", at: noon))
    _ = await sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
    if repo { #expect(await sync.createRepo(project: project, owner: "acme") == nil) }
    return (sync, r, root.appendingPathComponent(project), bare, root)
}

/// Blocks a sync thread until an async closure finishes.
private func blocking(_ body: @escaping @Sendable () async -> Void) {
    let s = DispatchSemaphore(value: 0)
    Task.detached { await body(); s.signal() }
    s.wait()
}

@Suite(.serialized) struct VaultRelocateAttackTests {
    @Test("ATK1 an edit to a note in the old folder during a cross-disk copy is not lost") func editDuringCopy() async throws {
        let (sync, _, old, _, _) = try await setUp()
        let note = "Decisions log.md"
        let new = try temp("other-disk").appendingPathComponent("Storefront")
        let wrote = Box()
        _ = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false, sameVolume: false) { line in
            // Sergio saves a note in another editor (or a dispatcher thread writes one) while the copy is checked.
            // (A move that has already taken the old path away leaves nothing to write to: that is the safe outcome.)
            if line.hasPrefix("Checking the copy"), let h = try? FileHandle(forWritingTo: old.appendingPathComponent(note)) {
                h.seekToEndOfFile()
                h.write("SERGIO-EDIT-DURING-MOVE\n".data(using: .utf8)!); try! h.close()
                wrote.s = "yes"
            }
        }
        let survived = read(new.appendingPathComponent(note)).contains("SERGIO-EDIT-DURING-MOVE") || read(old.appendingPathComponent(note)).contains("SERGIO-EDIT-DURING-MOVE")
        #expect(wrote.s.isEmpty || survived, "edit lost: old exists=\(exists(old))")
    }

    @Test("ATK2 a stale configure arriving after the app's fresh one does not send the sync back to the old folder") func staleConfigureAfterFresh() async throws {
        let (sync, _, old, _, _) = try await setUp()
        let new = try temp("new").appendingPathComponent("Storefront vault")
        _ = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false)
        await sync.configure(folders: ["Storefront": new], settings: VaultSyncSettings())   // relocateVault's configure
        await sync.configure(folders: [:], settings: VaultSyncSettings())                    // syncVaults' Task, captured before the save
        await sync.ensure(["Storefront"])
        #expect(await sync.folder("Storefront").standardizedFileURL == new.standardizedFileURL)
        #expect(!exists(old), "a fresh empty vault was created at the old folder")
    }

    @Test("ATK3 moving a vault into the vault root under another (not yet known to the sync) project's name is refused") func moveIntoOtherProjectsDefault() async throws {
        let (sync, _, _, _, root) = try await setUp()
        // imports.json names Billing (its old vault waits to be imported).
        let billingOld = try temp("billing-old"); try "billing notes\n".write(to: billingOld.appendingPathComponent("b.md"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(["Billing": billingOld.path]).write(to: root.appendingPathComponent("imports.json"))
        let target = root.appendingPathComponent("Billing")
        let problems = await sync.checkFolder("Storefront", url: target, mode: .move)
        if problems.isEmpty {
            _ = try await sync.relocate("Storefront", to: target, mode: .move, obsidianRunning: false)
            await sync.configure(folders: ["Storefront": target], settings: VaultSyncSettings())
            await sync.ensure(["Storefront", "Billing"])
            let billingImported = exists(target, "b.md")
            await sync.add(lockEvent(project: "Billing", feature: "Invoices", draft: "b1", at: noon))
            _ = await sync.drain(now: noon.addingTimeInterval(30), jitter: 0)
            let mixed = read(target.appendingPathComponent("Decisions log.md"))
            print("ATK3 Storefront vault decisions log now holds Billing's: \(mixed.contains("Invoices")) and Storefront's: \(mixed.contains("Saved cart"))")
            let fb = await sync.folder("Billing").path, repos = await sync.state.repos, imported = await sync.state.imported
            #expect(Bool(false), "accepted; folder(Billing)=\(fb) importedFile=\(billingImported) importedSet=\(imported) repos=\(repos)")
        }
    }

    @Test("ATK4 two projects moved at once to the same empty folder never delete either vault") func twoMovesSameTarget() async throws {
        var lost = 0, tries = 0
        for _ in 0..<40 {
            tries += 1
            let root = try temp("vaults")
            let a = try await setUp(repo: false, project: "Alpha", root: root)
            // Same sync: add Beta to it.
            await a.sync.add(lockEvent(project: "Beta", feature: "Gift card", draft: "g1", at: noon))
            _ = await a.sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
            let target = try temp("shared")   // exists, empty
            async let x: [String]? = try? a.sync.relocate("Alpha", to: target, mode: .move, obsidianRunning: false, sameVolume: true)
            async let y: [String]? = try? a.sync.relocate("Beta", to: target, mode: .move, obsidianRunning: false, sameVolume: true)
            _ = await (x, y)
            let alphaSomewhere = exists(root.appendingPathComponent("Alpha"), ".git") || (exists(target, ".git") && read(target.appendingPathComponent("INDEX.md")).contains("Alpha"))
            let betaSomewhere = exists(root.appendingPathComponent("Beta"), ".git") || (exists(target, ".git") && read(target.appendingPathComponent("INDEX.md")).contains("Beta"))
            if !alphaSomewhere || !betaSomewhere { lost += 1 }
        }
        #expect(lost == 0, "lost a vault in \(lost)/\(tries) runs")
    }

    @Test("ATK5 adopting an empty folder after local commits that were never pushed keeps them or refuses") func adoptDropsUnpushed() async throws {
        let (sync, _, old, _, _) = try await setUp()
        #expect(await sync.push(now: noon, force: true)["Storefront"] == .pushed)
        await sync.add(lockEvent(project: "Storefront", feature: "Wish list", draft: "f2", at: noon))
        _ = await sync.drain(now: noon.addingTimeInterval(20), jitter: 0)    // committed, not pushed yet (pushes every 5 min)
        try "my own unsaved thoughts\n".write(to: old.appendingPathComponent("Mine.md"), atomically: true, encoding: .utf8)
        let target = try temp("empty")
        let notes = try await sync.relocate("Storefront", to: target, mode: .adopt, obsidianRunning: false)
        let inNew = read(target.appendingPathComponent("Decisions log.md")).contains("Wish list")
        #expect(inNew || !notes.isEmpty, "the Wish list commit and Mine.md stay only in the abandoned old folder, with no note: notes=\(notes)")
    }

    @Test("ATK6 a folder holding only .DS_Store can be adopted (clone)") func adoptDSStore() async throws {
        let (sync, _, _, _, _) = try await setUp()
        #expect(await sync.push(now: noon, force: true)["Storefront"] == .pushed)
        let target = try temp("ds"); try Data([0]).write(to: target.appendingPathComponent(".DS_Store"))
        #expect(await sync.checkFolder("Storefront", url: target, mode: .adopt).isEmpty)
        do { _ = try await sync.relocate("Storefront", to: target, mode: .adopt, obsidianRunning: false) }
        catch { Issue.record("adopt failed: \(error)") }
    }

    @Test("ATK7 createRepo during a move is paused like push, or the repo stays linked") func createRepoDuringMove() async throws {
        let (sync, _, old, _, _) = try await setUp(repo: false)
        let new = try temp("other-disk").appendingPathComponent("Storefront")
        _ = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false, sameVolume: false) { line in
            if line.hasPrefix("Checking the copy") { blocking { _ = await sync.createRepo(project: "Storefront", owner: "acme") } }
        }
        let repos = await sync.state.repos
        let origin = git("remote", "get-url", "origin", in: new)
        #expect(repos["Storefront"] == nil || origin.status == 0, "repo recorded (\(repos)) but the moved vault has no origin; old exists=\(exists(old))")
    }

    @Test("ATK8 odd files survive a cross-disk copy byte for byte") func oddFiles() async throws {
        let (sync, _, old, _, _) = try await setUp()
        let fm = FileManager.default
        try fm.createDirectory(at: old.appendingPathComponent("empty dir/inner empty"), withIntermediateDirectories: true)
        try "ignored\n".write(to: old.appendingPathComponent("secret.tmp"), atomically: true, encoding: .utf8)
        try "*.tmp\n".write(to: old.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "nl\n".write(to: old.appendingPathComponent("odd\nname ü #.md"), atomically: true, encoding: .utf8)
        try "ro\n".write(to: old.appendingPathComponent("readonly.md"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: old.appendingPathComponent("readonly.md").path)
        try fm.createSymbolicLink(atPath: old.appendingPathComponent("link-in").path, withDestinationPath: "INDEX.md")
        let new = try temp("other-disk").appendingPathComponent("Storefront")
        let before = ProcessRunner().run(["bash", "-c", "cd '\(old.path)' && find . -printf '%P %y %m %s\\n' | sort | md5sum"], in: old).out
        _ = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false, sameVolume: false)
        let after = ProcessRunner().run(["bash", "-c", "cd '\(new.path)' && find . -printf '%P %y %m %s\\n' | sort | md5sum"], in: new).out
        #expect(before == after)
        #expect(read(new.appendingPathComponent("secret.tmp")) == "ignored\n")
    }

    @Test("ATK9 move targets: own child, a symlink to the vault, a missing parent, the vault's parent") func targets() async throws {
        let (sync, _, old, _, _) = try await setUp()
        #expect(!(await sync.checkFolder("Storefront", url: old.appendingPathComponent("sub"), mode: .move)).isEmpty)
        let link = try temp("l").appendingPathComponent("link"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        #expect(await sync.checkFolder("Storefront", url: link, mode: .move) == [.sameFolder])
        #expect(!(await sync.checkFolder("Storefront", url: link.appendingPathComponent("x"), mode: .move)).isEmpty)
        #expect(!(await sync.checkFolder("Storefront", url: old.deletingLastPathComponent(), mode: .move)).isEmpty)
        let deep = try temp("deep").appendingPathComponent("a/b/c/Storefront")
        _ = try await sync.relocate("Storefront", to: deep, mode: .move, obsidianRunning: false, sameVolume: false)
        #expect(exists(deep, ".git") && !exists(old))
    }

    @Test("ATK10 a crash while the old folder is deleted (after a good copy) does not make the sync start a new empty vault there") func crashDuringDelete() async throws {
        // Simulated: the copy is complete in `new`, the old folder lost its .git before the app died, the path was never switched.
        let (sync, _, old, _, _) = try await setUp()
        let new = try temp("other-disk").appendingPathComponent("Storefront")
        try FileManager.default.copyItem(at: old, to: new)
        try FileManager.default.removeItem(at: old.appendingPathComponent(".git"))
        await sync.ensure(["Storefront"])
        let fresh = git("log", "--oneline", in: old).out
        #expect(!exists(old, ".git"), "ensure made a new repo in the half-deleted old folder: \(fresh)")
    }

    @Test("ATK11 another project cannot adopt a folder while a move is copying into it") func adoptInFlightTarget() async throws {
        let root = try temp("vaults")
        let a = try await setUp(repo: false, project: "Alpha", root: root)
        let sync = a.sync
        await sync.add(lockEvent(project: "Beta", feature: "Gift card", draft: "g1", at: noon))
        _ = await sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
        let target = try temp("disk2").appendingPathComponent("Vault")
        let betaResult = Box()
        do {
            _ = try await sync.relocate("Alpha", to: target, mode: .move, obsidianRunning: false, sameVolume: false) { line in
                if line.hasPrefix("Checking the copy") {
                    blocking {
                        do { _ = try await sync.relocate("Beta", to: target, mode: .adopt, obsidianRunning: false); betaResult.s = "adopted" }
                        catch { betaResult.s = "refused: \(error)" }
                        await sync.add(lockEvent(project: "Beta", feature: "Loyalty", draft: "g2", at: noon))
                        _ = await sync.drain(now: noon.addingTimeInterval(40), jitter: 0)
                    }
                }
            }
        } catch { print("ATK11 Alpha move: \(error)") }
        let betaFolder = await sync.folder("Beta")
        print("ATK11 beta=\(betaResult.s) betaFolder=\(betaFolder.path) exists=\(exists(betaFolder)) alphaOld=\(exists(root.appendingPathComponent("Alpha"), ".git"))")
        #expect(betaResult.s.hasPrefix("refused") || exists(betaFolder, ".git"), "Beta adopted Alpha's in-flight copy and its vault (with the Loyalty event) was then deleted")
    }
}

private final class Box: @unchecked Sendable { var s = "" }
