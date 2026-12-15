import Foundation

// CF-288: once a card's PR is merged and the card is in Done, the builder's worktree `<clone>-dsp-<card>` goes, through
// `git worktree remove` so git keeps no dead entry. A worktree with uncommitted or untracked files, or one whose state git
// could hide (assume-unchanged, skip-worktree), stays, and the card gets a note. Only that one folder is ever touched: never
// the clone itself, a folder git does not list, or a worktree on another card's branch.

/// What happened to one card's worktree.
public enum WorktreeCleanup: Equatable, Sendable {
    /// `git worktree remove` took the folder away.
    case removed(path: String)
    /// The folder was already gone (git's entry for it, if any, removed too).
    case absent(path: String)
    /// Changes git reports, or files whose changes git is told to hide: nothing was deleted.
    case uncommitted(path: String, files: [String])
    /// A folder is there but git does not list it as a worktree of this clone, so it is left alone.
    case notAWorktree(path: String)
    /// The worktree at that path is on a branch that is not this card's (or on no branch): left alone.
    case otherBranch(path: String, branch: String?)
    /// Someone locked this worktree: the lock is kept, and so is the folder.
    case locked(path: String)
    /// GitHub does not say the card's PR is merged (yet).
    case notMerged(path: String, state: String)
    /// Right before removing, the board could not show the card still in Done.
    case notConfirmed(path: String)
    /// Nothing tried: the card id or the clone path is not one to build a folder from.
    case refused(String)
    /// git or gh failed; the folder may still be there.
    case failed(path: String, error: String)
}

/// What the app does after one try.
public enum WorktreeNext: Equatable, Sendable {
    /// Nothing more to do for this card.
    case finished
    /// Post this note on the card; once it is posted the card is finished.
    case note(String)
    /// Try again later.
    case retry
}

public func worktreeNext(_ result: WorktreeCleanup) -> WorktreeNext {
    switch result {
    case .removed, .absent, .notAWorktree, .otherBranch, .locked, .refused: .finished
    case .uncommitted(let path, let files): .note(worktreeKeptNote(path: path, files: files))
    case .notMerged, .notConfirmed, .failed: .retry
    }
}

/// A fresh read of one card (`TrelloReader.card`): true only when it answered, the card is open, in Done, and on `board`, the
/// board the dispatcher works on.
public func cardStillDone(status: Int?, data: Data, board: String) -> Bool {
    struct Place: Decodable { struct L: Decodable { var name: String }; var closed: Bool; var idBoard: String; var list: L }
    guard status == 200, !board.isEmpty, let place = try? JSONDecoder().decode(Place.self, from: data) else { return false }
    return place.idBoard == board && !place.closed && ListKind(listName: place.list.name) == .done
}

/// One Done card whose worktree is due for cleanup.
public struct WorktreeJob: Equatable, Sendable {
    /// The board's card id, where a note goes.
    public var card: String
    /// The id the dispatcher named the folder after (`{{card_id}}` in its builder prompt).
    public var folderId: String
    /// The repo's `localPath` from the dispatcher's config.json.
    public var clone: String
    /// The card's PR, checked as merged on GitHub before anything is removed.
    public var pr: String
    public init(card: String, folderId: String, clone: String, pr: String) { self.card = card; self.folderId = folderId; self.clone = clone; self.pr = pr }
}

/// One card as the board and the dispatcher see it.
public struct WorktreeCard: Equatable, Sendable {
    public var card: String
    public var list: ListKind?
    public var state: CardState?
    public init(card: String, list: ListKind?, state: CardState?) { self.card = card; self.list = list; self.state = state }
}

/// Cards whose worktree may go: in Done on the board, `done` in the dispatcher, with a PR, and a repo whose clone config.json
/// names. The merge itself is confirmed on GitHub by `removeCardWorktree`. Cards in `skip` are finished or wait for a retry.
public func worktreeJobs(_ cards: [WorktreeCard], clones: [String: String], skip: Set<String>) -> [WorktreeJob] {
    cards.compactMap { c in
        guard c.list == .done, let s = c.state, s.phase == .done, let pr = s.pr, !skip.contains(c.card),
              let repo = s.repo, let clone = clones[repo], !clone.isEmpty else { return nil }
        return WorktreeJob(card: c.card, folderId: s.shortLink, clone: clone, pr: pr.absoluteString)
    }
}

/// `<clone>-dsp-<card>`, the folder the dispatcher's builder creates. Nil when the id could reach another folder
/// (a slash, `..`, spaces) or the clone path is not absolute.
public func cardWorktreeFolder(clone: String, card: String, home: URL = defaultHome) -> URL? {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
    guard !card.isEmpty, !card.hasPrefix("-"), card.unicodeScalars.allSatisfy(allowed.contains), let base = cloneFolder(clone, home: home) else { return nil }
    return base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + "-dsp-" + card, isDirectory: true)
}

/// config.json's `localPath` as a folder, exactly as written (spaces kept): `~/` expanded, absolute only, never `/`.
func cloneFolder(_ clone: String, home: URL) -> URL? {
    var path = clone
    if path.hasPrefix("~/") { path = home.appendingPathComponent(String(path.dropFirst(2))).path }
    guard path.hasPrefix("/") else { return nil }
    let base = URL(fileURLWithPath: path).standardizedFileURL
    return base.path == "/" || base.lastPathComponent.isEmpty ? nil : base
}

/// Removes one card's worktree. Never forces. In order: GitHub says the PR is merged; git's list, read after that answer, shows
/// the folder as a worktree on `dsp/<card>`; it is not locked; `confirm` (a fresh read of the board) says the card is still in
/// Done; git's entry, read once more, is the very one checked; nothing is left uncommitted. Only then `git worktree remove`.
public func removeCardWorktree(clone: String, card: String, pr: String, runner: CommandRunner, home: URL = defaultHome,
                               confirm: @Sendable () async -> Bool) async -> WorktreeCleanup {
    guard let folder = cardWorktreeFolder(clone: clone, card: card, home: home), let cloneURL = cloneFolder(clone, home: home) else {
        return .refused("card \(card), clone \(clone)")
    }
    let files = FileManager.default, path = folder.path, target = comparable(folder)
    var isDir: ObjCBool = false
    guard files.fileExists(atPath: cloneURL.path, isDirectory: &isDir), isDir.boolValue else {
        // No clone, so git has no entry to clean; a folder left there is not provably a worktree.
        return files.fileExists(atPath: path) ? .notAWorktree(path: path) : .absent(path: path)
    }
    /// This path's entry in git's list now; nil entry when git does not list it. The clone's own path is refused.
    func lookUp() -> Look {
        let list = runner.run(["git", "worktree", "list", "--porcelain", "-z"], in: cloneURL)
        guard list.status == 0 else { return .stop(.failed(path: path, error: trimmed(list))) }
        let entries = worktreeEntries(list.out)
        // The main worktree (the first entry) is the clone itself; it is never removed.
        guard entries.first.map({ comparable($0.path) }) != target, comparable(cloneURL) != target else { return .stop(.refused("the clone itself")) }
        return .entry(entries.dropFirst().first { comparable($0.path) == target })
    }
    func present() -> Bool { files.fileExists(atPath: path) }

    // Nothing on disk and nothing in git: already clean, whatever GitHub says.
    switch lookUp() {
    case .stop(let r): return r
    case .entry(nil) where !present(): return .absent(path: path)
    case .entry: break
    }

    // The merge, as GitHub sees it now.
    let view = runner.run(["gh", "pr", "view", pr, "--json", "state"], in: cloneURL)
    struct PR: Decodable { var state: String }
    guard view.status == 0, let found = try? JSONDecoder().decode(PR.self, from: Data(view.out.utf8)) else {
        return .failed(path: path, error: view.status == 0 ? "unreadable gh pr view answer" : trimmed(view))
    }
    guard found.state == "MERGED" else { return .notMerged(path: path, state: found.state) }

    // git's list read after that answer, so a worktree moved here meanwhile is seen. Only the card's own branch counts: a
    // branch other cards may share (a PR's head) does not tie the folder to this card.
    let checked: WorktreeEntry
    switch lookUp() {
    case .stop(let r): return r
    case .entry(nil): return present() ? .notAWorktree(path: path) : .absent(path: path)
    case .entry(let e?): checked = e
    }
    guard checked.branch == "refs/heads/dsp/\(card)" else { return .otherBranch(path: path, branch: checked.branch) }

    // A lock someone set on a worktree still on disk is kept, and so is the folder.
    guard !(present() && checked.locked) else { return .locked(path: path) }

    // The board, read now: the card may have left Done since the look that picked it.
    guard await confirm() else { return .notConfirmed(path: path) }
    // The entry once more, after the board's answer: same branch, same commit, same lock. A changed or vanished entry is not ours.
    switch lookUp() {
    case .stop(let r): return r
    case .entry(let e?) where e == checked: break
    case .entry(let e?) where e.branch == checked.branch && !present():
        // Still the card's branch, but it moved on (new commit, a lock) and then its folder went: try again on a later look.
        return .failed(path: path, error: "the worktree changed and its folder went while the board answered")
    case .entry(let e): return .otherBranch(path: path, branch: e?.branch)
    }

    guard present() else {
        // The folder is gone (deleted by hand, even during the checks): only git's entry is left. A lock on it guards nothing
        // now, so it goes with the entry.
        if checked.locked {
            let u = runner.run(["git", "worktree", "unlock", path], in: cloneURL)
            guard u.status == 0 else { return .failed(path: path, error: trimmed(u)) }
        }
        let r = runner.run(["git", "worktree", "remove", path], in: cloneURL)
        return r.status == 0 ? .absent(path: path) : .failed(path: path, error: trimmed(r))
    }
    guard !checked.locked else { return .locked(path: path) }

    // Last, right before removing: every change git can see, whatever the repo's config says about untracked files or the fs monitor.
    let status = runner.run(["git", "-c", "core.fsmonitor=false", "status", "--porcelain", "-z", "--untracked-files=all", "--ignore-submodules=none"], in: folder)
    guard status.status == 0 else { return .failed(path: path, error: trimmed(status)) }
    var changed = status.out.split(separator: "\0").map(String.init).filter { !$0.isEmpty }
    // Files git is told not to look at could hold edits it will not report: those are kept as changes too.
    let flags = runner.run(["git", "ls-files", "-v", "-z"], in: folder)
    guard flags.status == 0 else { return .failed(path: path, error: trimmed(flags)) }
    for line in flags.out.split(separator: "\0") where line.count > 2 {
        let tag = line.first!, name = String(line.dropFirst(2))
        if tag == "S" { changed.append("skip-worktree \(name)") } else if tag.isLowercase { changed.append("assume-unchanged \(name)") }
    }
    guard changed.isEmpty else { return .uncommitted(path: path, files: changed) }

    let r = runner.run(["git", "worktree", "remove", path], in: cloneURL)
    guard r.status == 0 else { return .failed(path: path, error: trimmed(r)) }
    return present() ? .failed(path: path, error: "still on disk after git worktree remove") : .removed(path: path)
}

/// The card note when a worktree stays. English: it is written to the card.
public func worktreeKeptNote(path: String, files: [String]) -> String {
    let shown = files.prefix(10).map { "- `\($0)`" }, more = files.count > 10 ? ["- … \(files.count - 10) more"] : []
    return (["Cherry Flow kept the local worktree `\(path)` because it has uncommitted changes:"] + shown + more
            + ["Commit or discard them, then run `git worktree remove \(path)`."]).joined(separator: "\n")
}

/// One look at git's list: this path's entry (nil when git does not list it), or why to stop.
enum Look { case entry(WorktreeEntry?), stop(WorktreeCleanup) }

/// One record of `git worktree list --porcelain -z`.
struct WorktreeEntry: Equatable {
    var path: URL
    var head: String?
    var branch: String?
    var locked = false
}

/// The records of `git worktree list --porcelain -z`, in order. Fields end with NUL, records with an empty field, so a path
/// may hold any character, newlines included.
func worktreeEntries(_ porcelain: String) -> [WorktreeEntry] {
    var out: [WorktreeEntry] = []
    for field in porcelain.split(separator: "\0", omittingEmptySubsequences: true).map(String.init) {
        if field.hasPrefix("worktree ") {
            // `isDirectory` given, so the URL does not depend on whether the folder is on disk right now.
            out.append(WorktreeEntry(path: URL(fileURLWithPath: String(field.dropFirst("worktree ".count)), isDirectory: true)))
            continue
        }
        guard !out.isEmpty else { continue }
        if field.hasPrefix("HEAD ") { out[out.count - 1].head = String(field.dropFirst("HEAD ".count)) }
        if field.hasPrefix("branch ") { out[out.count - 1].branch = String(field.dropFirst("branch ".count)) }
        if field == "locked" || field.hasPrefix("locked ") { out[out.count - 1].locked = true }
    }
    return out
}

/// A path to compare: its parent with links resolved (`/var` and `/private/var` are one folder on macOS), then its own name.
private func comparable(_ url: URL) -> String {
    let u = url.standardizedFileURL
    return u.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(u.lastPathComponent).path
}

private func trimmed(_ r: CommandResult) -> String {
    let text = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? "exit \(r.status)" : text
}
