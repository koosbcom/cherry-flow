import Foundation

// Step 9, part 2: which model runs which role, and when. A pick per role (alias + effort), a fallback order per role driven by
// quota left, and per-project / per-repo overrides (decisions 4). No card risk or size, and no rules language.

/// Aliases per provider. Only Claude's have them; any other model name is already an id.
let modelAliases: [String: [String: String]] = [
    "claudeAgent": ["opus": "claude-opus-5-5", "sonnet": "claude-sonnet-5-5", "haiku": "claude-haiku-5-5", "fable": "claude-fable-5-2"],
]

/// Alias → full id for the provider ("opus" → "claude-opus-5-5"). An id that is not an alias comes back unchanged.
public func resolveModelID(_ pick: ModelPick) -> String { modelAliases[pick.provider]?[pick.model] ?? pick.model }

/// The pick for a role, most specific first: repo override (dispatcher roles), else project override, else global, else nil.
/// Nil for a dispatcher role means config.json keeps its own.
public func modelPick(_ role: ModelRole, settings: AppSettings, project: ProjectStep9?, repo: String?) -> ModelPick? {
    if role.isDispatcher, let repo, let p = settings.repos[repo]?.models[role.rawValue] { return p }
    if let p = project?.models?[role.rawValue] { return p }
    return settings.models[role]
}

/// The pick, then its fallbacks in order, each once. Empty when the role has no pick.
public func modelChain(_ role: ModelRole, settings: AppSettings, project: ProjectStep9?, repo: String?) -> [ModelPick] {
    guard let first = modelPick(role, settings: settings, project: project, repo: repo) else { return [] }
    var chain = [first]
    for p in settings.models.fallback[role.rawValue] ?? [] where !chain.contains(p) { chain.append(p) }
    return chain
}

/// The t3ctl arguments that choose the model for a role: `--provider p --model id [--effort e]`.
public func modelArguments(_ pick: ModelPick, effort: Bool = true) -> [String] {
    ["--provider", pick.provider, "--model", resolveModelID(pick)] + (effort ? (pick.effort.map { ["--effort", $0.rawValue] } ?? []) : [])
}

extension FeatureRole {
    /// The Settings role that picks this helper's model.
    public var modelRole: ModelRole {
        switch self {
        case .interviewer: .interviewer
        case .researcher: .researcher
        case .planner: .planner
        case .refuter: .refuter
        }
    }
}

/// Arguments for the helper that drafts a new task. Without a pick, Sonnet as before. Nil if the dispatcher has no T3 project for this repo.
public func taskStart(_ setup: HelperSetup, repo: String, promptFile: String, pick: ModelPick? = nil) -> [String]? {
    setup.repos[repo].map { [setup.t3ctl, "new", "--project", $0.project, "--title", "Cherry Flow new task"]
        + (pick.map { modelArguments($0) } ?? ["--provider", "claudeAgent", "--model", "claude-sonnet-5-5"]) + ["--prompt-file", promptFile] }
}

// MARK: - Problems

/// Problems with a settings change, in plain words. Any problem refuses the save.
/// `known` is `t3ctl models` by provider; nil when it could not be read, and then models and providers are not checked.
public func modelSettingsProblems(_ settings: AppSettings, projects: [String: ProjectStep9], known: [String: [String]]?) -> [String] {
    var problems: [String] = []
    func add(_ p: String) { if !problems.contains(p) { problems.append(p) } }
    let roleOrder = Dictionary(uniqueKeysWithValues: ModelRole.allCases.enumerated().map { ($1.rawValue, $0) })
    func sortedRoles<V>(_ d: [String: V]) -> [(String, V)] { d.sorted { (roleOrder[$0.key] ?? 99, $0.key) < (roleOrder[$1.key] ?? 99, $1.key) } }

    for (role, list) in sortedRoles(settings.models.fallback) where list.count > 3 {
        add("The fallback order for the \(role) lists \(list.count) models; at most 3 are allowed.")
    }

    if let known {
        var picks: [(String, ModelPick)] = []
        for (role, p) in sortedRoles(settings.models.picks) { picks.append(("the \(role)", p)) }
        for (role, list) in sortedRoles(settings.models.fallback) { for p in list { picks.append(("the \(role)'s fallback", p)) } }
        for (repo, r) in settings.repos.sorted(by: { $0.key < $1.key }) { for (role, p) in sortedRoles(r.models) { picks.append(("the \(role) of \(repo)", p)) } }
        for (name, s) in projects.sorted(by: { $0.key < $1.key }) { for (role, p) in sortedRoles(s.models ?? [:]) { picks.append(("the \(role) of \(name)", p)) } }
        for (place, p) in picks {
            guard let ids = known[p.provider] else { add("T3 has no provider \"\(p.provider)\" (chosen for \(place))."); continue }
            if !ids.contains(resolveModelID(p)) && !ids.contains(p.model) { add("\(p.provider) has no model \"\(resolveModelID(p))\" (chosen for \(place)).") }
        }
    }

    let q = settings.quota
    if !(0...1).contains(q.down) || !(0...1).contains(q.up) {
        add("The quota band must lie between 0 % and 100 %.")
    } else if q.down >= q.up {
        add("The quota band must switch down below a smaller share than the one it comes back above (now \(Int((q.down * 100).rounded())) % and \(Int((q.up * 100).rounded())) %).")
    }
    if q.coolDownMinutes < 0 { add("The cool-down between switches cannot be negative.") }

    // The dispatcher never lets an author review their own code, so a verifier on the builder's provider is refused up front.
    func reviewer(_ scope: String, builder: ModelPick?, verifier: ModelPick?) {
        guard let b = builder, let v = verifier, b.provider == v.provider else { return }
        add("In \(scope) the verifier runs on \(v.provider), the builder's provider. An author never reviews their own code: pick another provider for one of them.")
    }
    reviewer("the global models", builder: settings.models[.builder], verifier: settings.models[.verifier])
    for repo in settings.repos.keys.sorted() {
        reviewer(repo, builder: modelPick(.builder, settings: settings, project: nil, repo: repo), verifier: modelPick(.verifier, settings: settings, project: nil, repo: repo))
    }
    for (name, s) in projects.sorted(by: { $0.key < $1.key }) {
        reviewer("the project \(name)", builder: modelPick(.builder, settings: settings, project: s, repo: nil), verifier: modelPick(.verifier, settings: settings, project: s, repo: nil))
    }
    return problems
}

// MARK: - The overrides file

func resolved(_ p: ModelPick) -> ResolvedPick { ResolvedPick(provider: p.provider, model: resolveModelID(p), effort: p.effort?.rawValue) }

private let dispatcherRoles = ModelRole.allCases.filter(\.isDispatcher)

/// The overrides file from Cherry Flow's settings. `businessOf` maps a project name to its dispatcher business (or nil).
/// Projects with no business are left out, and so is every empty entry, so the file stays small and stable.
public func dispatcherOverrides(settings: AppSettings, projects: [String: ProjectStep9], vaultFolders: [String: String], businessOf: (String) -> String?) -> DispatcherOverrides {
    var o = DispatcherOverrides()
    for name in Set(projects.keys).union(vaultFolders.keys).sorted() {
        guard let business = businessOf(name) else { continue }
        let s = projects[name]
        if let wip = s?.wip { o.wip[business] = wip }
        // Per project, default on (Sergio). A project that says so wins over another project's default for the same business.
        if let g = s?.graphify { o.graphify[business] = g } else if o.graphify[business] == nil { o.graphify[business] = true }
        if let folder = vaultFolders[name] { o.vaults[business] = folder }
        for role in dispatcherRoles { if let p = s?.models?[role.rawValue] { o.businessModels[business, default: [:]][role.rawValue] = resolved(p) } }
    }
    for (repo, r) in settings.repos {
        var ro = RepoOverride()
        ro.requireCi = r.requireCi; ro.converge = r.converge; ro.maxReverifies = r.maxReverifies; ro.maxRulings = r.maxRulings
        ro.builder = r.models[ModelRole.builder.rawValue].map(resolved)
        ro.verifier = r.models[ModelRole.verifier.rawValue].map(resolved)
        ro.decider = r.models[ModelRole.decider.rawValue].map(resolved)
        if ro != RepoOverride() { o.repos[repo] = ro }
    }
    var global: [String: ResolvedPick] = [:]
    for role in dispatcherRoles {
        if let p = settings.models[role] { global[role.rawValue] = resolved(p) }
        if let list = settings.models.fallback[role.rawValue], !list.isEmpty { o.fallback[role.rawValue] = list.map(resolved) }
    }
    o.models = global.isEmpty ? nil : global
    o.fallbackWaitMinutes = settings.quota.coolDownMinutes
    return o
}

// MARK: - Quota

/// Which pick of a role's chain the app's own helpers use now. Switches down when the provider in use falls below the band's
/// `down`, comes back to an earlier pick only above `up` and only after the cool-down since the last switch, so it never
/// ping-pongs. A provider marked depleted (a start failed on its usage limit) is left at once, cool-down or not, and is
/// tried again once its time is over. Missing quota data keeps the current pick. Kept in memory by the app.
public struct QuotaRouter: Equatable, Sendable {
    public var current: [ModelRole: ModelPick] = [:]
    public var switchedAt: [ModelRole: Date] = [:]
    /// Provider → until when it cannot run. Kept after it ends, until the router comes back to it.
    public var depletedUntil: [String: Date] = [:]
    public init() {}

    public mutating func markDepleted(_ provider: String, until: Date) {
        depletedUntil[provider] = max(depletedUntil[provider] ?? .distantPast, until)
    }

    public func depleted(_ provider: String, now: Date) -> Bool { (depletedUntil[provider] ?? .distantPast) > now }

    /// The pick to use. `chain` is the role's pick then its fallbacks; `left` is quota left per provider (0…1), where known.
    public mutating func route(_ role: ModelRole, chain: [ModelPick], left: [String: Double] = [:], band: QuotaBand, now: Date) -> ModelPick? {
        guard !chain.isEmpty else { current[role] = nil; return nil }
        var at = 0
        if let c = current[role], let i = chain.firstIndex(of: c) { at = i } else { switchedAt[role] = nil } // new or changed settings
        let cooled = switchedAt[role].map { now.timeIntervalSince($0) >= Double(band.coolDownMinutes) * 60 } ?? true
        func down(_ p: ModelPick) -> Bool { depleted(p.provider, now: now) }
        func healthy(_ p: ModelPick) -> Bool { !down(p) && (left[p.provider].map { $0 >= band.up } ?? true) }
        func recovered(_ p: ModelPick) -> Bool {
            guard !down(p) else { return false }
            if let l = left[p.provider] { return l > band.up }
            return depletedUntil[p.provider] != nil // its depletion is over
        }
        var next = at
        if down(chain[at]) {
            next = chain.indices.first { $0 != at && healthy(chain[$0]) } ?? chain.indices.first { $0 != at && !down(chain[$0]) } ?? at
        } else if cooled {
            if let back = chain.indices.first(where: { $0 < at && recovered(chain[$0]) }) {
                next = back
            } else if let l = left[chain[at].provider], l < band.down {
                next = chain.indices.first { $0 != at && healthy(chain[$0]) } ?? at
            }
        }
        if next != at {
            switchedAt[role] = now
            if !down(chain[next]) { depletedUntil[chain[next].provider] = nil }
        }
        current[role] = chain[next]
        return chain[next]
    }
}

/// True when a failed start says the provider's usage limit or quota is spent (or it is rate limited).
public func isQuotaProblem(_ message: String) -> Bool {
    let m = message.lowercased()
    let words = ["usage limit", "quota", "rate limit", "rate_limit", "ratelimit", "too many requests", "resource_exhausted", "resource exhausted",
                 "credit balance", "out of credits", "limit reached", "limit exceeded"]
    return words.contains { m.contains($0) } || m.contains(/\b429\b/)
}

// MARK: - t3ctl models

/// `t3ctl models` by provider, read defensively since its format is not documented: a JSON array of {provider, model|id|slug},
/// an object holding such an array (`models`, `items`, `data`), an object of provider → [id or {model|id|slug}], `providers`
/// with nested `models`, JSON lines, or text lines with `provider` and `model` (or `id`) tokens (`provider=x`, `provider: x`,
/// `provider x`). Nil when nothing could be read.
public func parseModelList(_ output: String) -> [String: [String]]? {
    var found: [String: Set<String>] = [:]
    func add(_ provider: String?, _ model: String?) {
        guard let p = provider?.trimmingCharacters(in: .whitespaces), let m = model?.trimmingCharacters(in: .whitespaces), !p.isEmpty, !m.isEmpty else { return }
        found[p, default: []].insert(m)
    }
    func id(_ d: [String: Any]) -> String? { ["model", "id", "slug"].lazy.compactMap { d[$0] as? String }.first }
    func entry(_ o: Any, provider: String?) {
        if let s = o as? String { add(provider, s) }
        else if let d = o as? [String: Any] { add((d["provider"] as? String) ?? provider, id(d)) }
    }
    func object(_ d: [String: Any]) {
        if let providers = d["providers"] as? [[String: Any]] {
            for p in providers {
                let name = ["provider", "id", "name"].lazy.compactMap { p[$0] as? String }.first
                for m in p["models"] as? [Any] ?? [] { entry(m, provider: name) }
            }
        }
        for key in ["models", "items", "data"] { for e in d[key] as? [Any] ?? [] { entry(e, provider: nil) } }
        if d["provider"] != nil { entry(d, provider: nil) }
        guard found.isEmpty else { return }
        for (k, v) in d where !["models", "items", "data", "providers"].contains(k) { for e in v as? [Any] ?? [] { entry(e, provider: k) } }
    }
    let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
    if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
        if let a = json as? [Any] { for e in a { entry(e, provider: nil) } } else if let d = json as? [String: Any] { object(d) }
    } else {
        for line in text.split(whereSeparator: \.isNewline) {
            if line.first == "{", let d = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { object(d); continue }
            let tokens = line.split { $0 == " " || $0 == "\t" || $0 == "," }.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
            func value(_ keys: [String]) -> String? {
                for (i, t) in tokens.enumerated() {
                    for k in keys {
                        for sep in ["=", ":"] where t.lowercased().hasPrefix(k + sep) {
                            let v = String(t.dropFirst(k.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                            if !v.isEmpty { return v }
                            if i + 1 < tokens.count { return tokens[i + 1] }
                        }
                        if t.lowercased() == k, i + 1 < tokens.count { return tokens[i + 1] }
                    }
                }
                return nil
            }
            add(value(["provider"]), value(["model", "id"]))
        }
    }
    return found.isEmpty ? nil : found.mapValues { $0.sorted() }
}
