import Foundation

// Step 9, part 1: where a project's vault lives. Settings can move the vault (with its .git) to another folder or adopt one
// that is empty or already this project's vault. A move pauses that vault's sync, refuses while git, a push or Obsidian is
// busy with it, renames on one disk or copies, checks and only then deletes across disks, and puts everything back on any
// failure: the old folder stays intact until the new one is checked.

extension VaultFolderProblem {
    /// `.containsRepoOrVault(tooManyFolders)`: the folder has too many folders below it to check.
    public static let tooManyFolders = "too many folders to check"
    /// What to tell Sergio, in plain words.
    public var explanation: String {
        switch self {
        case .cloudSynced(let s): coreText("%@ syncs this folder. Git and a sync service changing the same files can corrupt the vault: pick a folder outside it.", table: "Settings", s)
        case .insideLibrary: coreText("This folder is inside ~/Library, where macOS and apps keep their own files. Pick a folder you can see in Finder.", table: "Settings")
        case .nested(let p): coreText("This folder is inside %@, another repo, Obsidian vault or vault folder. A vault inside another one confuses both.", table: "Settings", p)
        case .containsRepoOrVault(let p) where p == VaultFolderProblem.tooManyFolders:
            coreText("This folder has too many folders below it to check (over 20,000) for other repos or vaults. Pick a smaller folder.", table: "Settings")
        case .containsRepoOrVault(let p): coreText("This folder holds another repo or Obsidian vault (%@).", table: "Settings", p)
        case .otherRemote(let r): r.isEmpty ? coreText("This folder is a git repo with no remote, but this project's vault has one.", table: "Settings")
                                            : coreText("This folder is a git repo of %@, not of this project's vault.", table: "Settings", r)
        case .notEmpty: coreText("This folder has files and is not this project's vault. Pick an empty folder, or one that is this project's vault.", table: "Settings")
        case .notWritable: coreText("Cherry Flow cannot write in this folder.", table: "Settings")
        case .sameFolder: coreText("The vault is already in this folder.", table: "Settings")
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

/// Host (lower-cased) and path of a remote URL: `scheme://[user@]host[:port]/path` or scp-like `[user@]host:path`. Nil for a local path.
func remoteParts(_ url: String) -> (host: String, path: String)? {
    let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
    if u.contains("://") {
        guard let c = URLComponents(string: u), let h = c.host, !h.isEmpty else { return nil }
        return (h.lowercased(), c.path)
    }
    guard let colon = u.firstIndex(of: ":") else { return nil }
    let before = u[..<colon]
    guard !before.isEmpty, !before.contains("/"), let host = before.split(separator: "@").last, !host.isEmpty else { return nil }
    return (host.lowercased(), String(u[u.index(after: colon)...]))
}

/// `owner/name` of a GitHub remote URL (https, ssh or scp-like, any user or port), else nil. Only github.com's own hosts count.
public func githubRepo(fromRemote url: String) -> String? {
    guard let (host, path) = remoteParts(url), ["github.com", "www.github.com", "ssh.github.com"].contains(host) else { return nil }
    var p = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if p.hasSuffix(".git") { p.removeLast(4) }
    let parts = p.split(separator: "/", omittingEmptySubsequences: false)
    let ok = parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) } }
    return ok ? p : nil
}

/// `origin`'s URL in a repo folder, "" when it has none.
public func vaultOrigin(_ folder: URL, runner: any CommandRunner) -> String {
    let r = runner.run(["git", "remote", "get-url", "origin"], in: folder)
    return r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
}

/// The file in every vault that names its project, so one project's vault is never used as another's. Hidden from Obsidian.
public let vaultMarkerName = ".cherry-flow-project"

/// The project a vault folder's marker names, or nil.
public func vaultMarker(_ folder: URL) -> String? {
    (try? String(contentsOf: folder.appendingPathComponent(vaultMarkerName), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Where a cross-disk move parks the old folder until the new one is saved: beside it, hidden, so nothing writes to it.
public func vaultParking(_ old: URL) -> URL { old.deletingLastPathComponent().appendingPathComponent(".\(old.lastPathComponent).moving", isDirectory: true) }

private let quietNames: Set<String> = [".DS_Store", ".localized"]

private func entries(_ url: URL) -> [String]? {
    (try? FileManager.default.contentsOfDirectory(atPath: url.path)).map { $0.filter { !quietNames.contains($0) } }
}

private func isRepoOrVault(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) || FileManager.default.fileExists(atPath: url.appendingPathComponent(".obsidian").path)
}

private func resolved(_ u: URL) -> String {
    // Resolve the part that exists (a symlink to the vault is the vault), then add back what does not exist yet.
    var head = u.standardizedFileURL, tail: [String] = []
    while !FileManager.default.fileExists(atPath: head.path) && head.path != "/" { tail.insert(head.lastPathComponent, at: 0); head = head.deletingLastPathComponent() }
    var path = head.resolvingSymlinksInPath().path
    for t in tail { path = (path == "/" ? "" : path) + "/" + t }
    return path
}
private func same(_ a: URL, _ b: URL) -> Bool { resolved(a) == resolved(b) }
private func inside(_ a: String, _ b: String) -> Bool { a.hasPrefix(b == "/" ? "/" : b + "/") }

private enum Below { case none, found(URL), tooMany }

/// The first repo or vault below `url` (not `url` itself), looking a few levels down.
private func repoOrVaultBelow(_ url: URL, depth: Int = 5) -> Below {
    var level = [url], seen = 0
    for _ in 0..<depth {
        var next: [URL] = []
        for dir in level {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name != ".git" && name != ".obsidian" {
                let child = dir.appendingPathComponent(name, isDirectory: true)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue,
                      (try? FileManager.default.destinationOfSymbolicLink(atPath: child.path)) == nil else { continue }
                if isRepoOrVault(child) { return .found(child) }
                seen += 1
                if seen > 20_000 { return .tooMany }
                next.append(child)
            }
        }
        level = next
    }
    return .none
}

/// What is wrong with `url` as `project`'s vault folder. `current` is where the vault is now, `repo` its private repo
/// (owner/name) if it has one, `remote` the current vault's origin URL, `taken` other projects' vault folders and folders
/// being moved into, `defaultFolder` the project's own folder in the default root (no other folder there is allowed).
/// Reads the disk (a few levels down): call it off the main thread. Empty: fine.
public func vaultFolderProblems(_ url: URL, current: URL, mode: VaultRelocation, repo: String?, remote: String?, taken: [URL] = [],
                                project: String? = nil, defaultFolder: URL? = nil,
                                runner: any CommandRunner, home: URL) -> [VaultFolderProblem] {
    let url = url.standardizedFileURL, fm = FileManager.default
    if same(url, current) { return [.sameFolder] }
    var out: [VaultFolderProblem] = []
    let p = resolved(url), lib = home.standardizedFileURL.path + "/Library"
    if let cloud = cloudService(url, home: home) ?? cloudService(URL(fileURLWithPath: p), home: home) { out.append(.cloudSynced(cloud)) }
    else if p == lib || inside(p, lib) || url.path == lib || inside(url.path, lib) { out.append(.insideLibrary) }

    var nested: String?
    if let d = defaultFolder {
        let root = resolved(d.deletingLastPathComponent())
        if (p == root || inside(p, root)) && p != resolved(d) { nested = root }
    }
    for t in taken.map(resolved) where nested == nil && (p == t || inside(p, t)) && p != t { nested = t }
    var up = URL(fileURLWithPath: p).deletingLastPathComponent()
    while nested == nil && up.path != "/" && !up.path.isEmpty {
        if isRepoOrVault(up) { nested = up.path }
        up = up.deletingLastPathComponent()
    }
    if let nested { out.append(.nested(nested)) }

    var nearest = url
    while !fm.fileExists(atPath: nearest.path) && nearest.path != "/" { nearest = nearest.deletingLastPathComponent() }
    if !fm.isWritableFile(atPath: nearest.path) { out.append(.notWritable) }

    if taken.contains(where: { same($0, url) }) { out.append(.notEmpty); return out }
    if let t = taken.map(resolved).first(where: { inside($0, p) }) { out.append(.containsRepoOrVault(t)); return out }
    guard fm.fileExists(atPath: url.path) else { return out }
    switch repoOrVaultBelow(url) {
    case .found(let below): out.append(.containsRepoOrVault(below.path))
    case .tooMany: out.append(.containsRepoOrVault(VaultFolderProblem.tooManyFolders))
    case .none: break
    }
    if entries(url)?.isEmpty ?? false { return out }
    switch mode {
    case .move: out.append(.notEmpty)
    case .adopt:
        guard fm.fileExists(atPath: url.appendingPathComponent(".git").path) else { out.append(.notEmpty); break }
        if let project, let marker = vaultMarker(url), marker != project { out.append(.notEmpty); break }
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
    if obsidianRunning { out.append(coreText("Obsidian is open. Quit it first: moving a vault while Obsidian has it open has wiped vaults.", table: "Settings")) }
    if FileManager.default.fileExists(atPath: vault.appendingPathComponent(".git/index.lock").path) {
        out.append(coreText("Git is busy in this vault (.git/index.lock exists). Wait for it to finish; if nothing is running, delete that file.", table: "Settings"))
    }
    if pushing { out.append(coreText("A push to GitHub is running. Try again in a minute.", table: "Settings")) }
    return out
}

/// A count inside the Settings message `key`: grouped the way the user's locale writes it once the message is translated
/// (12.345 in pt-BR); the English text keeps today's plain digits.
func shownCount(_ n: Int, _ key: String) -> String {
    (CoreText.current?(key, "Settings") ?? key) == key ? "\(n)" : shownNumber(n)
}

public enum VaultRelocateError: Error, Equatable, CustomStringConvertible {
    /// Something is busy with the vault now: try again later.
    case busy([String])
    case refused([VaultFolderProblem])
    case failed(String)
    /// A Settings key and its `%@` arguments, kept as a fact so a saved problem shows in the reader's language.
    case message(String, [String])
    public var description: String {
        switch self {
        case .message(let key, let args): settingsText(key, args)
        case .busy(let why): why.joined(separator: " ")
        case .refused(let problems): problems.map(\.explanation).joined(separator: " ")
        case .failed(let why): why
        }
    }
}

/// A move whose new folder is in place and checked, and whose old folder is not deleted yet.
public struct VaultMovePlan: Sendable {
    public var old: URL
    public var new: URL
    /// Cross-disk: where the old folder waits (hidden) until the new path is saved. Nil: renamed on one disk.
    public var parked: URL?
    /// The new folder was an empty folder before (put back on undo).
    var hadFolder: Bool
    /// What the parked folder held when the copy was checked; it is deleted only if it still holds exactly that.
    var snapshot: [String: String] = [:]
}

/// The file work of a move or an adoption. It knows nothing of the sync; `VaultSync.relocate` pauses and resumes around it.
public struct VaultRelocator: Sendable {
    public var runner: any CommandRunner
    /// Nil: compare the two folders' disks. Tests force a copy with false.
    public var sameVolume: Bool?
    public init(runner: any CommandRunner, sameVolume: Bool? = nil) { self.runner = runner; self.sameVolume = sameVolume }

    private var fm: FileManager { .default }

    /// Puts the vault at `new` (which must not exist or be empty), checked, keeping the old folder until `finish`. Nil when
    /// there was no vault yet (the new folder is just made). Throws with plain words, and with everything as it was.
    public func place(from old: URL, to new: URL, progress: @Sendable (String) -> Void) throws -> VaultMovePlan? {
        guard fm.fileExists(atPath: old.path) else { try fm.createDirectory(at: new, withIntermediateDirectories: true); return nil }
        progress(coreText("Checking the vault…", table: "Settings"))
        let remote = vaultOrigin(old, runner: runner)
        let hadFolder = fm.fileExists(atPath: new.path)
        if hadFolder { guard entries(new)?.isEmpty == true else { throw VaultRelocateError.refused([.notEmpty]) } }
        do { try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true) }
        catch { throw failed(old, coreText("Could not make %@: %@", table: "Settings", new.deletingLastPathComponent().path, error.localizedDescription)) }

        if sameVolume ?? onSameVolume(old, new) {
            progress(coreText("Moving the folder…", table: "Settings"))
            do { try putInPlace(old, at: new, hadFolder: hadFolder) } catch { throw failed(old, coreText("The folder could not be moved: %@", table: "Settings", error.localizedDescription)) }
            progress(coreText("Checking the moved vault…", table: "Settings"))
            if let why = checkRepo(new, remote: remote) {
                do { try rename(new, old); if hadFolder { try fm.createDirectory(at: new, withIntermediateDirectories: true) } }
                catch { throw VaultRelocateError.failed(coreText("The moved vault failed its check (%@) and could not be moved back: it is in %@. Move it back to %@ in Finder.", table: "Settings", why, new.path, old.path)) }
                throw failed(old, why)
            }
            return VaultMovePlan(old: old, new: new, parked: nil, hadFolder: hadFolder)
        }

        let parked = vaultParking(old)
        guard !fm.fileExists(atPath: parked.path) else {
            throw VaultRelocateError.failed(coreText("An earlier move left %@. Look inside, then delete it or rename it back, and try again.", table: "Settings", parked.path))
        }
        progress(coreText("Setting the old folder aside…", table: "Settings"))
        do { try rename(old, parked) } catch { throw failed(old, coreText("The old folder could not be set aside: %@", table: "Settings", error.localizedDescription)) }
        let partial = new.deletingLastPathComponent().appendingPathComponent("\(new.lastPathComponent).partial-\(UUID().uuidString)", isDirectory: true)
        func back(_ why: String) -> VaultRelocateError {
            try? fm.removeItem(at: partial)
            do { try rename(parked, old) } catch {
                return .failed(coreText("The move did not finish (%@), and the old folder could not be put back: it is in %@. Rename it back to %@.", table: "Settings", why, parked.path, old.lastPathComponent))
            }
            return failed(old, why)
        }
        progress(coreText("Copying to the other disk…", table: "Settings"))
        do { try copyTree(parked, partial) } catch { throw back(coreText("The copy failed: %@", table: "Settings", error.localizedDescription)) }
        progress(coreText("Checking the copy (every file, git, remote)…", table: "Settings"))
        if let why = compareTrees(parked, partial) ?? checkRepo(partial, remote: remote) { throw back(why) }
        let snapshot = fingerprint(parked)
        do { try putInPlace(partial, at: new, hadFolder: hadFolder) } catch { throw back(coreText("The copy could not be put in place: %@", table: "Settings", error.localizedDescription)) }
        return VaultMovePlan(old: old, new: new, parked: parked, hadFolder: hadFolder, snapshot: snapshot)
    }

    /// Puts things back as they were before `place` (the new path could not be saved).
    public func undo(_ plan: VaultMovePlan) throws {
        if let parked = plan.parked {
            try fm.removeItem(at: plan.new)
            try rename(parked, plan.old)
        } else {
            try rename(plan.new, plan.old)
        }
        if plan.hadFolder { try fm.createDirectory(at: plan.new, withIntermediateDirectories: true) }
    }

    /// Deletes the parked old folder, once the new path is saved and the sync uses it. Returns notes for Sergio.
    public func finish(_ plan: VaultMovePlan) -> [String] {
        guard let parked = plan.parked else { return [] }
        if fingerprint(parked) != plan.snapshot {
            return [coreText("Something changed in the old folder during the move, so it was kept as %@. Compare it with the new one, then delete it yourself.", table: "Settings", parked.path)]
        }
        do { try fm.removeItem(at: parked) }
        catch { return [coreText("The vault now lives in %@, but the old folder %@ could not be deleted (%@). Delete it yourself.", table: "Settings", plan.new.path, parked.path, error.localizedDescription)] }
        return []
    }

    /// Makes `new` ready for adoption: created when missing; when empty and the project has a repo (`remote`), cloned from
    /// it (beside it, then put in place) so the vault keeps its history and its pushes. True when it made or filled `new`.
    public func adopt(_ new: URL, remote: String?, progress: @Sendable (String) -> Void) throws -> Bool {
        let existed = fm.fileExists(atPath: new.path)
        guard let remote, !remote.isEmpty, !existed || entries(new)?.isEmpty == true else {
            if !existed { try fm.createDirectory(at: new, withIntermediateDirectories: true) }
            return !existed
        }
        progress(coreText("Getting the vault from its repo…", table: "Settings"))
        try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = new.deletingLastPathComponent().appendingPathComponent("\(new.lastPathComponent).partial-\(UUID().uuidString)", isDirectory: true)
        let r = runner.run(["git", "clone", "-q", remote, partial.path], in: new.deletingLastPathComponent())
        guard r.status == 0 else {
            try? fm.removeItem(at: partial)
            let said = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw VaultRelocateError.failed(coreText("Could not get the vault from its repo, so nothing changed. Git said: %@", table: "Settings", said))
        }
        do { try putInPlace(partial, at: new, hadFolder: existed) }
        catch { try? fm.removeItem(at: partial); throw VaultRelocateError.failed(coreText("The vault could not be put in %@, so nothing changed: %@", table: "Settings", new.path, error.localizedDescription)) }
        return true
    }

    /// Undoes `adopt` when it made or filled the folder: empties it again (or removes it if it made it).
    public func undoAdopt(_ new: URL, made: Bool, existed: Bool) {
        guard made else { return }
        try? fm.removeItem(at: new)
        if existed { try? fm.createDirectory(at: new, withIntermediateDirectories: true) }
    }

    private func failed(_ old: URL, _ why: String) -> VaultRelocateError {
        .failed(coreText("The move did not finish, so the vault stays in %@. %@", table: "Settings", old.path, why))
    }

    /// Renames `from` to `to`; an empty folder at `to` (quiet files aside) is replaced, never a folder with files.
    private func putInPlace(_ from: URL, at to: URL, hadFolder: Bool) throws {
        if hadFolder {
            for n in (try? fm.contentsOfDirectory(atPath: to.path)) ?? [] where quietNames.contains(n) { try fm.removeItem(at: to.appendingPathComponent(n)) }
            // rmdir: fails if anything appeared in it meanwhile.
            guard rmdir(to.path) == 0 else { throw VaultRelocateError.failed(coreText("%@ is no longer empty.", table: "Settings", to.path)) }
        }
        try rename(from, to)
    }

    private func rename(_ a: URL, _ b: URL) throws {
        guard !fm.fileExists(atPath: b.path) else { throw VaultRelocateError.failed(coreText("%@ already exists.", table: "Settings", b.path)) }
        try fm.moveItem(at: a, to: b)
    }

    /// Why the repo at `url` is not a sound copy, or nil.
    private func checkRepo(_ url: URL, remote: String) -> String? {
        guard fm.fileExists(atPath: url.appendingPathComponent(".git").path) else { return nil }
        let fsck = runner.run(["git", "fsck", "--connectivity-only"], in: url)
        if fsck.status != 0 {
            let said = (fsck.err.isEmpty ? fsck.out : fsck.err).split(separator: "\n").first.map(String.init) ?? coreText("status %lld", table: "Settings", Int(fsck.status))
            return coreText("git fsck found a problem: %@", table: "Settings", said)
        }
        let origin = vaultOrigin(url, runner: runner)
        if origin != remote {
            return coreText("Its remote is %@, not %@.", table: "Settings", origin.isEmpty ? coreText("gone", table: "Settings") : origin,
                            remote.isEmpty ? coreText("none", table: "Settings") : remote)
        }
        return nil
    }

    /// Copies a folder: files byte for byte, empty folders, symlinks as symlinks, permissions and dates.
    private func copyTree(_ from: URL, _ to: URL) throws {
        let a = try fm.attributesOfItem(atPath: from.path)
        try fm.createDirectory(at: to, withIntermediateDirectories: false)
        for name in try fm.contentsOfDirectory(atPath: from.path) {
            let src = from.appendingPathComponent(name), dst = to.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: src.path)
            switch attrs[.type] as? FileAttributeType {
            case .typeDirectory?: try copyTree(src, dst)
            case .typeSymbolicLink?: try fm.createSymbolicLink(atPath: dst.path, withDestinationPath: try fm.destinationOfSymbolicLink(atPath: src.path))
            case .typeRegular?:
                try fm.copyItem(atPath: src.path, toPath: dst.path)
                try fm.setAttributes(keep(attrs), ofItemAtPath: dst.path)
            default: throw VaultRelocateError.failed(coreText("%@ is not a file, folder or link.", table: "Settings", src.path))
            }
        }
        try fm.setAttributes(keep(a), ofItemAtPath: to.path)
    }

    private func keep(_ a: [FileAttributeKey: Any]) -> [FileAttributeKey: Any] {
        var out: [FileAttributeKey: Any] = [:]
        out[.posixPermissions] = a[.posixPermissions]; out[.modificationDate] = a[.modificationDate]
        return out
    }

    /// Why `copy` is not `source` (paths, kinds, permissions, link targets, every byte), or nil.
    private func compareTrees(_ source: URL, _ copy: URL) -> String? {
        let fs = (try? fm.subpathsOfDirectory(atPath: source.path)) ?? [], fc = (try? fm.subpathsOfDirectory(atPath: copy.path)) ?? []
        if Set(fs) != Set(fc) { let key = "The copy has %@ files and folders, the old folder %@."
            return coreText(key, table: "Settings", shownCount(fc.count, key), shownCount(fs.count, key)) }
        for rel in [""] + fs {
            let a = rel.isEmpty ? source : source.appendingPathComponent(rel), b = rel.isEmpty ? copy : copy.appendingPathComponent(rel)
            guard let x = try? fm.attributesOfItem(atPath: a.path), let y = try? fm.attributesOfItem(atPath: b.path) else { return coreText("%@ could not be read.", table: "Settings", rel) }
            let kind = x[.type] as? FileAttributeType
            if kind != y[.type] as? FileAttributeType || (x[.posixPermissions] as? NSNumber) != (y[.posixPermissions] as? NSNumber) { return coreText("%@ differs in the copy.", table: "Settings", rel) }
            if kind == .typeSymbolicLink, (try? fm.destinationOfSymbolicLink(atPath: a.path)) != (try? fm.destinationOfSymbolicLink(atPath: b.path)) { return coreText("The link %@ differs in the copy.", table: "Settings", rel) }
            if kind == .typeRegular, !sameBytes(a, b) { return coreText("%@ differs in the copy.", table: "Settings", rel) }
        }
        return nil
    }

    private func sameBytes(_ a: URL, _ b: URL) -> Bool {
        guard let x = FileHandle(forReadingAtPath: a.path), let y = FileHandle(forReadingAtPath: b.path) else { return false }
        defer { try? x.close(); try? y.close() }
        while true {
            let p = x.readData(ofLength: 1 << 20), q = y.readData(ofLength: 1 << 20)
            if p != q { return false }
            if p.isEmpty { return true }
        }
    }

    /// Path → kind, size and date of everything in a folder, to see whether anything changed.
    private func fingerprint(_ url: URL) -> [String: String] {
        var out: [String: String] = [:]
        for rel in (try? fm.subpathsOfDirectory(atPath: url.path)) ?? [] {
            let a = try? fm.attributesOfItem(atPath: url.appendingPathComponent(rel).path)
            out[rel] = "\(a?[.type] ?? "")|\(a?[.size] ?? "")|\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        return out
    }

    private func onSameVolume(_ a: URL, _ b: URL) -> Bool {
        var near = b
        while !fm.fileExists(atPath: near.path) && near.path != "/" { near = near.deletingLastPathComponent() }
        func device(_ u: URL) -> String? { (try? fm.attributesOfItem(atPath: u.path))?[.systemNumber].map { "\($0)" } }
        guard let x = device(a), let y = device(near) else { return false }
        return x == y
    }
}
