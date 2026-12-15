import Foundation
import Testing
@testable import CherryCore

// CF-288: a Done card's worktree goes through `git worktree remove`. Real git in temporary folders; every name is invented.

private func temp() throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("wtc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
@discardableResult private func git(_ args: String..., in dir: URL) -> CommandResult {
    ProcessRunner().run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid"] + args, in: dir)
}
private func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

/// A clone `<root>/storefront` with one commit, and a worktree `storefront-dsp-<card>` for each card.
private func clone(worktrees cards: [String]) throws -> (root: URL, clone: URL) {
    let root = try temp(), clone = root.appendingPathComponent("storefront")
    try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
    git("init", "-q", "-b", "main", in: clone)
    try "build/\n".write(to: clone.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    try "hello\n".write(to: clone.appendingPathComponent("readme.md"), atomically: true, encoding: .utf8)
    git("add", ".", in: clone); git("commit", "-q", "-m", "first", in: clone)
    for c in cards { git("worktree", "add", "-q", "../storefront-dsp-\(c)", "-b", "dsp/\(c)", in: clone) }
    return (root, clone)
}
private func listed(_ clone: URL) -> String { git("worktree", "list", "--porcelain", in: clone).out }

/// Records every command and runs it for real.
private final class Recorder: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    func run(_ args: [String], in dir: URL) -> CommandResult { commands.append(args); return ProcessRunner().run(args, in: dir) }
}

@Suite struct WorktreeCleanupTests {
    @Test("CF-288 a clean worktree is removed and git no longer lists it") func removesCleanWorktree() throws {
        let (root, clone) = try clone(worktrees: ["CF-901", "CF-902"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-901"), other = root.appendingPathComponent("storefront-dsp-CF-902")
        // Ignored build output does not count as a change.
        try FileManager.default.createDirectory(at: mine.appendingPathComponent("build"), withIntermediateDirectories: true)
        try "x".write(to: mine.appendingPathComponent("build/out.o"), atomically: true, encoding: .utf8)
        let r = Recorder()
        let result = removeCardWorktree(clone: clone.path, card: "CF-901", runner: r)
        #expect(result == .removed(path: mine.path))
        #expect(!exists(mine))
        #expect(!listed(clone).contains("storefront-dsp-CF-901"))
        // Only that card's folder: the other worker's worktree and the clone stay.
        #expect(exists(other) && listed(clone).contains("storefront-dsp-CF-902"))
        #expect(exists(clone.appendingPathComponent("readme.md")))
        #expect(r.commands.contains(["git", "worktree", "remove", mine.path]))
        #expect(!r.commands.joined().contains("--force"))
    }

    @Test("CF-288 uncommitted changes keep the worktree and give a card note") func keepsDirtyWorktree() throws {
        let (root, clone) = try clone(worktrees: ["CF-903"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-903")
        try "changed\n".write(to: mine.appendingPathComponent("readme.md"), atomically: true, encoding: .utf8)
        try "new\n".write(to: mine.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let r = Recorder()
        let result = removeCardWorktree(clone: clone.path, card: "CF-903", runner: r)
        #expect(result == .uncommitted(path: mine.path, files: [" M readme.md", "?? notes.txt"]))
        #expect(exists(mine.appendingPathComponent("notes.txt")))
        #expect(listed(clone).contains("storefront-dsp-CF-903"))
        #expect(!r.commands.contains { $0.starts(with: ["git", "worktree", "remove"]) })
        let note = worktreeKeptNote(path: mine.path, files: [" M readme.md", "?? notes.txt"])
        #expect(note.contains(mine.path) && note.contains("uncommitted changes") && note.contains("`?? notes.txt`"))
    }

    @Test("CF-288 a missing folder ends without error") func missingFolder() throws {
        let (root, clone) = try clone(worktrees: [])
        let gone = root.appendingPathComponent("storefront-dsp-CF-904")
        #expect(removeCardWorktree(clone: clone.path, card: "CF-904", runner: ProcessRunner()) == .absent(path: gone.path))
        // A clone that is gone too: still no error.
        let noClone = root.appendingPathComponent("nothing-here")
        #expect(removeCardWorktree(clone: noClone.path, card: "CF-904", runner: ProcessRunner())
                == .absent(path: root.appendingPathComponent("nothing-here-dsp-CF-904").path))
    }

    @Test("CF-288 a folder deleted by hand leaves no dead entry in git") func deletedByHand() throws {
        let (root, clone) = try clone(worktrees: ["CF-905", "CF-906"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-905")
        try FileManager.default.removeItem(at: mine)
        #expect(listed(clone).contains("storefront-dsp-CF-905"))
        #expect(removeCardWorktree(clone: clone.path, card: "CF-905", runner: ProcessRunner()) == .absent(path: mine.path))
        #expect(!listed(clone).contains("storefront-dsp-CF-905"))
        #expect(listed(clone).contains("storefront-dsp-CF-906"))
    }

    @Test("CF-288 a folder git does not list, or an id that could reach another folder, is left alone") func touchesOnlyItsOwnWorktree() throws {
        let (root, clone) = try clone(worktrees: [])
        let stray = root.appendingPathComponent("storefront-dsp-CF-907")
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        #expect(removeCardWorktree(clone: clone.path, card: "CF-907", runner: ProcessRunner()) == .notAWorktree(path: stray.path))
        #expect(exists(stray))
        for bad in ["", "../storefront", "CF-1/../x", "a b", "-f"] {
            let r = Recorder()
            guard case .refused = removeCardWorktree(clone: clone.path, card: bad, runner: r) else { Issue.record("\(bad) was not refused"); continue }
            #expect(r.commands.isEmpty)
        }
        guard case .refused = removeCardWorktree(clone: "relative/clone", card: "CF-907", runner: Recorder()) else { Issue.record("relative clone"); return }
        #expect(exists(clone.appendingPathComponent("readme.md")))
    }

    @Test("CF-288 the folder name follows the dispatcher's builder prompt") func folderName() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(cardWorktreeFolder(clone: "~/dev/storefront", card: "CF-12", home: home)?.path == "/Users/someone/dev/storefront-dsp-CF-12")
        #expect(cardWorktreeFolder(clone: "/srv/storefront/", card: "Ab12xY", home: home)?.path == "/srv/storefront-dsp-Ab12xY")
        #expect(cardWorktreeFolder(clone: "/", card: "CF-12", home: home) == nil)
    }

    @Test("CF-288 only Done cards the dispatcher marked done after a merge are cleaned") func jobs() {
        let pr = URL(string: "https://github.com/acme/storefront/pull/7")
        func state(_ id: String, _ phase: Phase, pr: URL? = pr, repo: String? = "acme/storefront") -> CardState {
            CardState(shortLink: id, repo: repo, phase: phase, pr: pr)
        }
        let cards = [
            WorktreeCard(card: "c1", list: .done, state: state("CF-1", .done)),
            WorktreeCard(card: "c2", list: .verifying, state: state("CF-2", .done)),
            WorktreeCard(card: "c3", list: .done, state: state("CF-3", .approval)),
            WorktreeCard(card: "c4", list: .done, state: state("CF-4", .done, pr: nil)),
            WorktreeCard(card: "c5", list: .done, state: state("CF-5", .done, repo: "acme/other")),
            WorktreeCard(card: "c6", list: .done, state: nil),
            WorktreeCard(card: "c7", list: .done, state: state("CF-7", .done)),
        ]
        let jobs = worktreeJobs(cards, clones: ["acme/storefront": "~/dev/storefront"], handled: ["c7"])
        #expect(jobs == [WorktreeJob(card: "c1", folderId: "CF-1", clone: "~/dev/storefront")])
    }

    @Test("CF-288 the card note's English text is listed as machine-read") func machineRead() throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/WorktreeCleanup.swift"), allow: "WorktreeCleanup")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/WorktreeCleanup.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
