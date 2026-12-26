import Foundation

// Step 9, part 2: which model runs which role, and when. A pick per role (alias + effort), a fallback order per role driven by
// quota left, and per-project / per-repo overrides (decisions 4). No card risk or size, and no rules language.

public let settingsModelProviders = ["claudeAgent", "codex", "antigravity"]

public func settingsModelSuggestions(_ provider: String, known: [String: [String]]?) -> [String] {
    let ids = known?[provider] ?? []
    let aliases = provider == "claudeAgent" ? ["opus", "sonnet", "haiku", "fable"] : []
    return aliases + ids.filter { !aliases.contains($0) }
}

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

/// Move forward through the configured chain after a provider hits its limit.
public func modelBackup(_ role: ModelRole, after provider: String?, settings: AppSettings, project: ProjectStep9?,
                        excluding depleted: Set<String> = []) -> ModelPick? {
    let chain = modelChain(role, settings: settings, project: project, repo: nil)
    let candidates = provider == nil ? chain.dropFirst() : chain.dropFirst((chain.firstIndex { $0.provider == provider } ?? -1) + 1)
    return candidates.first { $0.provider != provider && !depleted.contains($0.provider) }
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

/// A task that will change the repository uses its local checkout.
public func taskStart(cwd: URL, prompt: String, card: String? = nil, pick: ModelPick? = nil) -> AgentStartRequest {
    AgentStartRequest(role: .newTask, title: "Cherry Flow new task", cwd: cwd,
                      pick: pick ?? ModelPick(provider: "claudeAgent", model: "claude-sonnet-5-5"),
                      access: .full, prompt: prompt, card: card)
}

// MARK: - Problems

/// Problems with a settings change, in plain words. Any problem refuses the save.
/// `known` is `t3ctl models` by provider; nil when it could not be read. Only models set in Settings (not the defaults) on a
/// provider the list names are checked: a provider missing from it may just be signed out in T3.
/// `businessOf` (the dispatcher business of a project, when known) finds projects that feed one business and disagree.
/// `configPicks` is config.json's own picks: repo → role ("builder", "verifier", "decider") → pick, a role missing when config.json
/// has none (no decider). A role left on config.json counts as that pick in the reviewer check; when it is not empty, repos it
/// does not list are skipped, and a repo with no decider there cannot get one here.
public func modelSettingsProblems(_ settings: AppSettings, projects: [String: ProjectStep9], known: [String: [String]]?,
                                  businessOf: ((String) -> String?)? = nil, configPicks: [String: [String: ModelPick]] = [:],
                                  connectedProviders: [String]? = nil) -> [String] {
    let connected = Set(connectedProviders ?? settings.connectedProviders ?? [])
    let singleProvider = connected.count == 1
    var problems: [String] = []
    func add(_ p: String) { if !problems.contains(p) { problems.append(p) } }
    let roleOrder = Dictionary(uniqueKeysWithValues: ModelRole.allCases.enumerated().map { ($1.rawValue, $0) })
    func sortedRoles<V>(_ d: [String: V]) -> [(String, V)] { d.sorted { (roleOrder[$0.key] ?? 99, $0.key) < (roleOrder[$1.key] ?? 99, $1.key) } }
    let repos = settings.repos.sorted { $0.key < $1.key }.filter { configPicks.isEmpty || configPicks[$0.key] != nil }, named = projects.sorted { $0.key < $1.key }

    // Efforts the provider takes, on every pick set here (defaults included: they are valid).
    var everyPick: [(String, ModelPick)] = []
    for (role, p) in sortedRoles(settings.models.picks) { everyPick.append((coreText("the %@", table: "Settings", roleWord(role)), p)) }
    for (role, list) in sortedRoles(settings.models.fallback) { for p in list { everyPick.append((coreText("the %@'s fallback", table: "Settings", roleWord(role)), p)) } }
    for (repo, r) in repos { for (role, p) in sortedRoles(r.models) { everyPick.append((coreText("the %@ of %@", table: "Settings", roleWord(role), repo), p)) } }
    for (name, s) in named { for (role, p) in sortedRoles(s.models ?? [:]) { everyPick.append((coreText("the %@ of %@", table: "Settings", roleWord(role), name), p)) } }
    for (place, p) in everyPick {
        guard let e = p.effort, !efforts(for: p.provider).contains(e) else { continue }
        let allowed = efforts(for: p.provider)
        let takes = allowed.isEmpty ? coreText("no effort setting", table: "Settings")
            : coreText("only the efforts %@", table: "Settings", allowed.map(effortWord).joined(separator: ", "))
        add(coreText("%@ takes %@, not %@ (chosen for %@).", table: "Settings", p.provider, takes, effortWord(e), place))
    }

    // Fallbacks use distinct providers when there is a choice (a spent quota is per provider).
    for (role, list) in sortedRoles(settings.models.fallback) {
        if list.count > 3 { add(coreText("The fallback order for the %@ lists %lld models; at most 3 are allowed.", table: "Settings", roleWord(role), list.count)) }
        guard !singleProvider else { continue }
        var heads: [(String, ModelPick?)] = [("", settings.models.picks[role])]
        for (name, s) in named { if let p = s.models?[role] { heads.append((coreText(" in the project %@", table: "Settings", name), p)) } }
        if ModelRole(rawValue: role)?.isDispatcher == true { for (repo, r) in repos { if let p = r.models[role] { heads.append((coreText(" in %@", table: "Settings", repo), p)) } } }
        for (scope, head) in heads {
            var used = Set(head.map { [$0.provider] } ?? [])
            for p in list where !used.insert(p.provider).inserted {
                add(coreText("The fallback order for the %@%@ uses %@ twice. Quota runs out per provider, so each fallback must be on another provider.", table: "Settings", roleWord(role), scope, p.provider))
            }
        }
    }

    if let known {
        let defaults = RoleModels.defaults
        var picks: [(String, ModelPick)] = []
        for (role, p) in sortedRoles(settings.models.picks) where defaults.picks[role] != p { picks.append((coreText("the %@", table: "Settings", roleWord(role)), p)) }
        for (role, list) in sortedRoles(settings.models.fallback) { for p in list { picks.append((coreText("the %@'s fallback", table: "Settings", roleWord(role)), p)) } }
        for (repo, r) in repos { for (role, p) in sortedRoles(r.models) { picks.append((coreText("the %@ of %@", table: "Settings", roleWord(role), repo), p)) } }
        for (name, s) in named { for (role, p) in sortedRoles(s.models ?? [:]) { picks.append((coreText("the %@ of %@", table: "Settings", roleWord(role), name), p)) } }
        for (place, p) in picks {
            guard let ids = known[p.provider], p.model != "default" || !connected.contains(p.provider) else { continue }
            if !ids.contains(resolveModelID(p)) && !ids.contains(p.model) { add(coreText("%@ has no model \"%@\" (chosen for %@).", table: "Settings", p.provider, resolveModelID(p), place)) }
        }
    }

    let q = settings.quota
    if !(0...1).contains(q.down) || !(0...1).contains(q.up) {
        add(coreText("The quota band must lie between 0 %% and 100 %%.", table: "Settings"))
    } else if q.down >= q.up {
        add(coreText("The quota band must switch down below a smaller share than the one it comes back above (now %lld %% and %lld %%).", table: "Settings",
                     Int((q.down * 100).rounded()), Int((q.up * 100).rounded())))
    }
    if q.coolDownMinutes < 0 { add(coreText("The cool-down between switches cannot be negative.", table: "Settings")) }

    // When more than one provider is available, the verifier needs a different provider from the builder:
    // globally, and for every repo with every project (a repo's pick wins over a project's, role by role).
    // A role left on config.json is config.json's pick for that repo; with config.json known, every scope is checked on each of its repos.
    let repoScopes: [String?] = configPicks.isEmpty ? [nil] + repos.map { Optional($0.key) } : configPicks.keys.sorted().map { Optional($0) }
    let projectScopes: [(String, ProjectStep9)?] = [nil] + named.map { Optional(($0.key, $0.value)) }
    for repo in repoScopes where !singleProvider {
        for project in projectScopes {
            func pick(_ role: ModelRole) -> ModelPick? {
                modelPick(role, settings: settings, project: project?.1, repo: repo) ?? repo.flatMap { configPicks[$0]?[role.rawValue] }
            }
            let b = pick(.builder), v = pick(.verifier)
            guard let b, let v, b.provider == v.provider else { continue }
            // Only a clash Settings makes: when both come from config.json, saving here changes nothing about it.
            let fromSettings = [ModelRole.builder, .verifier].contains { modelPick($0, settings: settings, project: project?.1, repo: repo) != nil }
            guard fromSettings else { continue }
            let scope = switch (repo, project?.0) {
            case (nil, nil): coreText("the global models", table: "Settings")
            case (let r?, nil): r
            case (nil, let n?): coreText("the project %@", table: "Settings", n)
            case (let r?, let n?): coreText("%@ for the project %@", table: "Settings", r, n)
            }
            add(coreText("In %@ the verifier runs on %@, the builder's provider. An author never reviews their own code: pick another provider for one of them.", table: "Settings", scope, v.provider))
        }
    }

    // A decider only for a repo whose config.json has one.
    for (repo, r) in repos where r.models[ModelRole.decider.rawValue] != nil {
        if let own = configPicks[repo], own[ModelRole.decider.rawValue] == nil {
            add(coreText("%@ has no decider in the dispatcher's config.json, so it cannot get a decider model here.", table: "Settings", repo))
        }
    }

    // Two projects that feed one dispatcher business must agree on what goes to it.
    if let businessOf {
        var byBusiness: [String: [(String, ProjectStep9)]] = [:]
        for (name, s) in named { if let b = businessOf(name) { byBusiness[b, default: []].append((name, s)) } }
        for (business, list) in byBusiness.sorted(by: { $0.key < $1.key }) where list.count > 1 {
            for i in list.indices { for j in list.indices where j > i {
                let (a, x) = list[i], (c, y) = list[j]
                func disagree(_ what: String) { add(coreText("%@ and %@ both feed the %@ dispatcher business and disagree on %@. Set it in one of them only, or the same in both.", table: "Settings", a, c, business, what)) }
                if let w1 = x.wip, let w2 = y.wip, w1 != w2 { disagree(coreText("the WIP", table: "Settings")) }
                if let g1 = x.graphify, let g2 = y.graphify, g1 != g2 { disagree(coreText("graphify", table: "Settings")) }
                if let v1 = x.vaultPath, let v2 = y.vaultPath, v1 != v2 { disagree(coreText("the vault folder", table: "Settings")) }
                for role in dispatcherRoles {
                    if let p1 = x.models?[role.rawValue], let p2 = y.models?[role.rawValue], p1 != p2 { disagree(coreText("the %@", table: "Settings", roleWord(role.rawValue))) }
                }
            } }
        }
    }
    return problems
}

/// A role's name inside a models problem: its raw value in English ("planner", "newTask"), as before; translated through the
/// Settings table. A name Cherry Flow does not know stays as it is.
func roleWord(_ raw: String) -> String {
    switch raw {
    case "interviewer": coreText("interviewer", table: "Settings")
    case "researcher": coreText("researcher", table: "Settings")
    case "planner": coreText("planner", table: "Settings")
    case "refuter": coreText("refuter", table: "Settings")
    case "question": coreText("question", table: "Settings")
    case "brief": coreText("brief", table: "Settings")
    case "digest": coreText("digest", table: "Settings")
    case "newTask": coreText("newTask", table: "Settings")
    case "builder": coreText("builder", table: "Settings")
    case "verifier": coreText("verifier", table: "Settings")
    case "decider": coreText("decider", table: "Settings")
    default: raw
    }
}

/// An effort inside a models problem: its raw value in English ("xhigh"), as before; translated through the Settings table.
func effortWord(_ e: Effort) -> String {
    switch e {
    case .low: coreText("low", table: "Settings")
    case .medium: coreText("medium", table: "Settings")
    case .high: coreText("high", table: "Settings")
    case .xhigh: coreText("xhigh", table: "Settings")
    }
}

/// The efforts a provider takes. Empty: none (leave the effort out).
public func efforts(for provider: String) -> [Effort] {
    switch provider {
    case "claudeAgent": [.low, .medium, .high, .xhigh]
    case "codex": [.low, .medium, .high]
    default: []
    }
}

// MARK: - The overrides file

func resolved(_ p: ModelPick) -> ResolvedPick { ResolvedPick(provider: p.provider, model: resolveModelID(p), effort: p.effort?.rawValue) }

private let dispatcherRoles = ModelRole.allCases.filter(\.isDispatcher)

/// The overrides file from Cherry Flow's settings. `businessOf` maps a project name to its dispatcher business (or nil).
/// Projects with no business are left out, and so is every empty entry, so the file stays small and stable.
/// Step 10: `configBusinesses` and `configRepos` are what config.json already has; `added` holds the businesses and repos of
/// projects still building that config.json does not have, and a project with no config.json business uses its added one.
/// `locks` (auto-merge-locks.json): a repo the owner locked never gets `autoMerge`, whatever Settings holds.
public func dispatcherOverrides(settings: AppSettings, projects: [String: ProjectStep9], vaultFolders: [String: String],
                                configBusinesses: Set<String> = [], configRepos: Set<String> = [], configTaken: Set<String> = [],
                                locks: AutoMergeLocks = [:],
                                businessOf: (String) -> String?) -> DispatcherOverrides {
    var o = DispatcherOverrides()
    o.reviewerFixes = settings.reviewerFixes
    var vaultRank: [String: Int] = [:]
    o.added = addedSection(projects: projects, configBusinesses: configBusinesses, configRepos: configRepos, configTaken: configTaken)
    for name in Set(projects.keys).union(vaultFolders.keys).sorted() {
        // A business the kit takes from this project's `added` (not a dropped one).
        let added = projects[name]?.added.flatMap { $0.building ? addedBusinessName($0.business) : nil }.flatMap { o.added?.businesses[$0] != nil ? $0 : nil }
        guard let business = businessOf(name) ?? added else { continue }
        let s = projects[name]
        // Two projects of one business: the one that sets a value gives it (Settings refuses two that disagree).
        // An added business: a value saved before Settings kept the kit's range goes as the nearest one it takes, not one it ignores.
        if let wip = s?.wip, o.wip[business] == nil {
            let isAdded = o.added?.businesses[business] != nil
            o.wip[business] = isAdded ? min(max(wip, addedWipRange.lowerBound), addedWipRange.upperBound) : wip
        }
        // Per project, default on (Sergio): only off is written, and off in any project of the business wins.
        if s?.graphify == false { o.graphify[business] = false }
        // The folder chosen in Settings, else the project named like the business, else the first by name.
        if let folder = vaultFolders[name] {
            let rank = s?.vaultPath != nil ? 2 : name.lowercased() == business.lowercased() ? 1 : 0
            if o.vaults[business] == nil || rank > (vaultRank[business] ?? 0) { o.vaults[business] = folder; vaultRank[business] = rank }
        }
        for role in dispatcherRoles {
            if let p = s?.models?[role.rawValue], o.businessModels[business]?[role.rawValue] == nil { o.businessModels[business, default: [:]][role.rawValue] = resolved(p) }
        }
    }
    for (repo, r) in settings.repos {
        var ro = RepoOverride()
        ro.requireCi = r.requireCi; ro.converge = r.converge; ro.maxReverifies = r.maxReverifies; ro.maxRulings = r.maxRulings
        ro.builder = r.models[ModelRole.builder.rawValue].map(resolved)
        ro.verifier = r.models[ModelRole.verifier.rawValue].map(resolved)
        ro.decider = r.models[ModelRole.decider.rawValue].map(resolved)
        ro.riskComment = r.riskComment; ro.mergeReaches = r.mergeReaches; ro.riskLanguage = r.riskLanguage; ro.autoMergeResumedAt = r.autoMergeResumedAt
        ro.autoMerge = autoMergeLock(repo: repo, locks: locks) == nil ? r.autoMerge : nil
        if ro != RepoOverride() { o.repos[repo] = ro }
    }
    var global: [String: ResolvedPick] = [:]
    let globalRoles = settings.connectedProviders?.isEmpty == false ? ModelRole.allCases : dispatcherRoles
    for role in globalRoles {
        if let p = settings.models[role] { global[role.rawValue] = resolved(p) }
        if let list = settings.models.fallback[role.rawValue], !list.isEmpty { o.fallback[role.rawValue] = list.map(resolved) }
    }
    o.models = global.isEmpty ? nil : global
    o.connectedProviders = settings.connectedProviders
    // `fallbackWaitMinutes` stays nil: the dispatcher's wait means something else than the app's cool-down.
    return o
}

// MARK: - Quota

/// Which pick of a role's chain the app's own helpers use now. Switches down when the provider in use falls below the band's
/// `down`, comes back to an earlier pick only above `up` and only after the cool-down since the last switch, so it never
/// ping-pongs. A provider marked depleted (a start failed on its usage limit) is left at once, cool-down or not; a chain that
/// left a provider for that reason comes back to it once the depletion is over. Missing quota data keeps the current pick.
/// State is kept per role and chain (a project's override is another chain), in memory in the app.
public struct QuotaRouter: Equatable, Sendable {
    public struct Key: Hashable, Sendable {
        public var role: ModelRole
        public var chain: [ModelPick]
    }
    public struct Lane: Equatable, Sendable {
        public var current: ModelPick
        public var switchedAt: Date?
        /// Providers this chain left because they were depleted: it comes back to them when that is over, with no quota data.
        public var leftDepleted: Set<String> = []
    }
    public var lanes: [Key: Lane] = [:]
    /// Provider → until when it cannot run. Only ever compared with now; never cleared, so every role sees the same thing.
    public var depletedUntil: [String: Date] = [:]
    public init() {}

    public mutating func markDepleted(_ provider: String, until: Date) {
        depletedUntil[provider] = max(depletedUntil[provider] ?? .distantPast, until)
    }

    public func depleted(_ provider: String, now: Date) -> Bool { (depletedUntil[provider] ?? .distantPast) > now }

    /// The pick to use. `chain` is the role's pick then its fallbacks; `left` is quota left per provider (0…1), where known.
    public mutating func route(_ role: ModelRole, chain: [ModelPick], left: [String: Double] = [:], band: QuotaBand, now: Date) -> ModelPick? {
        guard let first = chain.first else { return nil }
        let key = Key(role: role, chain: chain)
        var lane = lanes[key] ?? Lane(current: first)
        let at = chain.firstIndex(of: lane.current) ?? 0
        let cooled = lane.switchedAt.map { now.timeIntervalSince($0) >= Double(band.coolDownMinutes) * 60 } ?? true
        func down(_ p: ModelPick) -> Bool { depleted(p.provider, now: now) }
        func healthy(_ p: ModelPick) -> Bool { !down(p) && (left[p.provider].map { $0 >= band.up } ?? true) }
        func recovered(_ p: ModelPick) -> Bool {
            guard !down(p) else { return false }
            if let l = left[p.provider] { return l > band.up }
            return lane.leftDepleted.contains(p.provider)
        }
        var next = at
        if down(chain[at]) {
            next = chain.indices.first { $0 != at && healthy(chain[$0]) } ?? chain.indices.first { $0 != at && !down(chain[$0]) } ?? at
            if next != at { lane.leftDepleted.insert(chain[at].provider) }
        } else if cooled {
            if let back = chain.indices.first(where: { $0 < at && recovered(chain[$0]) }) {
                next = back
            } else if let l = left[chain[at].provider], l < band.down {
                next = chain.indices.first { $0 != at && healthy(chain[$0]) } ?? at
            }
        }
        if next != at {
            lane.switchedAt = now
            lane.leftDepleted.remove(chain[next].provider)
        }
        lane.current = chain[next]
        lanes[key] = lane
        return chain[next]
    }
}

/// True when a failed start says the provider's usage, rate or quota limit is spent. Never context, token, size, turn or time
/// limits. In line with the dispatcher's RAN_OUT (providers.mjs), plus rate limits, 429 and a low credit balance.
public func isQuotaProblem(_ message: String) -> Bool {
    message.contains(/(?i)usage limit|hit your (?:(?:weekly|daily|monthly|[0-9]+[- ]hour) )?limit|quota|resource.?exhausted|out of credits|credit balance|\brate.?limit|\b429\b/)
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
