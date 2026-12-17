import Foundation

// CF-377: Settings and Add project… write dispatcher.json itself (no separate overrides file any more). Every write goes
// through the checks the agent runs on reload, then lands with a temporary file and a rename, so a bad file never leaves here.

public enum DispatcherConfigWriteError: Error, Equatable, CustomStringConvertible {
    /// The config failed the checks the agent runs on reload; nothing was written.
    case invalid(String)
    /// dispatcher.json exists but cannot be read; it is left as it is.
    case unreadable(String)
    case io(String)

    public var description: String {
        switch self {
        case .invalid(let why): "dispatcher.json not written: \(why)"
        case .unreadable(let why): "dispatcher.json could not be read, so it was left as it is: \(why)"
        case .io(let why): "dispatcher.json could not be written: \(why)"
        }
    }
}

/// Checks `config` as the agent will on reload, then writes it atomically: a temporary file beside it, then a rename.
public func writeDispatcherConfig(_ config: DispatcherConfig, to url: URL) throws {
    let data: Data
    do { data = try config.fileData() } catch { throw DispatcherConfigWriteError.invalid("\(error)") }
    if case .failure(let e) = DispatcherConfig.load(data) { throw DispatcherConfigWriteError.invalid(e.reason) }
    let dir = url.deletingLastPathComponent()
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: tmp)
    } catch {
        try? FileManager.default.removeItem(at: tmp)
        throw DispatcherConfigWriteError.io("\(error)")
    }
    guard rename(tmp.path, url.path) == 0 else {
        let code = errno
        try? FileManager.default.removeItem(at: tmp)
        throw DispatcherConfigWriteError.io(String(cString: strerror(code)))
    }
}

/// dispatcher.json as it is on disk: nil when there is no file, an error when there is one that does not pass the checks.
public func readDispatcherConfig(at url: URL) throws -> DispatcherConfig? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let data: Data
    do { data = try Data(contentsOf: url) } catch { throw DispatcherConfigWriteError.unreadable("\(error)") }
    switch DispatcherConfig.load(data) {
    case .success(let c): return c
    case .failure(let e): throw DispatcherConfigWriteError.unreadable(e.reason)
    }
}

// MARK: - Add project…

/// What a business Add project… creates starts with.
public enum DispatcherDefaults {
    public static let wip = 2
    public static let slots = 3
    public static let slotMinutes = 45
}

/// The GitHub owner of "owner/name": the business its repo goes to.
public func repoOwner(_ repo: String) -> String { String(repo.split(separator: "/").first ?? Substring(repo)) }

/// The person cards wait on, for a new dispatcher.json: the Mac account's full name, else `git config user.name`.
public func defaultOwnerName(fullUserName: String, runner: CommandRunner, home: URL) -> String? {
    let full = fullUserName.trimmingCharacters(in: .whitespacesAndNewlines)
    if !full.isEmpty { return full }
    let r = runner.run(["git", "config", "--global", "user.name"], in: home)
    let git = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.status == 0 && !git.isEmpty ? git : nil
}

/// An added repo as dispatcher.json holds it.
public func dispatcherRepo(_ r: AddedRepo, business: String) -> DispatcherRepoConfig {
    var c = DispatcherRepoConfig(t3Project: r.t3Project, baseBranch: r.baseBranch, level: RiskLevel(rawValue: r.level) ?? .c, autoMerge: r.autoMerge,
                                 localPath: r.localPath,
                                 builder: DispatcherPick(provider: r.builder.provider, model: r.builder.model, effort: r.builder.effort),
                                 verifier: DispatcherPick(provider: r.verifier.provider, model: r.verifier.model, effort: r.verifier.effort),
                                 decider: r.decider.map { DispatcherPick(provider: $0.provider, model: $0.model, effort: $0.effort, authority: r.authority) },
                                 business: business)
    c.worktree = r.worktree; c.converge = r.converge; c.requireCi = r.requireCi
    c.repoRules = r.repoRules; c.verifierRules = r.verifierRules
    return c
}

/// `config` (nil: no dispatcher.json yet) with this repo in it. The repo goes to the business named after its GitHub owner,
/// made with the defaults when missing. A repo already there keeps its own settings; only where it lives is updated.
/// The first repo of a file that is new or `off` turns it `live`; `shadow` and `live` stay as they are.
public func addingRepo(_ repo: String, _ entry: AddedRepo, to config: DispatcherConfig?, owner: () -> String?) -> DispatcherConfig {
    var c = config ?? {
        var n = DispatcherConfig()
        n.owner = owner()
        n.slots = DispatcherDefaults.slots; n.slotMinutes = DispatcherDefaults.slotMinutes
        return n
    }()
    let first = c.repos.isEmpty
    let wanted = repoOwner(repo)
    let business = c.businesses.keys.first { $0.lowercased() == wanted.lowercased() } ?? wanted
    if c.businesses[business] == nil { c.businesses[business] = DispatcherBusinessConfig(titlePrefix: "", wip: DispatcherDefaults.wip) }
    let key = c.repos.keys.first { $0.lowercased() == repo.lowercased() } ?? repo
    if var old = c.repos[key] {
        old.t3Project = entry.t3Project; old.localPath = entry.localPath; old.baseBranch = entry.baseBranch; old.worktree = entry.worktree
        if old.business == nil { old.business = business }
        c.repos[key] = old
    } else {
        c.repos[key] = dispatcherRepo(entry, business: business)
    }
    if first && c.mode == .off { c.mode = .live }
    return c
}

// MARK: - Settings

/// `config` with what Settings chose on top. `mode` and everything Settings has no field for stay as they were. Per repo, a
/// value Settings leaves unset keeps the file's; a model chosen for a repo is pinned there. Per business that Settings knows (it
/// has a project and a vault folder), graphify and model picks are Settings' own: one cleared there leaves the file too.
public func applyingSettings(_ o: DispatcherOverrides, to config: DispatcherConfig) -> DispatcherConfig {
    var c = config
    func key(_ b: String) -> String? { c.businesses.keys.first { $0.lowercased() == b.lowercased() } }
    for (b, w) in o.wip { if let k = key(b) { c.businesses[k]?.wip = w } }
    for (b, folder) in o.vaults {
        guard let k = key(b) else { continue } // a business the file does not have gets nothing
        c.vaults[k] = folder
        c.graphifyByBusiness[k] = o.graphify[b] == false ? false : nil
        c.businessModels[k] = o.businessModels[b].map { $0.mapValues(\.t3) }
    }
    for (role, pick) in o.models ?? [:] { c.models[role] = pick.t3 }
    if !o.fallback.isEmpty {
        var f = c.fallback ?? DispatcherFallbackConfig()
        if let l = o.fallback["builder"] { f.builder = l.map(\.t3) }
        if let l = o.fallback["verifier"] { f.verifier = l.map(\.t3) }
        if let l = o.fallback["decider"] { f.decider = l.map(\.t3) }
        c.fallback = f
    }
    for (repo, r) in o.repos {
        guard let k = c.repos.keys.first(where: { $0.lowercased() == repo.lowercased() }), var rc = c.repos[k] else { continue }
        if let v = r.requireCi { rc.requireCi = v }
        if let v = r.converge { rc.converge = v }
        if let v = r.maxReverifies { rc.maxReverifies = v }
        if let v = r.maxRulings { rc.maxRulings = v }
        var pinned = rc.pinned ?? []
        func pin(_ role: String, _ p: ResolvedPick?, _ set: (DispatcherPick) -> Void, _ old: DispatcherPick?) {
            guard let p else { return }
            set(DispatcherPick(provider: p.provider, model: p.model, effort: p.effort, authority: old?.authority))
            if !pinned.contains(role) { pinned.append(role) }
        }
        pin("builder", r.builder, { rc.builder = $0 }, rc.builder)
        pin("verifier", r.verifier, { rc.verifier = $0 }, rc.verifier)
        pin("decider", r.decider, { rc.decider = $0 }, rc.decider)
        rc.pinned = pinned.isEmpty ? nil : pinned
        c.repos[k] = rc
    }
    return c
}

extension ResolvedPick { var t3: T3Pick { T3Pick(provider: provider, model: model, effort: effort) } }

// MARK: - What Settings and Add project… read

public extension DispatcherConfig {
    /// The businesses, lowercased, as `dispatcherBusiness(project:businesses:)` matches them.
    var businessNames: Set<String> { Set(businesses.keys.map { $0.lowercased() }) }
    /// The T3 projects and folders its repos use, which no added repo may reuse.
    var taken: Set<String> { Set(repos.values.flatMap { [$0.t3Project, $0.localPath].compactMap { $0 } }) }
    /// Each repo's own builder, verifier and decider.
    var repoPicks: [String: [String: ModelPick]] {
        func pick(_ p: DispatcherPick?) -> ModelPick? { p.map { ModelPick(provider: $0.provider, model: $0.model, effort: $0.effort.flatMap(Effort.init(rawValue:))) } }
        return repos.mapValues { r in
            var roles: [String: ModelPick] = [:]
            roles["builder"] = pick(r.builder); roles["verifier"] = pick(r.verifier); roles["decider"] = pick(r.decider)
            return roles
        }
    }
    /// The prompt values this file gives for one repo: the owner, its business, the repo, its base branch and folder.
    func promptVars(repo: String) -> [String: String] {
        var v: [String: String] = ["repo": repo]
        if let owner { v["owner"] = owner }
        if let rc = repos[repo] {
            if let b = rc.business { v["business"] = b }
            if let b = rc.baseBranch { v["base"] = b }
            if let p = rc.localPath { v["local_path"] = p }
        }
        return v
    }
}

/// Add project…'s dispatcher step: every repo of `added` goes into `<support>/dispatcher.json`, made when missing.
/// An unreadable file is left as it is and the step fails; nothing else is written.
@discardableResult
public func registerAddedRepos(_ added: AddedProject, support: URL, owner: () -> String?) throws -> DispatcherConfig {
    let url = support.appendingPathComponent("dispatcher.json")
    var config = try readDispatcherConfig(at: url)
    for (repo, r) in added.repos.sorted(by: { $0.key < $1.key }) { config = addingRepo(repo, r, to: config, owner: owner) }
    guard let config else { return DispatcherConfig() }
    try writeDispatcherConfig(config, to: url)
    return config
}
