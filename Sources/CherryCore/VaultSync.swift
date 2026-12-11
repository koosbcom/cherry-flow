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

    public func folder(_ project: String) -> URL { folders[project] ?? root.appendingPathComponent(vaultFileName(project), isDirectory: true) }
    /// Step 9: folders set in Settings, and the sync settings (push interval, paused projects).
    public private(set) var folders: [String: URL] = [:]
    public private(set) var settings = VaultSyncSettings()
    public func configure(folders: [String: URL], settings: VaultSyncSettings) { self.folders = folders; self.settings = settings }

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
        for p in Set(projects + named) where !p.isEmpty && !FileManager.default.fileExists(atPath: folder(p).appendingPathComponent(".git").path) {
            do { _ = try ready(p); state.problems[p] = nil } catch { state.problems[p] = "\(error)" }
        }
        save()
    }

    /// Writes what is ready. Returns the projects that had a problem this time.
    public func drain(now: Date, jitter: Double) -> [String] {
        var troubled: [String] = []
        for e in state.journal.ready(now: now) {
            if troubled.contains(e.project) { continue }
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
            if settings.paused.contains(project) { continue }
            if !force, let last = state.lastPush[project], now.timeIntervalSince(last) < TimeInterval(max(1, settings.pushMinutes) * 60) { continue }
            let r = VaultGit(vault: folder(project), runner: runner, home: home).push(repo: repo)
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

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: file, options: .atomic)
    }
}
