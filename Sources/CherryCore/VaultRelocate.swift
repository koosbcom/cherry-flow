import Foundation

// Step 9, part 1: where a project's vault lives. Settings can move the vault (with its .git) to another folder or adopt one
// that is empty or already this project's vault. A move pauses that vault's sync, refuses while git, a push or Obsidian is
// busy with it, renames on one disk or copies, checks and only then deletes across disks, and puts everything back on any
// failure: the old folder stays intact until the new one is checked.

extension VaultFolderProblem {
    /// What to tell Sergio, in plain words.
    public var explanation: String {
        switch self {
        case .cloudSynced(let s): "\(s) syncs this folder. Git and a sync service changing the same files can corrupt the vault: pick a folder outside it."
        case .insideLibrary: "This folder is inside ~/Library, where macOS and apps keep their own files. Pick a folder you can see in Finder."
        case .nested(let p): "This folder is inside another repo or Obsidian vault (\(p)). A vault inside another one confuses both."
        case .containsRepoOrVault(let p): "This folder holds another repo or Obsidian vault (\(p))."
        case .otherRemote(let r): r.isEmpty ? "This folder is a git repo with no remote, but this project's vault has one."
                                            : "This folder is a git repo of \(r), not of this project's vault."
        case .notEmpty: "This folder has files and is not this project's vault. Pick an empty folder, or one that is this project's vault."
        case .notWritable: "Cherry Flow cannot write in this folder."
        case .sameFolder: "The vault is already in this folder."
        }
    }
}

/// The cloud service that syncs `url`, or nil. iCloud Drive (~/Library/Mobile Documents), the File Provider services under
/// ~/Library/CloudStorage, and the classic ~/Dropbox and ~/OneDrive folders. An iCloud-synced Documents folder cannot be
/// told from a path; the app checks it on the Mac.
public func cloudService(_ url: URL, home: URL) -> String? {
    if isInICloud(url, home: home) { return "iCloud Drive" }
    let p = url.standardizedFileURL.path, h = home.standardizedFileURL.path
    func name(_ folder: String) -> String {
        let f = folder.lowercased()
        if f.hasPrefix("dropbox") { return "Dropbox" }
        if f.hasPrefix("onedrive") { return "OneDrive" }
        if f.hasPrefix("googledrive") || f.hasPrefix("google drive") { return "Google Drive" }
        if f.hasPrefix("box") { return "Box" }
        return folder
    }
    let storage = h + "/Library/CloudStorage/"
    if p.hasPrefix(storage), let first = p.dropFirst(storage.count).split(separator: "/").first { return name(String(first)) }
    for classic in ["Dropbox", "OneDrive", "Google Drive"] where p == h + "/" + classic || p.hasPrefix(h + "/" + classic + "/") || p.hasPrefix(h + "/" + classic + " (") {
        return name(classic)
    }
    return nil
}

/// `owner/name` of a GitHub remote URL (https or ssh), else nil.
public func githubRepo(fromRemote url: String) -> String? {
    url.trimmingCharacters(in: .whitespacesAndNewlines).firstMatch(of: /github\.com[:\/]([\w.-]+\/[\w.-]+?)(?:\.git)?\/?$/).map { String($0.1) }
}

/// `origin`'s URL in a repo folder, "" when it has none.
public func vaultOrigin(_ folder: URL, runner: any CommandRunner) -> String {
    let r = runner.run(["git", "remote", "get-url", "origin"], in: folder)
    return r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
}

private let quietNames: Set<String> = [".DS_Store", ".localized"]

private func entries(_ url: URL) -> [String]? {
    (try? FileManager.default.contentsOfDirectory(atPath: url.path)).map { $0.filter { !quietNames.contains($0) } }
}

private func isRepoOrVault(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) || FileManager.default.fileExists(atPath: url.appendingPathComponent(".obsidian").path)
}

private func same(_ a: URL, _ b: URL) -> Bool {
    a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
}

/// The first repo or vault below `url` (not `url` itself), looking a few levels down.
private func repoOrVaultBelow(_ url: URL, depth: Int = 5) -> URL? {
    var level = [url], seen = 0
    for _ in 0..<depth {
        var next: [URL] = []
        for dir in level {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name != ".git" && name != ".obsidian" {
                let child = dir.appendingPathComponent(name, isDirectory: true)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue,
                      (try? FileManager.default.destinationOfSymbolicLink(atPath: child.path)) == nil else { continue }
                if isRepoOrVault(child) { return child }
                seen += 1
                if seen > 20_000 { return nil }
                next.append(child)
            }
        }
        level = next
    }
    return nil
}

/// What is wrong with `url` as a project's vault folder. `current` is where the vault is now, `repo` its private repo
/// (owner/name) if it has one, `remote` the current vault's origin URL, `taken` other projects' vault folders. Empty: fine.
public func vaultFolderProblems(_ url: URL, current: URL, mode: VaultRelocation, repo: String?, remote: String?, taken: [URL] = [],
                                runner: any CommandRunner, home: URL) -> [VaultFolderProblem] {
    let url = url.standardizedFileURL, fm = FileManager.default
    if same(url, current) { return [.sameFolder] }
    var out: [VaultFolderProblem] = []
    let p = url.path, lib = home.standardizedFileURL.path + "/Library"
    if let cloud = cloudService(url, home: home) { out.append(.cloudSynced(cloud)) }
    else if p == lib || p.hasPrefix(lib + "/") { out.append(.insideLibrary) }

    var up = url.deletingLastPathComponent()
    while up.path != "/" && !up.path.isEmpty {
        if isRepoOrVault(up) { out.append(.nested(up.path)); break }
        up = up.deletingLastPathComponent()
    }

    var nearest = url
    while !fm.fileExists(atPath: nearest.path) && nearest.path != "/" { nearest = nearest.deletingLastPathComponent() }
    if !fm.isWritableFile(atPath: nearest.path) { out.append(.notWritable) }

    guard fm.fileExists(atPath: url.path) else { return out }
    if let below = repoOrVaultBelow(url) { out.append(.containsRepoOrVault(below.path)) }
    if taken.contains(where: { same($0, url) }) { out.append(.notEmpty); return out }
    if entries(url)?.isEmpty ?? false { return out }
    switch mode {
    case .move: out.append(.notEmpty)
    case .adopt:
        guard fm.fileExists(atPath: url.appendingPathComponent(".git").path) else { out.append(.notEmpty); break }
        let origin = vaultOrigin(url, runner: runner)
        let ours = !origin.isEmpty && ((repo != nil && githubRepo(fromRemote: origin) == repo) || (remote.map { !$0.isEmpty && $0 == origin } ?? false))
        let noneYet = origin.isEmpty && repo == nil && (remote ?? "").isEmpty
        if !ours && !noneYet { out.append(.otherRemote(origin)) }
    }
    return out
}

/// What blocks a move right now (Obsidian running, a git lock, a push in progress), in plain words. Empty: go.
public func vaultMoveBlockers(vault: URL, obsidianRunning: Bool, pushing: Bool) -> [String] {
    var out: [String] = []
    if obsidianRunning { out.append("Obsidian is open. Quit it first: moving a vault while Obsidian has it open has wiped vaults.") }
    if FileManager.default.fileExists(atPath: vault.appendingPathComponent(".git/index.lock").path) {
        out.append("Git is busy in this vault (.git/index.lock exists). Wait for it to finish; if nothing is running, delete that file.")
    }
    if pushing { out.append("A push to GitHub is running. Try again in a minute.") }
    return out
}

public enum VaultRelocateError: Error, Equatable, CustomStringConvertible {
    /// Something is busy with the vault now: try again later.
    case busy([String])
    case refused([VaultFolderProblem])
    case failed(String)
    public var description: String {
        switch self {
        case .busy(let why): why.joined(separator: " ")
        case .refused(let problems): problems.map(\.explanation).joined(separator: " ")
        case .failed(let why): why
        }
    }
}

/// The file work of a move or an adoption. It knows nothing of the sync; `VaultSync.relocate` pauses and resumes around it.
public struct VaultRelocator: Sendable {
    public var runner: any CommandRunner
    /// Nil: compare the two folders' disks. Tests force a copy with false.
    public var sameVolume: Bool?
    public init(runner: any CommandRunner, sameVolume: Bool? = nil) { self.runner = runner; self.sameVolume = sameVolume }

    private var fm: FileManager { .default }

    /// Moves `old` (with .git) to `new`, which must not exist or be empty. Returns notes (an old folder that could not be
    /// deleted). Throws with plain words, and with `old` as it was, on any failure.
    public func move(from old: URL, to new: URL, progress: @Sendable (String) -> Void) throws -> [String] {
        guard fm.fileExists(atPath: old.path) else {
            // Nothing written yet: the vault is simply made in the new folder.
            try fm.createDirectory(at: new, withIntermediateDirectories: true)
            return []
        }
        progress("Checking the vault…")
        let remote = vaultOrigin(old, runner: runner), count = fileCount(old)
        let hadEmpty = fm.fileExists(atPath: new.path)
        if hadEmpty {
            guard entries(new)?.isEmpty == true else { throw VaultRelocateError.refused([.notEmpty]) }
            try fm.removeItem(at: new)
        }
        do { try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true) }
        catch { try? restoreEmpty(new, hadEmpty); throw failed(old, "Could not make \(new.deletingLastPathComponent().path): \(error.localizedDescription)") }

        if sameVolume ?? onSameVolume(old, new) {
            progress("Moving the folder…")
            do { try fm.moveItem(at: old, to: new) }
            catch { try? restoreEmpty(new, hadEmpty); throw failed(old, "The folder could not be moved: \(error.localizedDescription)") }
            progress("Checking the moved vault…")
            if let why = verify(new, count: count, remote: remote) {
                do { try fm.moveItem(at: new, to: old) }
                catch { throw VaultRelocateError.failed("The moved vault failed its check (\(why)) and could not be moved back: it is in \(new.path). Move it back to \(old.path) in Finder.") }
                try? restoreEmpty(new, hadEmpty)
                throw failed(old, why)
            }
            return []
        }

        progress("Copying to the other disk…")
        do { try fm.copyItem(at: old, to: new) }
        catch { try? fm.removeItem(at: new); try? restoreEmpty(new, hadEmpty); throw failed(old, "The copy failed: \(error.localizedDescription)") }
        progress("Checking the copy (files, git, remote)…")
        if let why = verify(new, count: count, remote: remote) {
            try? fm.removeItem(at: new); try? restoreEmpty(new, hadEmpty)
            throw failed(old, why)
        }
        progress("Removing the old folder…")
        do { try fm.removeItem(at: old) }
        catch { return ["The vault now lives in \(new.path), but the old folder \(old.path) could not be deleted (\(error.localizedDescription)). Delete it yourself."] }
        return []
    }

    /// Prepares `new` for adoption: created when missing; when empty and the project has a repo (`remote`), cloned from it
    /// so the vault keeps its history and its pushes. Leaves the old folder alone.
    public func adopt(_ new: URL, remote: String?, progress: @Sendable (String) -> Void) throws -> [String] {
        let existed = fm.fileExists(atPath: new.path)
        try fm.createDirectory(at: new, withIntermediateDirectories: true)
        guard let remote, !remote.isEmpty, entries(new)?.isEmpty == true else { return [] }
        progress("Getting the vault from its repo…")
        let r = runner.run(["git", "clone", "-q", remote, new.path], in: new.deletingLastPathComponent())
        guard r.status == 0 else {
            if !existed { try? fm.removeItem(at: new) } else { for n in (try? fm.contentsOfDirectory(atPath: new.path)) ?? [] { try? fm.removeItem(at: new.appendingPathComponent(n)) } }
            let said = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw VaultRelocateError.failed("Could not get the vault from its repo, so nothing changed. Git said: \(said)")
        }
        return []
    }

    private func failed(_ old: URL, _ why: String) -> VaultRelocateError {
        .failed("The move did not finish, so the vault stays in \(old.path). \(why)")
    }

    private func restoreEmpty(_ url: URL, _ had: Bool) throws { if had { try fm.createDirectory(at: url, withIntermediateDirectories: true) } }

    /// Why the vault at `url` is not the one that was moved, or nil.
    private func verify(_ url: URL, count: Int, remote: String) -> String? {
        let now = fileCount(url)
        if now != count { return "The new folder has \(now) files, the old one had \(count)." }
        if fm.fileExists(atPath: url.appendingPathComponent(".git").path) {
            let fsck = runner.run(["git", "fsck", "--connectivity-only"], in: url)
            if fsck.status != 0 {
                let said = (fsck.err.isEmpty ? fsck.out : fsck.err).split(separator: "\n").first.map(String.init) ?? "status \(fsck.status)"
                return "git fsck found a problem: \(said)"
            }
            let origin = vaultOrigin(url, runner: runner)
            if origin != remote { return "Its remote is \(origin.isEmpty ? "gone" : origin), not \(remote.isEmpty ? "none" : remote)." }
        }
        return nil
    }

    private func fileCount(_ url: URL) -> Int {
        ((try? fm.subpathsOfDirectory(atPath: url.path)) ?? []).filter { !quietNames.contains(($0 as NSString).lastPathComponent) }.count
    }

    private func onSameVolume(_ a: URL, _ b: URL) -> Bool {
        var near = b
        while !fm.fileExists(atPath: near.path) && near.path != "/" { near = near.deletingLastPathComponent() }
        func device(_ u: URL) -> String? { (try? fm.attributesOfItem(atPath: u.path))?[.systemNumber].map { "\($0)" } }
        guard let x = device(a), let y = device(near) else { return false }
        return x == y
    }
}
