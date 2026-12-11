import Foundation

// Step 8: the vault sync the app runs off the main actor. It keeps its journal and what it has seen in Application Support,
// creates each project's vault on first use (copying the old vault in once, when imports.json names one), writes events with
// one commit each, and pushes every 5 minutes. A failure is retried later and never stops the app's own work.

public struct VaultSyncState: Codable, Equatable, Sendable {
    public var journal = VaultJournal()
    public var watch = VaultWatch()
    public var imported: Set<String> = []
    /// project → owner/name, once the vault has a private repo.
    public var repos: [String: String] = [:]
    public var lastPush: [String: Date] = [:]
    public var conflicts: Set<String> = []
    /// project → the last problem, cleared by the next success.
    public var problems: [String: String] = [:]
    /// Projects already asked "Create private repo?".
    public var askedRepo: Set<String> = []
    public init() {}
}

public struct VaultProjectStatus: Equatable, Sendable {
    public var project: String
    public var folder: URL
    public var pending: Int
    public var repo: String?
    public var conflict: Bool
    public var problem: String?
    public var lastPush: Date?
}

public actor VaultSync {
    public let root: URL
    let file: URL
    let fs: any VaultFileSystem
    let runner: any CommandRunner
    let home: URL
    public private(set) var state: VaultSyncState
    public static let pushEvery: TimeInterval = 300

    public init(root: URL, file: URL, fs: any VaultFileSystem, runner: any CommandRunner, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.root = root; self.file = file; self.fs = fs; self.runner = runner; self.home = home
        state = (try? JSONDecoder().decode(VaultSyncState.self, from: Data(contentsOf: file))) ?? VaultSyncState()
    }

    public func folder(_ project: String) -> URL { moved[project] ?? folders[project] ?? defaultFolder(project) }
    private func defaultFolder(_ project: String) -> URL { root.appendingPathComponent(vaultFileName(project), isDirectory: true) }
    /// Step 9: folders set in Settings, and the sync settings (push interval, paused projects).
    public private(set) var folders: [String: URL] = [:]
    public private(set) var settings = VaultSyncSettings()
    /// Folders switched by a move or an adoption, kept until `configure` names the same folder, so a configure the app
    /// started before it saved the new path cannot send the sync back to the old one.
    private var moved: [String: URL] = [:]
    /// Projects being moved: nothing is written, committed or pushed for them.
    private var moving: Set<String> = []
    private let pushingNow = Flags()

    public func configure(folders: [String: URL], settings: VaultSyncSettings) {
        self.folders = folders; self.settings = settings
        for (p, url) in moved where (folders[p] ?? defaultFolder(p)).standardizedFileURL.path == url.standardizedFileURL.path { moved[p] = nil }
    }

    /// Step 9: stops all sync work for one project (no write, no commit, no push) until `resume`.
    public func pause(_ project: String) { moving.insert(project) }
    public func resume(_ project: String) { moving.remove(project) }
    public func isPaused(_ project: String) -> Bool { moving.contains(project) }
    /// True while a push of this project's vault runs. Readable from any thread.
    public nonisolated func isPushing(_ project: String) -> Bool { pushingNow.contains(project) }
    /// The project's vault is now in `url`.
    public func switchFolder(_ project: String, to url: URL) { moved[project] = url.standardizedFileURL }

    /// New events from the board and the dispatcher. `features` fills the index block per project.
    public func observe(_ cards: [VaultCardInput], features: [String: [VaultIndexFeature]], now: Date) {
        for e in vaultEvents(&state.watch, cards: cards, now: now) {
            state.journal.add(e.withIndexFeatures(features[e.project] ?? [], done: state.watch.doneByProject[e.project]))
        }
        save()
    }

    public func add(_ event: VaultEvent) { state.journal.add(event); save() }

    /// Cards waiting for a digest; each is handed out once.
    public func takeDigests() -> [String] { defer { state.watch.digests = []; save() }; return state.watch.digests }

    /// R144: every project the app knows, and every project imports.json names, has its vault (imported once), even before its first event.
    public func ensure(_ projects: [String]) {
        let named = (try? Data(contentsOf: root.appendingPathComponent("imports.json"))).flatMap { try? vaultImportMap($0, home: home) }.map { Array($0.keys) } ?? []
        for p in Set(projects + named) where !p.isEmpty && !moving.contains(p) && !FileManager.default.fileExists(atPath: folder(p).appendingPathComponent(".git").path) {
            do { _ = try ready(p); state.problems[p] = nil } catch { state.problems[p] = "\(error)" }
        }
        save()
    }

    /// Writes what is ready. Returns the projects that had a problem this time.
    public func drain(now: Date, jitter: Double) -> [String] {
        var troubled: [String] = []
        for e in state.journal.ready(now: now) {
            if troubled.contains(e.project) || moving.contains(e.project) { continue }
            do {
                let v = try ready(e.project)
                let r = try applyVaultEvent(e, vault: v, fs: fs, on: now)
                if !r.written.isEmpty { try VaultGit(vault: v, runner: runner, home: home).commit(message: e.message, paths: r.written) }
                state.journal.done(e.id)
                state.problems[e.project] = r.warnings.first
            } catch {
                state.journal.failed(e.id, now: now, jitter: jitter)
                state.problems[e.project] = "\(error)"
                troubled.append(e.project)
            }
        }
        save()
        return troubled
    }

    /// The vault folder, created, imported and made a repo on first use.
    private func ready(_ project: String) throws -> URL {
        let v = folder(project)
        if !state.imported.contains(project), let data = try? Data(contentsOf: root.appendingPathComponent("imports.json")),
           let map = try? vaultImportMap(data, home: home), let old = map[project] {
            if !FileManager.default.fileExists(atPath: v.path) || (try? FileManager.default.contentsOfDirectory(atPath: v.path))?.isEmpty == true {
                try importVault(from: old, into: v)
            }
            state.imported.insert(project)
        }
        let git = VaultGit(vault: v, runner: runner, home: home)
        let fresh = !FileManager.default.fileExists(atPath: v.appendingPathComponent(".git").path)
        try createVault(at: v, project: project, fs: fs)
        try git.initialize()
        if fresh { try git.commit(message: "\(project): vault created") }
        if state.repos[project] == nil, git.hasRemote,
           let url = runner.run(["git", "remote", "get-url", "origin"], in: v).out.trimmingCharacters(in: .whitespacesAndNewlines).firstMatch(of: /github\.com[:\/]([\w.-]+\/[\w.-]+?)(?:\.git)?$/) {
            state.repos[project] = String(url.1)
        }
        return v
    }

    /// Pushes every vault with a repo whose last push is 5 minutes old (or all, with `force`, as at quit).
    @discardableResult public func push(now: Date, force: Bool = false) -> [String: VaultPushOutcome] {
        var out: [String: VaultPushOutcome] = [:]
        for (project, repo) in state.repos.sorted(by: { $0.key < $1.key }) {
            if settings.paused.contains(project) || moving.contains(project) { continue }
            if !force, let last = state.lastPush[project], now.timeIntervalSince(last) < TimeInterval(max(1, settings.pushMinutes) * 60) { continue }
            pushingNow.insert(project)
            let r = VaultGit(vault: folder(project), runner: runner, home: home).push(repo: repo)
            pushingNow.remove(project)
            out[project] = r
            state.lastPush[project] = now
            switch r {
            case .pushed, .nothingToPush: state.conflicts.remove(project); state.problems[project] = nil
            case .conflict: state.conflicts.insert(project); state.problems[project] = "Conflict with GitHub: resolve it in the vault folder; pushes wait until then."
            case .notPrivate(let v): state.problems[project] = "\(repo) is \(v.lowercased()), not private: nothing is pushed to it."
            case .offline: break
            case .noRemote: state.repos[project] = nil
            case .failed(let why): state.problems[project] = "Push failed: \(why)"
            }
        }
        save()
        return out
    }

    /// `gh repo create <owner>/<project>-vault --private`. Nil when it worked; else gh's own words. Asked once per project.
    public func createRepo(project: String, owner: String) -> String? {
        state.askedRepo.insert(project)
        let v = folder(project), name = "\(owner)/\(vaultRepoName(project: project))"
        let r = VaultGit(vault: v, runner: runner, home: home).createRepo(name)
        guard r.status == 0 else { save(); return (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines) }
        state.repos[project] = name
        state.lastPush[project] = nil
        save()
        return nil
    }

    public func markAsked(_ project: String) { state.askedRepo.insert(project); save() }

    public func status() -> [VaultProjectStatus] {
        let projects = Set(state.journal.pending.map(\.event.project)).union(state.repos.keys).union(state.watch.doneByProject.keys)
            .union((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".json") } ?? [])
        return projects.sorted().map { p in
            VaultProjectStatus(project: p, folder: folder(p), pending: state.journal.pendingCount(project: p), repo: state.repos[p],
                               conflict: state.conflicts.contains(p), problem: state.problems[p], lastPush: state.lastPush[p])
        }
    }

    /// What is wrong with `url` as the project's vault folder for `mode`. Empty: fine.
    public func checkFolder(_ project: String, url: URL, mode: VaultRelocation) -> [VaultFolderProblem] {
        let current = folder(project)
        let others = Set(state.repos.keys).union(folders.keys).union(moved.keys).union(state.watch.doneByProject.keys)
            .union((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".json") } ?? [])
            .subtracting([project]).map(folder)
        return vaultFolderProblems(url, current: current, mode: mode, repo: state.repos[project], remote: vaultOrigin(current, runner: runner),
                                   taken: others, runner: runner, home: home)
    }

    /// Step 9: moves the project's vault to `url`, or adopts `url` as its vault. Pauses the project's sync, refuses while it is
    /// busy (a move only), does the file work off the actor so other vaults go on, then switches the folder and resumes.
    /// Returns notes for Sergio; throws `VaultRelocateError` with everything as it was.
    public func relocate(_ project: String, to url: URL, mode: VaultRelocation, obsidianRunning: Bool, sameVolume: Bool? = nil,
                         progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> [String] {
        guard !moving.contains(project) else { throw VaultRelocateError.busy(["This vault is already being moved."]) }
        let url = url.standardizedFileURL, old = folder(project)
        let problems = checkFolder(project, url: url, mode: mode)
        guard problems.isEmpty else { throw VaultRelocateError.refused(problems) }
        pause(project)
        defer { resume(project) }
        if mode == .move {
            let blockers = vaultMoveBlockers(vault: old, obsidianRunning: obsidianRunning, pushing: isPushing(project))
            guard blockers.isEmpty else { throw VaultRelocateError.busy(blockers) }
        }
        let remote = vaultOrigin(old, runner: runner)
        let fromRepo = !remote.isEmpty ? remote : state.repos[project].map { "https://github.com/\($0).git" }
        let relocator = VaultRelocator(runner: runner, sameVolume: sameVolume)
        let notes = try await Task.detached {
            mode == .move ? try relocator.move(from: old, to: url, progress: progress) : try relocator.adopt(url, remote: fromRepo, progress: progress)
        }.value
        switchFolder(project, to: url)
        state.conflicts.remove(project); state.problems[project] = nil; state.lastPush[project] = nil
        if mode == .adopt {
            progress("Making the vault's files…")
            do { _ = try ready(project) } catch { state.problems[project] = "\(error)" }
        }
        save()
        return notes
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: file, options: .atomic)
    }
}

/// A set behind a lock, read from outside the actor.
final class Flags: @unchecked Sendable {
    private let lock = NSLock()
    private var set: Set<String> = []
    func insert(_ s: String) { lock.lock(); set.insert(s); lock.unlock() }
    func remove(_ s: String) { lock.lock(); set.remove(s); lock.unlock() }
    func contains(_ s: String) -> Bool { lock.lock(); defer { lock.unlock() }; return set.contains(s) }
}
