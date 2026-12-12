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
    /// project → the last problem, cleared by the next success. Kept as facts, so it shows in the language of whoever reads it.
    public var problems: [String: VaultProblem] = [:]
    /// Projects already asked "Create private repo?".
    public var askedRepo: Set<String> = []
    /// Step 9: project → the folder its last move or adoption chose.
    public var chosen: [String: String] = [:]
    /// Step 9: project → folders it moved away from. A configure naming one of them (sent before the app saved the new
    /// path) is ignored while the chosen folder is a vault, and no vault is ever made there again by itself.
    public var left: [String: [String]] = [:]
    public init() {}

    // Files written before a field existed decode with its default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        journal = try c.decodeIfPresent(VaultJournal.self, forKey: .journal) ?? VaultJournal()
        watch = try c.decodeIfPresent(VaultWatch.self, forKey: .watch) ?? VaultWatch()
        imported = try c.decodeIfPresent(Set<String>.self, forKey: .imported) ?? []
        repos = try c.decodeIfPresent([String: String].self, forKey: .repos) ?? [:]
        lastPush = try c.decodeIfPresent([String: Date].self, forKey: .lastPush) ?? [:]
        conflicts = try c.decodeIfPresent(Set<String>.self, forKey: .conflicts) ?? []
        // Files written before problems were kept as facts hold the text shown then, in either language.
        if let facts = try? c.decodeIfPresent([String: VaultProblem].self, forKey: .problems) { problems = facts }
        else { problems = (try c.decodeIfPresent([String: String].self, forKey: .problems))?.mapValues { VaultProblem.fact(saved: $0) ?? .saved($0) } ?? [:] }
        askedRepo = try c.decodeIfPresent(Set<String>.self, forKey: .askedRepo) ?? []
        chosen = try c.decodeIfPresent([String: String].self, forKey: .chosen) ?? [:]
        left = try c.decodeIfPresent([String: [String]].self, forKey: .left) ?? [:]
    }
}

/// A vault's last problem, as a fact. `text` writes it in the current language (`coreText`'s "Settings" table); git's and the
/// system's own words stay as they came.
public enum VaultProblem: Codable, Equatable, Sendable {
    case conflict
    case notPrivate(repo: String, visibility: String)
    /// git's own words after a failed push.
    case pushFailed(String)
    /// A Settings key and its `%@` arguments (from `VaultRelocateError.message`).
    case message(key: String, args: [String])
    /// Text that is not Cherry Flow's own (a writer warning, a system error).
    case text(String)
    /// Text saved before problems were facts, in whatever language was shown then. Read again as a fact when it is one.
    case saved(String)

    public var text: String {
        switch self {
        case .conflict: coreText("Conflict with GitHub: resolve it in the vault folder; pushes wait until then.", table: "Settings")
        case .notPrivate(let repo, let v): coreText("%@ is %@, not private: nothing is pushed to it.", table: "Settings", repo, visibilityWord(v))
        case .pushFailed(let why): coreText("Push failed: %@", table: "Settings", why)
        case .message(let key, let args): settingsText(key, args)
        case .text(let s): s
        case .saved(let s): VaultProblem.fact(saved: s)?.text ?? s
        }
    }

    /// What an error becomes: its fact when Cherry Flow wrote it, else its own words.
    init(_ error: any Error) {
        if case .message(let key, let args)? = error as? VaultRelocateError { self = .message(key: key, args: args) } else { self = .text("\(error)") }
    }

    /// Cherry Flow's own problems a file from before problems were facts may hold as text, in either language.
    static let savedKeys = [
        "Conflict with GitHub: resolve it in the vault folder; pushes wait until then.",
        "%@ is %@, not private: nothing is pushed to it.",
        "Push failed: %@",
        "An unfinished move left this vault in %@. Rename it back to %@, or finish the move in Settings.",
        "This vault moved away from %@; Cherry Flow does not start a new one there. Pick its folder in Settings.",
        "The vault folder %@ is missing. Pick it again in Settings.",
        "%@ holds files but is not a git repo, so Cherry Flow does not make it a vault by itself.",
        "%@ is the vault of %@, not of %@.",
    ]

    /// The pt-BR text of those problems (and of gh's visibilities), as the Settings catalog has it, so a file saved while the app
    /// showed Portuguese is read back whatever the language now. Only for reading old files; never shown from here.
    static let savedInPortuguese: [String: String] = [
        "Conflict with GitHub: resolve it in the vault folder; pushes wait until then.": "Conflito com o GitHub: resolva na pasta do vault; os envios esperam até lá.",
        "%@ is %@, not private: nothing is pushed to it.": "%@ é %@, não privado: nada é enviado para ele.",
        "Push failed: %@": "O envio falhou: %@",
        "An unfinished move left this vault in %@. Rename it back to %@, or finish the move in Settings.": "Uma mudança inacabada deixou este vault em %@. Renomeie-o de volta para %@ ou termine a mudança em Configurações.",
        "This vault moved away from %@; Cherry Flow does not start a new one there. Pick its folder in Settings.": "Este vault saiu de %@; o Cherry Flow não começa um novo lá. Escolha a pasta dele em Configurações.",
        "The vault folder %@ is missing. Pick it again in Settings.": "A pasta do vault %@ sumiu. Escolha-a de novo em Configurações.",
        "%@ holds files but is not a git repo, so Cherry Flow does not make it a vault by itself.": "%@ tem arquivos mas não é um repositório git, então o Cherry Flow não a transforma em vault sozinho.",
        "%@ is the vault of %@, not of %@.": "%@ é o vault de %@, não de %@.",
        "public": "público",
        "internal": "interno",
    ]

    /// The fact behind text saved before problems were facts, written in English or in the language of the hook in effect
    /// now; nil when the text is not one of Cherry Flow's own problems (it then shows as it was saved).
    static func fact(saved s: String) -> VaultProblem? {
        for key in savedKeys {
            let formats = [key, CoreText.current?(key, "Settings"), savedInPortuguese[key]].compactMap { $0 }
            for format in formats {
                guard let args = savedArguments(s, format) else { continue }
                switch key {
                case savedKeys[0]: return .conflict
                case savedKeys[1]: return .notPrivate(repo: args[0], visibility: visibilityValue(args[1]))
                case savedKeys[2]: return .pushFailed(args[0])
                default: return .message(key: key, args: args)
                }
            }
        }
        return nil
    }
}

/// The `%@` arguments of `text` read against `format`, or nil when it does not fit.
func savedArguments(_ text: String, _ format: String) -> [String]? {
    let parts = format.components(separatedBy: "%@").map(NSRegularExpression.escapedPattern(for:))
    guard let regex = try? NSRegularExpression(pattern: "^" + parts.joined(separator: "(.+)") + "$", options: [.dotMatchesLineSeparators]),
          let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: text).map { String(text[$0]) } }
}

/// gh's visibility behind a word saved in either language ("público" → "public").
func visibilityValue(_ shown: String) -> String {
    for v in ["public", "internal"] where shown == v || shown == visibilityWord(v) || shown == VaultProblem.savedInPortuguese[v] { return v }
    return shown
}

/// A repo visibility as gh says it (lower-cased), in the current language; one gh adds later stays as it is.
func visibilityWord(_ v: String) -> String {
    switch v.lowercased() {
    case "public": coreText("public", table: "Settings")
    case "internal": coreText("internal", table: "Settings")
    default: v.lowercased()
    }
}

/// `coreText` for a key whose `%@` arguments come as a list.
func settingsText(_ key: String, _ args: [String]) -> String {
    let format = CoreText.current?(key, "Settings") ?? key
    return String(format: format, locale: Locale(identifier: "en_US_POSIX"), arguments: args.map { $0 as CVarArg })
}

/// Runs `body` off the actor with the caller's `withCoreText` hook, which `Task.detached` would otherwise drop.
func detachedKeepingText<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    let hook = CoreText.override
    return try await Task.detached { try CoreText.$override.withValue(hook, operation: body) }.value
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

    /// The folder Settings names (or the default), unless it is one the project moved away from while its chosen folder exists.
    public func folder(_ project: String) -> URL {
        let set = (folders[project] ?? defaultFolder(project)).standardizedFileURL
        if let chosen = state.chosen[project], chosen != set.path, state.left[project]?.contains(set.path) == true,
           FileManager.default.fileExists(atPath: chosen) {
            return chosenURL[project].flatMap { $0.path == chosen ? $0 : nil } ?? URL(fileURLWithPath: chosen, isDirectory: true)
        }
        return set
    }
    public func defaultFolder(_ project: String) -> URL { root.appendingPathComponent(vaultFileName(project), isDirectory: true) }
    /// Step 9: folders set in Settings, and the sync settings (push interval, paused projects).
    public private(set) var folders: [String: URL] = [:]
    public private(set) var settings = VaultSyncSettings()
    /// Projects being moved: nothing is written, committed or pushed for them.
    private var moving: Set<String> = []
    /// Project → the folder a move or adoption is filling now. No other project may take it.
    private var relocating: [String: URL] = [:]
    /// The chosen folders as they were given (the same URL back, not a rebuilt one).
    private var chosenURL: [String: URL] = [:]
    private let pushingNow = Flags()

    public func configure(folders: [String: URL], settings: VaultSyncSettings) {
        self.folders = folders; self.settings = settings
    }

    /// Step 9: stops all sync work for one project (no write, no commit, no push) until `resume`.
    public func pause(_ project: String) { moving.insert(project) }
    public func resume(_ project: String) { moving.remove(project) }
    public func isPaused(_ project: String) -> Bool { moving.contains(project) }
    /// True while a push of this project's vault runs. Readable from any thread.
    public nonisolated func isPushing(_ project: String) -> Bool { pushingNow.contains(project) }
    /// The project's vault is now in `url`; the folder it was in is left behind for good.
    public func switchFolder(_ project: String, to url: URL) {
        let old = folder(project).standardizedFileURL.path, new = url.standardizedFileURL.path
        state.chosen[project] = new; chosenURL[project] = url.standardizedFileURL
        var left = (state.left[project] ?? []).filter { $0 != new }
        if old != new, !left.contains(old) { left.append(old) }
        state.left[project] = left
        save()
    }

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
            do { _ = try ready(p); state.problems[p] = nil } catch { state.problems[p] = VaultProblem(error) }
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
                state.problems[e.project] = r.warnings.first.map(VaultProblem.text)
            } catch {
                state.journal.failed(e.id, now: now, jitter: jitter)
                state.problems[e.project] = VaultProblem(error)
                troubled.append(e.project)
            }
        }
        save()
        return troubled
    }

    /// The vault folder, created, imported and made a repo on first use.
    private func ready(_ project: String) throws -> URL {
        let v = folder(project), fm = FileManager.default
        let hasGit = fm.fileExists(atPath: v.appendingPathComponent(".git").path)
        if !hasGit {
            if fm.fileExists(atPath: vaultParking(v).path) {
                throw VaultRelocateError.message("An unfinished move left this vault in %@. Rename it back to %@, or finish the move in Settings.", [vaultParking(v).path, v.lastPathComponent])
            }
            if state.left[project]?.contains(v.standardizedFileURL.path) == true {
                throw VaultRelocateError.message("This vault moved away from %@; Cherry Flow does not start a new one there. Pick its folder in Settings.", [v.path])
            }
            if !fm.fileExists(atPath: v.path), v.standardizedFileURL.path != defaultFolder(project).standardizedFileURL.path {
                throw VaultRelocateError.message("The vault folder %@ is missing. Pick it again in Settings.", [v.path])
            }
            let there = ((try? fm.contentsOfDirectory(atPath: v.path)) ?? []).filter { ![".DS_Store", ".localized"].contains($0) }
            if !there.isEmpty && !isInICloud(v, home: home) {
                throw VaultRelocateError.message("%@ holds files but is not a git repo, so Cherry Flow does not make it a vault by itself.", [v.path])
            }
        }
        if let marker = vaultMarker(v), marker != project {
            throw VaultRelocateError.message("%@ is the vault of %@, not of %@.", [v.path, marker, project])
        }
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
        let marked = vaultMarker(v) == nil
        if marked { try Data((project + "\n").utf8).write(to: v.appendingPathComponent(vaultMarkerName), options: .atomic) }
        if fresh { try git.commit(message: "\(project): vault created") }
        else if marked { try git.commit(message: "\(project): vault marker", paths: [vaultMarkerName]) }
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
            case .conflict: state.conflicts.insert(project); state.problems[project] = .conflict
            case .notPrivate(let v): state.problems[project] = .notPrivate(repo: repo, visibility: v.lowercased())
            case .offline: break
            case .noRemote: state.repos[project] = nil
            case .failed(let why): state.problems[project] = .pushFailed(why)
            }
        }
        save()
        return out
    }

    /// `gh repo create <owner>/<project>-vault --private`. Nil when it worked; else gh's own words. Asked once per project.
    public func createRepo(project: String, owner: String) -> String? {
        if moving.contains(project) { return coreText("This vault is being moved. Try again when the move is done.", table: "Settings") }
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
                               conflict: state.conflicts.contains(p), problem: state.problems[p]?.text, lastPush: state.lastPush[p])
        }
    }

    /// What is wrong with `url` as the project's vault folder for `mode`. Empty: fine.
    public func checkFolder(_ project: String, url: URL, mode: VaultRelocation) -> [VaultFolderProblem] {
        let current = folder(project)
        let others = Set(state.repos.keys).union(folders.keys).union(state.chosen.keys).union(state.watch.doneByProject.keys)
            .union(state.journal.pending.map(\.event.project))
            .subtracting([project]).map(folder)
        // Folders in the vault root may belong to projects the sync does not know yet: they are taken too.
        let inRoot = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") && !$0.hasSuffix(".json") }
            .map { root.appendingPathComponent($0, isDirectory: true) }.filter { $0.standardizedFileURL.path != current.standardizedFileURL.path }
        let busy = relocating.filter { $0.key != project }.map(\.value)
        return vaultFolderProblems(url, current: current, mode: mode, repo: state.repos[project], remote: vaultOrigin(current, runner: runner),
                                   taken: others + inRoot + busy, project: project, defaultFolder: defaultFolder(project), runner: runner, home: home)
    }

    /// Step 9: moves the project's vault to `url`, or adopts `url` as its vault. Pauses the project's sync and refuses while it
    /// is busy; does the file work off the actor so other vaults go on; calls `persist` with the new folder (the app saves it);
    /// switches the sync to it; only then deletes the old folder (a move across disks). Returns notes for Sergio; throws
    /// `VaultRelocateError` with everything as it was.
    public func relocate(_ project: String, to url: URL, mode: VaultRelocation, obsidianRunning: Bool, sameVolume: Bool? = nil,
                         progress: @escaping @Sendable (String) -> Void = { _ in },
                         persist: @escaping @Sendable (URL) async throws -> Void = { _ in }) async throws -> [String] {
        guard !moving.contains(project) else { throw VaultRelocateError.busy([coreText("This vault is already being moved.", table: "Settings")]) }
        let url = url.standardizedFileURL, old = folder(project)
        let problems = checkFolder(project, url: url, mode: mode)
        guard problems.isEmpty else { throw VaultRelocateError.refused(problems) }
        pause(project); relocating[project] = url
        defer { resume(project); relocating[project] = nil }
        let blockers = vaultMoveBlockers(vault: old, obsidianRunning: obsidianRunning, pushing: isPushing(project))
        guard blockers.isEmpty else { throw VaultRelocateError.busy(blockers) }
        let remote = vaultOrigin(old, runner: runner)
        let relocator = VaultRelocator(runner: runner, sameVolume: sameVolume)
        var notes: [String] = []

        if mode == .move {
            let plan = try await detachedKeepingText { try relocator.place(from: old, to: url, progress: progress) }
            do { try await persist(url) } catch {
                if let plan, !usedByOther(url, project) { do { try relocator.undo(plan) } catch { throw VaultRelocateError.failed(coreText("The new folder could not be saved (%@), and the vault could not be put back: it is in %@.", table: "Settings", "\(error)", url.path)) } }
                throw VaultRelocateError.failed(coreText("The new folder could not be saved, so the vault stays in %@. %@", table: "Settings", old.path, "\(error)"))
            }
            switchFolder(project, to: url)
            if let plan {
                progress(coreText("Removing the old folder…", table: "Settings"))
                notes += (try? await detachedKeepingText { relocator.finish(plan) }) ?? []
            }
        } else {
            notes += try adoptChecks(project, old: old, remote: remote, progress: progress)
            let from = !remote.isEmpty ? remote : state.repos[project].map { "https://github.com/\($0).git" }
            let existed = FileManager.default.fileExists(atPath: url.path)
            let made = try await detachedKeepingText { try relocator.adopt(url, remote: from, progress: progress) }
            do { try await persist(url) } catch {
                if !usedByOther(url, project) { relocator.undoAdopt(url, made: made, existed: existed) }
                throw VaultRelocateError.failed(coreText("The new folder could not be saved, so the vault stays in %@. %@", table: "Settings", old.path, "\(error)"))
            }
            switchFolder(project, to: url)
        }
        state.conflicts.remove(project); state.problems[project] = nil; state.lastPush[project] = nil
        if mode == .adopt {
            do { _ = try ready(project) } catch { state.problems[project] = VaultProblem(error) }
        }
        save()
        return notes
    }

    /// True when another project's vault is (or is being put) in `url`: cleanup never removes it.
    private func usedByOther(_ url: URL, _ project: String) -> Bool {
        let p = url.standardizedFileURL.path
        let projects = Set(state.repos.keys).union(folders.keys).union(state.chosen.keys).subtracting([project])
        return projects.contains { folder($0).standardizedFileURL.path == p } || relocating.contains { $0.key != project && $0.value.path == p }
    }

    /// Before an adoption: the old vault's own edits are committed and pushed, so nothing stays behind only in it. Refuses
    /// when that push fails; a vault with no repo is left as it is, with a note.
    private func adoptChecks(_ project: String, old: URL, remote: String, progress: @Sendable (String) -> Void) throws -> [String] {
        guard FileManager.default.fileExists(atPath: old.appendingPathComponent(".git").path) else { return [] }
        guard !remote.isEmpty, let repo = state.repos[project] ?? githubRepo(fromRemote: remote) else {
            return [coreText("The old vault in %@ stays as it is; its notes are not in the new folder.", table: "Settings", old.path)]
        }
        progress(coreText("Pushing the old vault first…", table: "Settings"))
        pushingNow.insert(project)
        let r = VaultGit(vault: old, runner: runner, home: home).push(repo: repo)
        pushingNow.remove(project)
        switch r {
        case .pushed, .nothingToPush: return []
        default:
            let why: String
            switch r {
            case .offline: why = coreText("GitHub could not be reached", table: "Settings")
            case .conflict: why = coreText("it conflicts with GitHub", table: "Settings")
            case .notPrivate(let v): why = coreText("%@ is %@, not private", table: "Settings", repo, visibilityWord(v))
            case .failed(let s): why = s
            default: why = coreText("it has no remote", table: "Settings")
            }
            throw VaultRelocateError.busy([coreText("The old vault's latest notes are not on GitHub yet (%@), so adopting now would leave them only in %@. Try again once its push works, or move the vault instead.", table: "Settings", why, old.path)])
        }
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
