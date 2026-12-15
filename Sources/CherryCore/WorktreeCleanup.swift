import Foundation

// CF-288: once a card's PR is merged and the card is in Done, the builder's worktree `<clone>-dsp-<card>` goes, through
// `git worktree remove` so git keeps no dead entry. A worktree with uncommitted or untracked files stays, and the card gets a note.
// Only that one folder is ever touched: never the clone itself, another card's worktree, or a folder git does not list.

/// What happened to one card's worktree.
public enum WorktreeCleanup: Equatable, Sendable {
    /// `git worktree remove` took the folder away.
    case removed(path: String)
    /// The folder was already gone (git's entry for it, if any, removed too).
    case absent(path: String)
    /// Uncommitted or untracked files: nothing was deleted. `files` are `git status --porcelain` lines.
    case uncommitted(path: String, files: [String])
    /// A folder is there but git does not list it as a worktree of this clone, so it is left alone.
    case notAWorktree(path: String)
    /// Nothing tried: the card id or the clone path is not one to build a folder from.
    case refused(String)
    /// git failed; the folder may still be there.
    case failed(path: String, error: String)
}

/// One Done card whose worktree is due for cleanup.
public struct WorktreeJob: Equatable, Sendable {
    /// The board's card id, where a note goes.
    public var card: String
    /// The id the dispatcher named the folder after (`{{card_id}}` in its builder prompt).
    public var folderId: String
    /// The repo's `localPath` from the dispatcher's config.json.
    public var clone: String
    public init(card: String, folderId: String, clone: String) { self.card = card; self.folderId = folderId; self.clone = clone }
}

/// One card as the board and the dispatcher see it.
public struct WorktreeCard: Equatable, Sendable {
    public var card: String
    public var list: ListKind?
    public var state: CardState?
    public init(card: String, list: ListKind?, state: CardState?) { self.card = card; self.list = list; self.state = state }
}

/// Cards whose worktree should go: in Done on the board, `done` in the dispatcher (it marks that only after the merge), with a PR,
/// and a repo whose clone config.json names. Cards in `handled` were already tried.
public func worktreeJobs(_ cards: [WorktreeCard], clones: [String: String], handled: Set<String>) -> [WorktreeJob] {
    cards.compactMap { c in
        guard c.list == .done, let s = c.state, s.phase == .done, s.pr != nil, !handled.contains(c.card),
              let repo = s.repo, let clone = clones[repo], !clone.isEmpty else { return nil }
        return WorktreeJob(card: c.card, folderId: s.shortLink, clone: clone)
    }
}

/// `<clone>-dsp-<card>`, the folder the dispatcher's builder creates. Nil when the id could reach another folder
/// (a slash, `..`, spaces) or the clone path is not absolute.
public func cardWorktreeFolder(clone: String, card: String, home: URL = defaultHome) -> URL? {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
    guard !card.isEmpty, !card.hasPrefix("-"), card.unicodeScalars.allSatisfy(allowed.contains), let base = cloneFolder(clone, home: home) else { return nil }
    return base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + "-dsp-" + card, isDirectory: true)
}

/// config.json's `localPath` as a folder: `~/` expanded, absolute only, never `/`.
func cloneFolder(_ clone: String, home: URL) -> URL? {
    var path = clone.trimmingCharacters(in: .whitespaces)
    if path.hasPrefix("~/") { path = home.appendingPathComponent(String(path.dropFirst(2))).path }
    guard path.hasPrefix("/") else { return nil }
    let base = URL(fileURLWithPath: path).standardizedFileURL
    return base.path == "/" || base.lastPathComponent.isEmpty ? nil : base
}

/// Removes one card's worktree. Never forces: git itself refuses a folder with changes, and this checks first so the card can be told.
public func removeCardWorktree(clone: String, card: String, runner: CommandRunner, home: URL = defaultHome) -> WorktreeCleanup {
    guard let folder = cardWorktreeFolder(clone: clone, card: card, home: home), let cloneURL = cloneFolder(clone, home: home) else {
        return .refused("card \(card), clone \(clone)")
    }
    let files = FileManager.default, path = folder.path
    var isDir: ObjCBool = false
    guard files.fileExists(atPath: cloneURL.path, isDirectory: &isDir), isDir.boolValue else {
        // No clone, so git has no entry to clean; a folder left there is not provably a worktree.
        return files.fileExists(atPath: path) ? .notAWorktree(path: path) : .absent(path: path)
    }
    let list = runner.run(["git", "worktree", "list", "--porcelain"], in: cloneURL)
    guard list.status == 0 else { return .failed(path: path, error: trimmed(list)) }
    let listed = worktreePaths(list.out)
    let target = comparable(folder)
    // The main worktree (the first entry) is the clone itself; it is never removed.
    guard listed.first.map(comparable) != target, comparable(cloneURL) != target else { return .refused("the clone itself") }
    let known = listed.dropFirst().contains { comparable($0) == target }
    guard files.fileExists(atPath: path) else {
        guard known else { return .absent(path: path) }
        // Folder deleted by hand: only git's entry for it is left, and `worktree remove` drops just that one.
        let r = runner.run(["git", "worktree", "remove", path], in: cloneURL)
        return r.status == 0 ? .absent(path: path) : .failed(path: path, error: trimmed(r))
    }
    guard known else { return .notAWorktree(path: path) }
    let status = runner.run(["git", "status", "--porcelain"], in: folder)
    guard status.status == 0 else { return .failed(path: path, error: trimmed(status)) }
    let changed = status.out.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    guard changed.isEmpty else { return .uncommitted(path: path, files: changed) }
    let r = runner.run(["git", "worktree", "remove", path], in: cloneURL)
    guard r.status == 0 else { return .failed(path: path, error: trimmed(r)) }
    return files.fileExists(atPath: path) ? .failed(path: path, error: "still on disk after git worktree remove") : .removed(path: path)
}

/// The card note when a worktree stays. English: it is written to the card.
public func worktreeKeptNote(path: String, files: [String]) -> String {
    let shown = files.prefix(10).map { "- `\($0)`" }, more = files.count > 10 ? ["- … \(files.count - 10) more"] : []
    return (["Cherry Flow kept the local worktree `\(path)` because it has uncommitted changes:"] + shown + more
            + ["Commit or discard them, then run `git worktree remove \(path)`."]).joined(separator: "\n")
}

/// The `worktree <path>` lines of `git worktree list --porcelain`, in order.
func worktreePaths(_ porcelain: String) -> [URL] {
    porcelain.split(whereSeparator: \.isNewline).compactMap { line in
        line.hasPrefix("worktree ") ? URL(fileURLWithPath: String(line.dropFirst("worktree ".count))) : nil
    }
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
