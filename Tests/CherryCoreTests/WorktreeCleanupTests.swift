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
private func makeClone(worktrees cards: [String]) throws -> (root: URL, clone: URL) {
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

/// Records every command, answers `gh pr view` with `state` and `head`, and runs git for real.
private final class Recorder: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var state = "MERGED", head: String? = nil, ghFails = false
    /// Runs while gh "waits", before it answers.
    var duringGh: (() -> Void)?
    init(state: String = "MERGED", head: String? = nil) { self.state = state; self.head = head }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        if args.starts(with: ["gh", "pr", "view"]) {
            duringGh?()
            if ghFails { return CommandResult(status: 1, out: "", err: "could not resolve to a PullRequest") }
            let h = head.map { #","headRefName":"\#($0)""# } ?? ""
            return CommandResult(status: 0, out: #"{"state":"\#(state)"\#(h)}"#, err: "")
        }
        return ProcessRunner().run(args, in: dir)
    }
}
private let pr = "https://github.com/acme/storefront/pull/7"
private let yes: @Sendable () async -> Bool = { true }

@Suite struct WorktreeCleanupTests {
    @Test("CF-288 a clean worktree is removed and git no longer lists it") func removesCleanWorktree() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-901", "CF-902"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-901"), other = root.appendingPathComponent("storefront-dsp-CF-902")
        // Ignored build output does not count as a change.
        try FileManager.default.createDirectory(at: mine.appendingPathComponent("build"), withIntermediateDirectories: true)
        try "x".write(to: mine.appendingPathComponent("build/out.o"), atomically: true, encoding: .utf8)
        let r = Recorder()
        let result = await removeCardWorktree(clone: clone.path, card: "CF-901", pr: pr, runner: r, confirm: yes)
        #expect(result == .removed(path: mine.path))
        #expect(!exists(mine))
        #expect(!listed(clone).contains("storefront-dsp-CF-901"))
        // Only that card's folder: the other worker's worktree and the clone stay.
        #expect(exists(other) && listed(clone).contains("storefront-dsp-CF-902"))
        #expect(exists(clone.appendingPathComponent("readme.md")))
        #expect(r.commands.contains(["git", "worktree", "remove", mine.path]))
        #expect(!r.commands.joined().contains("--force"))
    }

    @Test("CF-288 uncommitted changes keep the worktree and give a card note") func keepsDirtyWorktree() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-903"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-903")
        try "changed\n".write(to: mine.appendingPathComponent("readme.md"), atomically: true, encoding: .utf8)
        try "new\n".write(to: mine.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let r = Recorder()
        let result = await removeCardWorktree(clone: clone.path, card: "CF-903", pr: pr, runner: r, confirm: yes)
        #expect(result == .uncommitted(path: mine.path, files: [" M readme.md", "?? notes.txt"]))
        #expect(exists(mine.appendingPathComponent("notes.txt")))
        #expect(listed(clone).contains("storefront-dsp-CF-903"))
        #expect(!r.commands.contains { $0.starts(with: ["git", "worktree", "remove"]) })
        let note = worktreeKeptNote(path: mine.path, files: [" M readme.md", "?? notes.txt"])
        #expect(note.contains(mine.path) && note.contains("uncommitted changes") && note.contains("`?? notes.txt`"))
    }

    @Test("CF-288 a missing folder ends without error") func missingFolder() async throws {
        let (root, clone) = try makeClone(worktrees: [])
        let gone = root.appendingPathComponent("storefront-dsp-CF-904")
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-904", pr: pr, runner: Recorder(), confirm: yes) == .absent(path: gone.path))
        // A clone that is gone too: still no error.
        let noClone = root.appendingPathComponent("nothing-here")
        #expect(await removeCardWorktree(clone: noClone.path, card: "CF-904", pr: pr, runner: Recorder(), confirm: yes)
                == .absent(path: root.appendingPathComponent("nothing-here-dsp-CF-904").path))
    }

    @Test("CF-288 a folder deleted by hand leaves no dead entry in git") func deletedByHand() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-905", "CF-906"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-905")
        try FileManager.default.removeItem(at: mine)
        #expect(listed(clone).contains("storefront-dsp-CF-905"))
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-905", pr: pr, runner: Recorder(), confirm: yes) == .absent(path: mine.path))
        #expect(!listed(clone).contains("storefront-dsp-CF-905"))
        #expect(listed(clone).contains("storefront-dsp-CF-906"))
    }

    @Test("CF-288 a folder git does not list, or an id that could reach another folder, is left alone") func touchesOnlyItsOwnWorktree() async throws {
        let (root, clone) = try makeClone(worktrees: [])
        let stray = root.appendingPathComponent("storefront-dsp-CF-907")
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-907", pr: pr, runner: Recorder(), confirm: yes) == .notAWorktree(path: stray.path))
        #expect(exists(stray))
        for bad in ["", "../storefront", "CF-1/../x", "a b", "-f"] {
            let r = Recorder()
            guard case .refused = await removeCardWorktree(clone: clone.path, card: bad, pr: pr, runner: r, confirm: yes) else { Issue.record("\(bad) was not refused"); continue }
            #expect(r.commands.isEmpty)
        }
        guard case .refused = await removeCardWorktree(clone: "relative/clone", card: "CF-907", pr: pr, runner: Recorder(), confirm: yes) else { Issue.record("relative clone"); return }
        #expect(exists(clone.appendingPathComponent("readme.md")))
    }

    @Test("CF-288 the folder name follows the dispatcher's builder prompt") func folderName() async {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(cardWorktreeFolder(clone: "~/dev/storefront", card: "CF-12", home: home)?.path == "/Users/someone/dev/storefront-dsp-CF-12")
        #expect(cardWorktreeFolder(clone: "/srv/storefront/", card: "Ab12xY", home: home)?.path == "/srv/storefront-dsp-Ab12xY")
        #expect(cardWorktreeFolder(clone: "/", card: "CF-12", home: home) == nil)
    }

    @Test("CF-288 only Done cards the dispatcher marked done after a merge are cleaned") func jobs() async {
        let pr = URL(string: "https://github.com/acme/storefront/pull/7")!
        func state(_ id: String, _ phase: Phase, pr: URL? = Optional(pr), repo: String? = "acme/storefront") -> CardState {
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
        let jobs = worktreeJobs(cards, clones: ["acme/storefront": "~/dev/storefront"], skip: ["c7"])
        #expect(jobs == [WorktreeJob(card: "c1", folderId: "CF-1", clone: "~/dev/storefront", pr: pr.absoluteString)])
    }

    @Test("CF-288 F1 changes git is told to hide keep the worktree") func hiddenChanges() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-911", "CF-912", "CF-913"])
        let a = root.appendingPathComponent("storefront-dsp-CF-911"), b = root.appendingPathComponent("storefront-dsp-CF-912"), c = root.appendingPathComponent("storefront-dsp-CF-913")
        // Untracked files hidden by the repo's config.
        git("config", "status.showUntrackedFiles", "no", in: clone)
        try "new\n".write(to: a.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        // Edits on files marked assume-unchanged and skip-worktree.
        git("update-index", "--assume-unchanged", "readme.md", in: b)
        try "edited\n".write(to: b.appendingPathComponent("readme.md"), atomically: true, encoding: .utf8)
        git("update-index", "--skip-worktree", "readme.md", in: c)
        try "edited\n".write(to: c.appendingPathComponent("readme.md"), atomically: true, encoding: .utf8)
        for (card, folder) in [("CF-911", a), ("CF-912", b), ("CF-913", c)] {
            let r = Recorder()
            let result = await removeCardWorktree(clone: clone.path, card: card, pr: pr, runner: r, confirm: yes)
            guard case .uncommitted = result else { Issue.record("\(card): \(result)"); continue }
            #expect(exists(folder) && listed(clone).contains("storefront-dsp-\(card)"))
            #expect(!r.commands.contains { $0.starts(with: ["git", "worktree", "remove"]) })
        }
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-912", pr: pr, runner: Recorder(), confirm: yes) == .uncommitted(path: b.path, files: ["assume-unchanged readme.md"]))
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-913", pr: pr, runner: Recorder(), confirm: yes) == .uncommitted(path: c.path, files: ["skip-worktree readme.md"]))
    }

    @Test("CF-288 F2 a Done card whose PR is still open keeps its worktree") func openPR() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-914"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-914")
        let r = Recorder(state: "OPEN")
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-914", pr: pr, runner: r, confirm: yes) == .notMerged(path: mine.path, state: "OPEN"))
        #expect(exists(mine) && listed(clone).contains("storefront-dsp-CF-914"))
        #expect(worktreeNext(.notMerged(path: mine.path, state: "OPEN")) == .retry)
        // gh not answering: nothing removed either, and a retry later.
        let down = Recorder(); down.ghFails = true
        guard case .failed = await removeCardWorktree(clone: clone.path, card: "CF-914", pr: pr, runner: down, confirm: yes) else { Issue.record("gh failure"); return }
        #expect(exists(mine))
        #expect(r.commands.contains(["gh", "pr", "view", pr, "--json", "state"]))
    }

    @Test("CF-288 F3 another card's worktree moved to this card's path is left alone") func otherCardsWorktree() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-916"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-915")
        git("worktree", "move", "../storefront-dsp-CF-916", "../storefront-dsp-CF-915", in: clone)
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-915", pr: pr, runner: Recorder(), confirm: yes)
                == .otherBranch(path: mine.path, branch: "refs/heads/dsp/CF-916"))
        #expect(exists(mine.appendingPathComponent("readme.md")) && listed(clone).contains("storefront-dsp-CF-915"))
        // A branch other cards may share, such as a PR's head, does not tie the folder to this card.
        let (root2, clone2) = try makeClone(worktrees: [])
        git("worktree", "add", "-q", "../storefront-dsp-CF-917", "-b", "feature/cart", in: clone2)
        let shared = root2.appendingPathComponent("storefront-dsp-CF-917")
        #expect(await removeCardWorktree(clone: clone2.path, card: "CF-917", pr: pr, runner: Recorder(head: "feature/cart"), confirm: yes)
                == .otherBranch(path: shared.path, branch: "refs/heads/feature/cart"))
        #expect(exists(shared.appendingPathComponent("readme.md")) && listed(clone2).contains("storefront-dsp-CF-917"))
    }

    @Test("CF-288 F3 a worktree moved into the path while gh or the board answers is left alone") func movedDuringChecks() async throws {
        // While gh waits: this card's folder is gone and another card's worktree takes the path.
        let (root, clone) = try makeClone(worktrees: ["CF-921", "CF-922"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-921")
        let r = Recorder()
        r.duringGh = {
            git("worktree", "remove", "../storefront-dsp-CF-921", in: clone)
            git("worktree", "move", "../storefront-dsp-CF-922", "../storefront-dsp-CF-921", in: clone)
        }
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-921", pr: pr, runner: r, confirm: yes)
                == .otherBranch(path: mine.path, branch: "refs/heads/dsp/CF-922"))
        #expect(exists(mine.appendingPathComponent("readme.md")) && listed(clone).contains("storefront-dsp-CF-921"))

        // Right before removing (during the board's answer): the same swap. The last look at git's entry catches it.
        let (root2, clone2) = try makeClone(worktrees: ["CF-923", "CF-924"])
        let mine2 = root2.appendingPathComponent("storefront-dsp-CF-923")
        let swap: @Sendable () async -> Bool = {
            git("worktree", "remove", "../storefront-dsp-CF-923", in: clone2)
            git("worktree", "move", "../storefront-dsp-CF-924", "../storefront-dsp-CF-923", in: clone2)
            return true
        }
        #expect(await removeCardWorktree(clone: clone2.path, card: "CF-923", pr: pr, runner: Recorder(), confirm: swap)
                == .otherBranch(path: mine2.path, branch: "refs/heads/dsp/CF-924"))
        #expect(exists(mine2.appendingPathComponent("readme.md")) && listed(clone2).contains("storefront-dsp-CF-923"))
    }

    @Test("CF-288 F5 a card the board no longer shows in Done keeps its worktree") func boardReadAgain() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-925"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-925")
        let r = Recorder()
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-925", pr: pr, runner: r, confirm: { false }) == .notConfirmed(path: mine.path))
        #expect(exists(mine) && listed(clone).contains("storefront-dsp-CF-925"))
        #expect(!r.commands.contains { $0.starts(with: ["git", "worktree", "remove"]) })
        #expect(worktreeNext(.notConfirmed(path: mine.path)) == .retry)
        // The fresh read: only an answered, open card in Done on the dispatcher's board confirms.
        func card(_ list: String, closed: Bool = false, board: String = "b1") -> Data {
            Data(#"{"closed":\#(closed),"idBoard":"\#(board)","list":{"id":"l1","name":"\#(list)"}}"#.utf8)
        }
        #expect(cardStillDone(status: 200, data: card("Done"), board: "b1"))
        #expect(!cardStillDone(status: 200, data: card("Done", board: "b2"), board: "b1"))
        #expect(!cardStillDone(status: 200, data: card("Done"), board: ""))
        #expect(!cardStillDone(status: 200, data: card("Ready"), board: "b1"))
        #expect(!cardStillDone(status: 200, data: card("Done", closed: true), board: "b1"))
        #expect(!cardStillDone(status: 500, data: card("Done"), board: "b1"))
        #expect(!cardStillDone(status: nil, data: Data(), board: "b1"))
        #expect(!cardStillDone(status: 200, data: Data(#"{"closed":false,"list":{"id":"l1","name":"Done"}}"#.utf8), board: "b1"))
        #expect(TrelloReader(boardID: "b1", key: "", token: "").card("c1").url?.absoluteString.contains("idBoard") == true)
    }

    @Test("CF-288 F8 a change made while the board answers keeps the worktree") func changedDuringConfirm() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-926"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-926")
        let r = Recorder()
        let write: @Sendable () async -> Bool = {
            try? "late\n".write(to: mine.appendingPathComponent("late.txt"), atomically: true, encoding: .utf8)
            return true
        }
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-926", pr: pr, runner: r, confirm: write)
                == .uncommitted(path: mine.path, files: ["?? late.txt"]))
        #expect(exists(mine.appendingPathComponent("late.txt")) && listed(clone).contains("storefront-dsp-CF-926"))
        #expect(!r.commands.contains { $0.starts(with: ["git", "worktree", "remove"]) })
    }

    @Test("CF-288 F9 a folder deleted while the board answers ends absent, with no entry left") func deletedDuringConfirm() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-927", "CF-928"])
        let mine = root.appendingPathComponent("storefront-dsp-CF-927")
        git("worktree", "lock", "../storefront-dsp-CF-927", in: clone)
        // Locked worktree on disk: kept before the board is even asked.
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-927", pr: pr, runner: Recorder(), confirm: yes) == .locked(path: mine.path))
        git("worktree", "unlock", "../storefront-dsp-CF-927", in: clone)
        let delete: @Sendable () async -> Bool = { try? FileManager.default.removeItem(at: mine); return true }
        let got = await removeCardWorktree(clone: clone.path, card: "CF-927", pr: pr, runner: Recorder(), confirm: delete)
        #expect(got == .absent(path: mine.path), "\(got)")
        #expect(!listed(clone).contains("storefront-dsp-CF-927"))
        #expect(listed(clone).contains("storefront-dsp-CF-928"))
    }

    @Test("CF-288 F6 a locked worktree deleted by hand leaves no entry, a locked one still there is kept") func lockedWorktrees() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-918", "CF-919"])
        let gone = root.appendingPathComponent("storefront-dsp-CF-918"), kept = root.appendingPathComponent("storefront-dsp-CF-919")
        git("worktree", "lock", "../storefront-dsp-CF-918", in: clone)
        git("worktree", "lock", "--reason", "in use", "../storefront-dsp-CF-919", in: clone)
        try FileManager.default.removeItem(at: gone)
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-918", pr: pr, runner: Recorder(), confirm: yes) == .absent(path: gone.path))
        #expect(!listed(clone).contains("storefront-dsp-CF-918"))
        #expect(await removeCardWorktree(clone: clone.path, card: "CF-919", pr: pr, runner: Recorder(), confirm: yes) == .locked(path: kept.path))
        #expect(exists(kept) && listed(clone).contains("locked in use"))
    }

    @Test("CF-288 F7 a clone path with a trailing space or a newline is used as written") func unusualPaths() async throws {
        for name in ["store front ", "store\nfront"] {
            let root = try temp(), clone = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
            git("init", "-q", "-b", "main", in: clone)
            try "hello\n".write(to: clone.appendingPathComponent("readme.md"), atomically: true, encoding: .utf8)
            git("add", ".", in: clone); git("commit", "-q", "-m", "first", in: clone)
            let mine = root.appendingPathComponent(name + "-dsp-CF-920")
            git("worktree", "add", "-q", mine.path, "-b", "dsp/CF-920", in: clone)
            #expect(exists(mine))
            #expect(await removeCardWorktree(clone: clone.path, card: "CF-920", pr: pr, runner: Recorder(), confirm: yes) == .removed(path: mine.path), "\(name.debugDescription)")
            #expect(!exists(mine))
        }
    }

    @Test("CF-288 F4 only a final outcome finishes a card; failures and unsent notes are tried again") func nextSteps() async {
        #expect(worktreeNext(.removed(path: "/x")) == .finished)
        #expect(worktreeNext(.absent(path: "/x")) == .finished)
        #expect(worktreeNext(.otherBranch(path: "/x", branch: nil)) == .finished)
        #expect(worktreeNext(.locked(path: "/x")) == .finished)
        #expect(worktreeNext(.failed(path: "/x", error: "e")) == .retry)
        #expect(worktreeNext(.notMerged(path: "/x", state: "OPEN")) == .retry)
        #expect(worktreeNext(.uncommitted(path: "/x", files: ["?? a"])) == .note(worktreeKeptNote(path: "/x", files: ["?? a"])))
    }

    @Test("CF-288 F9 a worktree that moves on and loses its folder while the board answers is tried again, then cleaned") func changedThenDeleted() async throws {
        let (root, clone) = try makeClone(worktrees: ["CF-929", "CF-930"])
        for (card, change) in [("CF-929", ["commit", "-q", "--allow-empty", "-m", "more"]), ("CF-930", ["lock-it"])] {
            let mine = root.appendingPathComponent("storefront-dsp-\(card)")
            let moveOn: @Sendable () async -> Bool = {
                if change == ["lock-it"] { git("worktree", "lock", "../storefront-dsp-\(card)", in: clone) }
                else { ProcessRunner().run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid"] + change, in: mine) }
                try? FileManager.default.removeItem(at: mine)
                return true
            }
            let first = await removeCardWorktree(clone: clone.path, card: card, pr: pr, runner: Recorder(), confirm: moveOn)
            guard case .failed = first else { Issue.record("\(card): \(first)"); continue }
            #expect(worktreeNext(first) == .retry)
            // The next look finds only git's entry for a folder that is gone, and removes it.
            #expect(await removeCardWorktree(clone: clone.path, card: card, pr: pr, runner: Recorder(), confirm: yes) == .absent(path: mine.path))
            #expect(!listed(clone).contains("storefront-dsp-\(card)"))
        }
    }

    @Test("CF-288 F11 a board named by its shortLink in config.json is matched by the id the board read gives") func boardByShortLink() async {
        // config.json names the board "Ab12Cd34"; the lists and the card both carry its canonical id.
        let canonical = "5f1e0c0ffee0000000000001"
        let lists = Data(#"[{"name":"Ready","idBoard":"\#(canonical)","cards":[]},{"name":"Done","idBoard":"\#(canonical)","cards":[]}]"#.utf8)
        #expect(boardIdOfLists(lists) == canonical)
        let card = Data(#"{"closed":false,"idBoard":"\#(canonical)","list":{"id":"l1","name":"Done"}}"#.utf8)
        #expect(cardStillDone(status: 200, data: card, board: boardIdOfLists(lists) ?? ""))
        #expect(!cardStillDone(status: 200, data: card, board: "Ab12Cd34"))
        // No lists, lists without the id, or lists that disagree: no board id, so nothing is confirmed.
        #expect(boardIdOfLists(Data("[]".utf8)) == nil)
        #expect(boardIdOfLists(Data(#"[{"name":"Done"}]"#.utf8)) == nil)
        #expect(boardIdOfLists(Data(#"[{"name":"A","idBoard":"x"},{"name":"B","idBoard":"y"}]"#.utf8)) == nil)
        #expect(TrelloReader(boardID: "Ab12Cd34", key: "", token: "").board().url?.absoluteString.contains("idBoard") == true)
    }

    @Test("CF-288 the card note's English text is listed as machine-read") func machineRead() async throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/WorktreeCleanup.swift"), allow: "WorktreeCleanup")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/WorktreeCleanup.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
