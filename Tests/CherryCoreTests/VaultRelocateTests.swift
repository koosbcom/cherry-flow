import Foundation
import Testing
@testable import CherryCore

// Step 9, part 1: where each project's vault lives. A move pauses that vault's sync, refuses while git or Obsidian is busy,
// renames on one disk or copies, checks and deletes across disks, and puts everything back on any failure. An adoption uses
// an empty folder or one that is already this project's vault. Real git in temp folders; a bare repo stands in for GitHub.

/// Real git; gh answers "private" and its repo create adds the bare repo as origin. `failFsck` makes `git fsck` fail.
private final class Runner: CommandRunner, @unchecked Sendable {
    var bare: URL?; var failFsck = false
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.prefix(3) == ["gh", "repo", "view"] { return CommandResult(status: 0, out: "PRIVATE\n", err: "") }
        if args.prefix(3) == ["gh", "repo", "create"], let bare {
            return ProcessRunner().run(["git", "remote", "add", "origin", bare.path], in: dir)
        }
        if failFsck, args.prefix(2) == ["git", "fsck"] { return CommandResult(status: 1, out: "", err: "error: missing blob 1234\n") }
        return ProcessRunner().run(args, in: dir)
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
@discardableResult private func git(_ args: String..., in dir: URL) -> CommandResult { ProcessRunner().run(["git"] + args, in: dir) }
private func exists(_ u: URL, _ rel: String = "") -> Bool { FileManager.default.fileExists(atPath: rel.isEmpty ? u.path : u.appendingPathComponent(rel).path) }
/// True when the vault's decisions log names `feature`.
private func logged(_ vault: URL, _ feature: String) -> Bool {
    ((try? String(contentsOf: vault.appendingPathComponent("Decisions log.md"), encoding: .utf8)) ?? "").contains(feature)
}

/// A sync with Storefront's vault written once, and (with `repo`) a private repo whose stand-in is a bare repo.
private func setUp(repo: Bool = true) async throws -> (sync: VaultSync, runner: Runner, old: URL, bare: URL) {
    let root = try temp("vaults"), file = try temp("support").appendingPathComponent("vault-sync.json"), r = Runner()
    let bare = try temp("bare"); git("init", "-q", "--bare", "-b", "main", in: bare)
    r.bare = bare
    let sync = VaultSync(root: root, file: file, fs: LocalVaultFiles(), runner: r)
    await sync.add(lockEvent(project: "Storefront", feature: "Saved cart", draft: "f1", at: noon))
    _ = await sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
    if repo { #expect(await sync.createRepo(project: "Storefront", owner: "acme") == nil) }
    return (sync, r, root.appendingPathComponent("Storefront"), bare)
}

@Suite(.serialized) struct VaultRelocateTests {
    @Test("a move on one disk renames the folder, keeps git and its remote, and the vault is written there next") func moveOneDisk() async throws {
        let (sync, _, old, bare) = try await setUp()
        let new = try temp("new").appendingPathComponent("Storefront vault")
        let lines = Lines()
        let notes = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false) { lines.add($0) }
        #expect(notes.isEmpty)
        #expect(!lines.all.isEmpty)
        #expect(!exists(old))
        #expect(exists(new, ".git") && exists(new, "INDEX.md"))
        #expect(git("remote", "get-url", "origin", in: new).out == bare.path + "\n")
        #expect(await sync.folder("Storefront").standardizedFileURL == new.standardizedFileURL)
        #expect(!(await sync.isPaused("Storefront")))
        await sync.add(lockEvent(project: "Storefront", feature: "Wish list", draft: "f2", at: noon))
        #expect(await sync.drain(now: noon.addingTimeInterval(10), jitter: 0).isEmpty)
        #expect(logged(new, "Wish list"))
        #expect(!exists(old))
        // A stale configure from the app (before it saved the new path) does not send the sync back to the old folder.
        await sync.configure(folders: [:], settings: VaultSyncSettings())
        #expect(await sync.folder("Storefront").standardizedFileURL == new.standardizedFileURL)
        await sync.ensure(["Storefront"])
        #expect(!exists(old))
    }

    @Test("a move across disks copies, checks the copy, then deletes the old folder") func moveOtherDisk() async throws {
        let (sync, _, old, bare) = try await setUp()
        let new = try temp("other-disk").appendingPathComponent("Storefront")
        _ = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false, sameVolume: false)
        #expect(!exists(old))
        #expect(exists(new, ".git") && exists(new, "Decisions log.md"))
        #expect(git("remote", "get-url", "origin", in: new).out == bare.path + "\n")
        #expect(git("fsck", "--connectivity-only", in: new).status == 0)
    }

    @Test("across disks the old folder is set aside while copying; a write into it meanwhile fails the check and nothing is lost") func writtenWhileCopying() async throws {
        let (sync, _, old, _) = try await setUp()
        let new = try temp("other-disk").appendingPathComponent("Storefront")
        let parked = vaultParking(old)
        await #expect(throws: VaultRelocateError.self) { try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false, sameVolume: false) { line in
            // An editor that still had a note open writes into the folder set aside.
            if line.hasPrefix("Checking the copy") {
                #expect(!exists(old) && exists(parked))
                try? "late edit\n".write(to: parked.appendingPathComponent("Late.md"), atomically: true, encoding: .utf8)
            }
        } }
        #expect(exists(old, "Late.md") && exists(old, ".git"))
        #expect(!exists(parked) && !exists(new))
        #expect(await sync.folder("Storefront").standardizedFileURL == old.standardizedFileURL)
    }

    @Test("a move is refused while git holds its index lock, while Obsidian runs, or while a push runs; nothing moves") func refusedBusy() async throws {
        let (sync, _, old, _) = try await setUp()
        try Data().write(to: old.appendingPathComponent(".git/index.lock"))
        let new = try temp("new").appendingPathComponent("Storefront")
        await #expect(throws: VaultRelocateError.self) { try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false) }
        #expect(exists(old, ".git") && !exists(new))
        #expect(!(await sync.isPaused("Storefront")))
        #expect(await sync.folder("Storefront").standardizedFileURL == old.standardizedFileURL)
        let blockers = vaultMoveBlockers(vault: old, obsidianRunning: true, pushing: true)
        #expect(blockers.count == 3)
        #expect(blockers.contains { $0.contains("index.lock") })
        #expect(blockers.contains { $0.contains("Obsidian") })
        try FileManager.default.removeItem(at: old.appendingPathComponent(".git/index.lock"))
        #expect(vaultMoveBlockers(vault: old, obsidianRunning: false, pushing: false).isEmpty)
        await #expect(throws: VaultRelocateError.self) { try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: true) }
        #expect(exists(old, ".git") && !exists(new))
    }

    @Test("a copy that fails its check is removed and the old folder stays as it was, in use") func failedVerify() async throws {
        let (sync, r, old, _) = try await setUp()
        let before = try FileManager.default.subpathsOfDirectory(atPath: old.path).sorted()
        let new = try temp("other-disk").appendingPathComponent("Storefront")
        r.failFsck = true
        do {
            _ = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false, sameVolume: false)
            Issue.record("the move should fail")
        } catch let e as VaultRelocateError {
            #expect(e.description.contains(old.path))
            #expect(e.description.contains("fsck"))
        }
        #expect(!exists(new))
        #expect(try FileManager.default.subpathsOfDirectory(atPath: old.path).sorted() == before)
        #expect(await sync.folder("Storefront").standardizedFileURL == old.standardizedFileURL)
        #expect(!(await sync.isPaused("Storefront")))
        // On one disk too: the rename is undone.
        do { _ = try await sync.relocate("Storefront", to: new, mode: .move, obsidianRunning: false); Issue.record("the move should fail") } catch {}
        #expect(!exists(new))
        #expect(try FileManager.default.subpathsOfDirectory(atPath: old.path).sorted() == before)
    }

    @Test("adopting an empty folder makes the vault there and leaves the old one alone; with a repo, it is cloned") func adoptEmpty() async throws {
        let local = try await setUp(repo: false)
        let empty = try temp("empty")
        _ = try await local.sync.relocate("Storefront", to: empty, mode: .adopt, obsidianRunning: false)
        #expect(exists(empty, ".git") && exists(empty, "INDEX.md"))
        #expect(exists(local.old, ".git") && logged(local.old, "Saved cart"))
        #expect(await local.sync.folder("Storefront").standardizedFileURL == empty.standardizedFileURL)

        let (sync, _, old, bare) = try await setUp()
        #expect(await sync.push(now: noon, force: true)["Storefront"] == .pushed)
        let target = try temp("empty")
        _ = try await sync.relocate("Storefront", to: target, mode: .adopt, obsidianRunning: false)
        #expect(git("remote", "get-url", "origin", in: target).out == bare.path + "\n")
        #expect(logged(target, "Saved cart"))
        #expect(exists(old, ".git"))
    }

    @Test("adopting a folder that is already this project's vault keeps it; another repo's folder is refused") func adoptRepo() async throws {
        let (sync, _, old, bare) = try await setUp()
        #expect(await sync.push(now: noon, force: true)["Storefront"] == .pushed)
        let copy = try temp("copy"); try FileManager.default.removeItem(at: copy); git("clone", "-q", bare.path, copy.path, in: old)
        #expect(await sync.checkFolder("Storefront", url: copy, mode: .adopt).isEmpty)
        _ = try await sync.relocate("Storefront", to: copy, mode: .adopt, obsidianRunning: false)
        #expect(await sync.folder("Storefront").standardizedFileURL == copy.standardizedFileURL)
        #expect(exists(old, ".git"))

        let other = try temp("other"); git("init", "-q", "-b", "main", in: other)
        git("remote", "add", "origin", "https://github.com/acme/brochure-vault.git", in: other)
        #expect(await sync.checkFolder("Storefront", url: other, mode: .adopt) == [.otherRemote("https://github.com/acme/brochure-vault.git")])
        await #expect(throws: VaultRelocateError.self) { try await sync.relocate("Storefront", to: other, mode: .adopt, obsidianRunning: false) }
        #expect(await sync.folder("Storefront").standardizedFileURL == copy.standardizedFileURL)

        // A folder with notes but no git is not a vault of this project.
        let notes = try temp("notes"); try "x\n".write(to: notes.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        #expect(await sync.checkFolder("Storefront", url: notes, mode: .adopt) == [.notEmpty])
        #expect(await sync.checkFolder("Storefront", url: notes, mode: .move) == [.notEmpty])
        #expect(await sync.checkFolder("Storefront", url: copy, mode: .move) == [.sameFolder])
    }

    @Test("a GitHub origin matches the project's repo whatever its form") func githubOrigin() throws {
        let home = URL(fileURLWithPath: "/Users/s"), r = Runner()
        let f = try temp("ssh"); git("init", "-q", "-b", "main", in: f)
        git("remote", "add", "origin", "git@github.com:acme/storefront-vault.git", in: f)
        #expect(vaultFolderProblems(f, current: URL(fileURLWithPath: "/nowhere/Storefront"), mode: .adopt, repo: "acme/storefront-vault", remote: nil, runner: r, home: home).isEmpty)
        let other = vaultFolderProblems(f, current: URL(fileURLWithPath: "/nowhere/Storefront"), mode: .adopt, repo: "acme/brochure-vault", remote: nil, runner: r, home: home)
        // (git may rewrite the URL through a url.<base>.insteadOf setting, so only its repo is checked.)
        guard case .otherRemote(let origin)? = other.first, other.count == 1 else { Issue.record("expected one other remote, got \(other)"); return }
        #expect(githubRepo(fromRemote: origin) == "acme/storefront-vault")
        // No repo yet: only a vault with no remote is this project's.
        git("remote", "remove", "origin", in: f)
        #expect(vaultFolderProblems(f, current: URL(fileURLWithPath: "/nowhere/Storefront"), mode: .adopt, repo: nil, remote: nil, runner: r, home: home).isEmpty)
        #expect(vaultFolderProblems(f, current: URL(fileURLWithPath: "/nowhere/Storefront"), mode: .adopt, repo: "acme/storefront-vault", remote: nil, runner: r, home: home) == [.otherRemote("")])
    }

    @Test("a folder inside another repo or Obsidian vault, or holding one, is refused") func nested() throws {
        let home = URL(fileURLWithPath: "/Users/s"), r = Runner(), current = URL(fileURLWithPath: "/nowhere/Storefront")
        let vault = try temp("obsidian"); try FileManager.default.createDirectory(at: vault.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let inside = vault.appendingPathComponent("Projects/Storefront")
        #expect(vaultFolderProblems(inside, current: current, mode: .move, repo: nil, remote: nil, runner: r, home: home) == [.nested(vault.path)])
        let repo = try temp("repo"); git("init", "-q", in: repo)
        let deep = repo.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        #expect(vaultFolderProblems(deep, current: current, mode: .adopt, repo: nil, remote: nil, runner: r, home: home) == [.nested(repo.path)])
        let parent = try temp("parent")
        let child = parent.appendingPathComponent("Notes/Old vault")
        try FileManager.default.createDirectory(at: child.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        #expect(vaultFolderProblems(parent, current: current, mode: .adopt, repo: nil, remote: nil, runner: r, home: home).contains(.containsRepoOrVault(child.path)))
        // Another project's vault folder is not this one's.
        let taken = try temp("taken")
        #expect(vaultFolderProblems(taken, current: current, mode: .adopt, repo: nil, remote: nil, taken: [taken], runner: r, home: home) == [.notEmpty])
    }

    @Test("cloud folders and ~/Library are refused; the default vault root is not") func cloud() {
        let home = URL(fileURLWithPath: "/Users/s"), r = Runner(), current = URL(fileURLWithPath: "/Users/s/Documents/Cherry Flow Vaults/Storefront")
        func problems(_ p: String) -> [VaultFolderProblem] {
            vaultFolderProblems(URL(fileURLWithPath: p), current: current, mode: .move, repo: nil, remote: nil, runner: r, home: home).filter { $0 != .notWritable }
        }
        #expect(problems("/Users/s/Library/Mobile Documents/com~apple~CloudDocs/Storefront") == [.cloudSynced("iCloud Drive")])
        #expect(problems("/Users/s/Library/CloudStorage/Dropbox/Storefront") == [.cloudSynced("Dropbox")])
        #expect(problems("/Users/s/Library/CloudStorage/OneDrive-Personal/Storefront") == [.cloudSynced("OneDrive")])
        #expect(problems("/Users/s/Library/CloudStorage/GoogleDrive-s@example.com/My Drive/Storefront") == [.cloudSynced("Google Drive")])
        #expect(problems("/Users/s/Dropbox/Storefront") == [.cloudSynced("Dropbox")])
        #expect(problems("/Users/s/Library/Application Support/Storefront") == [.insideLibrary])
        #expect(problems("/Users/s/Documents/Cherry Flow Vaults/Storefront 2") == [])
        #expect(problems("/Users/s/Documents/Cherry Flow Vaults/Storefront") == [.sameFolder])
        #expect(cloudService(URL(fileURLWithPath: "/Users/s/Documents/Cherry Flow Vaults/Storefront"), home: home) == nil)
        #expect(!VaultFolderProblem.insideLibrary.explanation.isEmpty)
    }

    @Test("a paused project is neither written, committed nor pushed; others go on; resumed, it catches up") func paused() async throws {
        let (sync, _, old, bare) = try await setUp()
        await sync.pause("Storefront")
        #expect(await sync.isPaused("Storefront"))
        #expect(await sync.push(now: noon, force: true)["Storefront"] == nil)
        #expect(git("rev-parse", "--verify", "-q", "main", in: bare).status != 0)
        await sync.add(lockEvent(project: "Storefront", feature: "Wish list", draft: "f2", at: noon))
        await sync.add(lockEvent(project: "Brochure", feature: "Contact form", draft: "f3", at: noon))
        _ = await sync.drain(now: noon.addingTimeInterval(10), jitter: 0)
        #expect(!logged(old, "Wish list"))
        #expect(await sync.status().first { $0.project == "Storefront" }?.pending == 1)
        #expect(logged(old.deletingLastPathComponent().appendingPathComponent("Brochure"), "Contact form"))
        #expect(!sync.isPushing("Storefront"))
        await sync.resume("Storefront")
        _ = await sync.drain(now: noon.addingTimeInterval(20), jitter: 0)
        #expect(logged(old, "Wish list"))
        #expect(await sync.push(now: noon, force: true)["Storefront"] == .pushed)
    }
}
