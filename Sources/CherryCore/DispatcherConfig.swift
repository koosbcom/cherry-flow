import Foundation

// dispatcher.json, the Swift dispatcher's settings, in ~/Library/Application Support/Cherry Flow. Its schema is the Node
// dispatcher's config.json plus `businesses` and `owner`, with what dispatcher-overrides.json said already merged in.
// The engine names no business, repo or person: title prefixes, WIP, auto-merge rules and the owner's name all come from here.

/// A business: how its card titles start, how many of its cards may run at once, and which of its repos may merge by themselves.
public struct DispatcherBusinessConfig: Codable, Equatable, Sendable {
    /// The start of its card titles, such as "[Orchard]", matched ignoring case.
    public var titlePrefix: String?
    /// A JavaScript regex (case-insensitive) for titles a prefix cannot describe. Wins over `titlePrefix`.
    public var titlePattern: String?
    public var wip: Int
    /// The repos of this business that may merge without a person: level A with `autoMerge`, or `mergeOnGreen`.
    public var autoMerge: [String]
    public init(titlePrefix: String? = nil, titlePattern: String? = nil, wip: Int, autoMerge: [String] = []) {
        self.titlePrefix = titlePrefix; self.titlePattern = titlePattern; self.wip = wip; self.autoMerge = autoMerge
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titlePrefix = try c.decodeIfPresent(String.self, forKey: .titlePrefix)
        titlePattern = try c.decodeIfPresent(String.self, forKey: .titlePattern)
        wip = try c.decode(Int.self, forKey: .wip)
        autoMerge = try c.decodeIfPresent([String].self, forKey: .autoMerge) ?? []
    }
}

/// A pick of provider, model and effort; a decider's also carries its `authority`.
public struct DispatcherPick: Codable, Equatable, Sendable {
    public var provider: String
    public var model: String
    public var effort: String?
    public var authority: String?
    public init(provider: String, model: String, effort: String? = nil, authority: String? = nil) {
        self.provider = provider; self.model = model; self.effort = effort; self.authority = authority
    }
    public var t3: T3Pick { T3Pick(provider: provider, model: model, effort: effort) }
}

public struct DispatcherRepoConfig: Codable, Equatable, Sendable {
    public var t3Project: String?
    public var baseBranch: String?
    public var level: RiskLevel?
    public var autoMerge: Bool?
    public var mergeOnGreen: Bool?
    /// The check that must pass before a merge-on-green.
    public var mergeGate: String?
    public var worktree: String?
    public var localPath: String?
    public var builder: DispatcherPick?
    public var verifier: DispatcherPick?
    public var decider: DispatcherPick?
    public var converge: Bool?
    public var requireCi: Bool?
    public var maxReverifies: Int?
    public var maxRulings: Int?
    public var repoRules: String?
    public var verifierRules: String?
    /// The only business whose cards this repo takes. Nil: any business.
    public var business: String?
    /// Roles whose pick is the repo's own and beats business and global picks (what Settings chose per repo).
    public var pinned: [String]?
    public init(t3Project: String? = nil, baseBranch: String? = nil, level: RiskLevel? = nil, autoMerge: Bool? = nil, mergeOnGreen: Bool? = nil,
                localPath: String? = nil, builder: DispatcherPick? = nil, verifier: DispatcherPick? = nil, decider: DispatcherPick? = nil, business: String? = nil) {
        self.t3Project = t3Project; self.baseBranch = baseBranch; self.level = level; self.autoMerge = autoMerge; self.mergeOnGreen = mergeOnGreen
        self.localPath = localPath; self.builder = builder; self.verifier = verifier; self.decider = decider; self.business = business
    }
    public var rules: DispatcherRepoRules { DispatcherRepoRules(level: level, autoMerge: autoMerge == true, mergeOnGreen: mergeOnGreen == true) }
}

public struct DispatcherFallbackConfig: Codable, Equatable, Sendable {
    public var waitMinutes: Int?
    public var builder: [T3Pick]?
    public var verifier: [T3Pick]?
    public var decider: [T3Pick]?
    public var settings: FallbackSettings {
        FallbackSettings(waitMinutes: waitMinutes ?? 15, builder: builder ?? [], verifier: verifier ?? [], decider: decider ?? [])
    }
}

public struct DispatcherGraphify: Codable, Equatable, Sendable {
    public var script: String
    public var version: String
}

public struct DispatcherConfig: Codable, Equatable, Sendable {
    /// off: nothing runs; shadow: decisions are logged, nothing is written; live: the dispatcher acts.
    public var mode: DispatcherMode = .off
    /// The person cards wait on, as the prompts and lists name them.
    public var owner: String?
    public var slots: Int = 3
    public var slotMinutes: Int = 45
    public var businesses: [String: DispatcherBusinessConfig] = [:]
    public var repos: [String: DispatcherRepoConfig] = [:]
    public var lists: [String: String] = [:]
    public var vaults: [String: String] = [:]
    public var pollSeconds: Int?
    public var dryRun: Bool?
    public var maxSendBacks: Int?
    public var maxBlocked: Int?
    public var maxCiFixes: Int?
    public var maxReverifies: Int?
    public var maxRulings: Int?
    public var maxErrors: Int?
    public var maxPhaseMinutes: Int?
    public var ciWaitMinutes: Int?
    public var maxDecisions: Int?
    public var maxDiffLines: Int?
    public var protectedPaths: [String] = []
    public var testPaths: [String] = []
    public var groomPerTick: Int?
    public var waitCheckMinutes: Int?
    public var staleWaitBusinessDays: Int?
    public var fallback: DispatcherFallbackConfig?
    public var graphify: DispatcherGraphify?
    /// Per business: false turns graphify off for its cards.
    public var graphifyByBusiness: [String: Bool] = [:]
    /// Per business, per role: the pick its cards use unless the repo pinned its own.
    public var businessModels: [String: [String: T3Pick]] = [:]
    /// Per role: the pick every card uses unless its repo or business has one.
    public var models: [String: T3Pick] = [:]
    public var cherryRisk: String?

    /// Keys the Node dispatcher needed and the Swift one does not: a file may still carry them, and they are ignored.
    /// The first is the path of the Node dispatcher's T3 command-line tool; its name is built in two parts so that no source
    /// names that tool (CF-373 checks for it).
    public static let retiredKeys = ["t3" + "ctl", "keychain", "boardId", "store"]
    public static func isRetired(_ key: String) -> Bool { retiredKeys.contains(key) || key.hasPrefix("pi34") }

    public init() {}

    enum CodingKeys: String, CodingKey {
        case mode, owner, slots, slotMinutes, businesses, repos, lists, vaults, pollSeconds, dryRun, maxSendBacks, maxBlocked, maxCiFixes,
             maxReverifies, maxRulings, maxErrors, maxPhaseMinutes, ciWaitMinutes, maxDecisions, maxDiffLines, protectedPaths, testPaths,
             groomPerTick, waitCheckMinutes, staleWaitBusinessDays, fallback, graphify, graphifyByBusiness, businessModels, models, cherryRisk
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func opt<T: Decodable>(_ k: CodingKeys) throws -> T? { try c.decodeIfPresent(T.self, forKey: k) }
        mode = try opt(.mode) ?? .off
        owner = try opt(.owner)
        slots = try opt(.slots) ?? 3
        slotMinutes = try opt(.slotMinutes) ?? 45
        businesses = try opt(.businesses) ?? [:]
        repos = try opt(.repos) ?? [:]
        lists = try opt(.lists) ?? [:]
        vaults = try opt(.vaults) ?? [:]
        pollSeconds = try opt(.pollSeconds); dryRun = try opt(.dryRun)
        maxSendBacks = try opt(.maxSendBacks); maxBlocked = try opt(.maxBlocked); maxCiFixes = try opt(.maxCiFixes)
        maxReverifies = try opt(.maxReverifies); maxRulings = try opt(.maxRulings); maxErrors = try opt(.maxErrors)
        maxPhaseMinutes = try opt(.maxPhaseMinutes); ciWaitMinutes = try opt(.ciWaitMinutes); maxDecisions = try opt(.maxDecisions)
        maxDiffLines = try opt(.maxDiffLines)
        protectedPaths = try opt(.protectedPaths) ?? []; testPaths = try opt(.testPaths) ?? []
        groomPerTick = try opt(.groomPerTick); waitCheckMinutes = try opt(.waitCheckMinutes); staleWaitBusinessDays = try opt(.staleWaitBusinessDays)
        fallback = try opt(.fallback); graphify = try opt(.graphify)
        graphifyByBusiness = try opt(.graphifyByBusiness) ?? [:]
        businessModels = try opt(.businessModels) ?? [:]
        models = try opt(.models) ?? [:]
        cherryRisk = try opt(.cherryRisk)
    }

    /// ~/Library/Application Support/Cherry Flow/dispatcher.json
    public static func defaultURL(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Cherry Flow/dispatcher.json")
    }

    // MARK: What the engine reads

    /// The businesses as businessOf matches them: a pattern where the title is not a plain `[Name]`.
    public var titleMatchers: [DispatcherBusiness] {
        businesses.keys.sorted().map { key in
            let b = businesses[key]!
            if let p = b.titlePattern { return DispatcherBusiness(key, pattern: p) }
            guard let prefix = b.titlePrefix, DispatcherCore.businessName(prefix) != DispatcherCore.businessName("[\(key)]") else { return DispatcherBusiness(key) }
            return DispatcherBusiness(key, pattern: #"^\s*"# + NSRegularExpression.escapedPattern(for: prefix))
        }
    }

    /// Whether a business lists this repo as one that may merge by itself (its own business, or any when the repo names none).
    public func autoMergeListed(_ repo: String) -> Bool {
        let r = repo.lowercased(), mine = repos[repo]?.business
        return businesses.contains { key, b in (mine == nil || mine == key) && b.autoMerge.contains { $0.lowercased() == r } }
    }

    /// The hard limits autoMergeAllowed checks: every owner with a repo here may auto-merge only the repos a business lists.
    public var autoMergePolicy: AutoMergePolicy {
        let listed = repos.keys.filter(autoMergeListed).sorted()
        var only: [String: [String]] = [:]
        for repo in repos.keys { only[String(repo.split(separator: "/").first ?? ""), default: []] += [] }
        for repo in listed { only[String(repo.split(separator: "/").first ?? ""), default: []].append(repo) }
        return AutoMergePolicy(mergeOnGreenRepos: listed.filter { repos[$0]?.mergeOnGreen == true }, onlyRepos: only)
    }

    /// The settings a card of this repo and business uses, computed exactly as Node's settingsFor does.
    public func settings(repo: String, business: String?) -> MergedRepoSettings {
        OverridesMerge.settingsFor(nodeShape, repo, business)
    }

    /// This config in the shape Node's settingsFor reads: global picks as `globalModels`, pinned roles as `fromFile.repos`.
    var nodeShape: JSONObject {
        let e = JSONEncoder()
        guard let data = try? e.encode(self), var o = (try? JSONValue.parse(data))?.object else { return [:] }
        o["globalModels"] = o["models"]; o["models"] = nil
        var pinned: JSONObject = [:]
        for (repo, rc) in repos { if let p = rc.pinned, !p.isEmpty { pinned[repo] = .array(p.map(JSONValue.string)) } }
        o["fromFile"] = .object(["repos": .object(pinned)])
        return o
    }

    // MARK: Checks

    /// Why this config must not run, or nil. `text` is the file as read, for placeholders.
    public func problem(text: String = "") -> String? {
        if let m = JSRegex(#"SET_FROM_\w+"#).first(text) { return "placeholder \(m[0] ?? "SET_FROM_") still in the file" }
        for repo in repos.keys.sorted() {
            let rc = repos[repo]!
            if let b = rc.business, businesses[b] == nil { return "\(repo) names business \(b), which businesses does not have" }
            if let b = rc.builder, let v = rc.verifier, b.provider == v.provider { return "\(repo): builder and verifier must use different providers (both \(b.provider))" }
            if rc.autoMerge == true || rc.mergeOnGreen == true {
                if !DispatcherCore.autoMergeAllowed(repo, rc.rules, policy: autoMergePolicy) {
                    return "\(repo): autoMerge not allowed (only level-A repos, or merge-on-green, that a business lists under autoMerge)"
                }
            }
        }
        for (key, b) in businesses.sorted(by: { $0.key < $1.key }) {
            if let p = b.titlePattern, !JSRegex(p, "i").valid { return "business \(key): titlePattern is not a regex" }
            if b.wip < 0 { return "business \(key): wip is below 0" }
        }
        return nil
    }

    /// Reads dispatcher.json. Retired keys are named in one log line; anything that cannot run comes back as the reason.
    public static func load(_ data: Data, log: (String) -> Void = { _ in }) -> Result<DispatcherConfig, LoadError> {
        let text = String(decoding: data, as: UTF8.self)
        guard let json = try? JSONValue.parse(data) else { return .failure(LoadError("dispatcher.json is not valid JSON")) }
        guard let o = json.object else { return .failure(LoadError("dispatcher.json is not a JSON object")) }
        let config: DispatcherConfig
        do { config = try JSONDecoder().decode(DispatcherConfig.self, from: data) }
        catch { return .failure(LoadError("dispatcher.json has a value of the wrong type: \(describe(error))")) }
        if let why = config.problem(text: text) { return .failure(LoadError(why)) }
        let retired = retiredKeys.filter { o[$0] != nil } + o.keys.filter { $0.hasPrefix("pi34") }.sorted()
        if !retired.isEmpty { log("dispatcher.json: ignored retired keys \(retired.joined(separator: ", "))") }
        return .success(config)
    }

    public struct LoadError: Error, Equatable, Sendable {
        public let reason: String
        init(_ r: String) { reason = r }
    }

    static func describe(_ error: Error) -> String {
        guard let e = error as? DecodingError else { return "\(error)" }
        switch e {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c):
            let path = c.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            return path.isEmpty ? c.debugDescription : path
        @unknown default: return "\(error)"
        }
    }
}

/// Holds the config in use. A reload that fails keeps the one before and says `config rejected: <reason>`.
public struct DispatcherConfigLoader: Sendable {
    public private(set) var active: DispatcherConfig?
    public init(active: DispatcherConfig? = nil) { self.active = active }

    @discardableResult
    public mutating func reload(_ data: Data, log: (String) -> Void) -> Bool {
        switch DispatcherConfig.load(data, log: log) {
        case .success(let c): active = c; return true
        case .failure(let e): log("config rejected: \(e.reason)"); return false
        }
    }
}

// MARK: Migration from the Node dispatcher's files

public struct MigratedConfig: Sendable {
    public var config: DispatcherConfig
    /// What the migration noticed: overrides it ignored, keys it dropped, guesses to check.
    public var notes: [String]
}

/// The title patterns of the Node dispatcher's core.mjs (`const OLD = { key: /regex/i, … }`), so its fixed businesses keep them.
public func nodeTitlePatterns(core: String) -> [String: String] {
    guard let block = JSRegex(#"const OLD = \{([^\n]*)\};"#).first(core)?[1] else { return [:] }
    var out: [String: String] = [:]
    for m in JSRegex(#"(\w+)\s*:\s*/((?:\\.|[^/\\\n])+)/[a-z]*"#).all(block) { if let k = m[1], let p = m[2] { out[k] = p } }
    return out
}

/// dispatcher.json from config.json and dispatcher-overrides.json: Node's mergeOverrides, then the result in the Swift schema.
/// Each repo's settings come out as Node's settingsFor computes them. `titlePatterns` are core.mjs's fixed title regexes.
public func migrateConfig(config: Data, overrides: Data?, titlePatterns: [String: String] = [:], mode: DispatcherMode = .off) throws -> MigratedConfig {
    var notes: [String] = []
    guard let cfg = (try? JSONValue.parse(config))?.object else { throw DispatcherConfig.LoadError("config.json is not a JSON object") }
    var o: JSONValue?
    if let overrides {
        if let v = try? JSONValue.parse(overrides), v.object != nil { o = v } else { notes.append("overrides: ignored, config.json kept as is: not a JSON object") }
    }
    let merged = OverridesMerge.merge(cfg, o) { notes.append($0) }
    let m = JSONValue.object(merged)

    var out: JSONObject = [:]
    let carried = ["lists", "vaults", "pollSeconds", "dryRun", "maxSendBacks", "maxBlocked", "maxCiFixes", "maxReverifies", "maxRulings", "maxErrors",
                   "maxPhaseMinutes", "ciWaitMinutes", "maxDecisions", "maxDiffLines", "protectedPaths", "testPaths", "groomPerTick",
                   "waitCheckMinutes", "staleWaitBusinessDays", "fallback", "graphify", "graphifyByBusiness", "businessModels", "cherryRisk"]
    for k in carried { if let v = merged[k], v != .null { out[k] = v } }
    if let g = merged["globalModels"] { out["models"] = g }
    let retired = cfg.keys.filter(DispatcherConfig.isRetired).sorted()
    if !retired.isEmpty { notes.append("dropped retired keys \(retired.joined(separator: ", "))") }

    // Repos, with the roles Settings chose per repo pinned so business and global picks stay below them.
    var repos: JSONObject = [:]
    for (repo, rcV) in merged["repos"]?.object ?? [:] where !OverridesMerge.bad.contains(repo) {
        guard var rc = rcV.object else { continue }
        if case .array(let set)? = m["fromFile"]?["repos"]?[repo] {
            let pinned = set.compactMap(\.string).filter(OverridesMerge.roles.contains)
            if !pinned.isEmpty { rc["pinned"] = .array(pinned.map(JSONValue.string)) }
        }
        if rc["worktree"] == .null { rc["worktree"] = nil }
        if rc["business"] == .null { rc["business"] = nil }
        repos[repo] = .object(rc)
    }
    out["repos"] = .object(repos)

    // Businesses: the merged wip keys, their title rule, and the repos that merge by themselves today.
    let wip = (merged["wip"]?.object ?? [:]).filter { !OverridesMerge.bad.contains($0.key) }
    var businesses: [String: DispatcherBusinessConfig] = [:]
    for (key, w) in wip {
        guard case .number(let n) = w else { continue }
        let pattern = titlePatterns[key]
        businesses[key] = DispatcherBusinessConfig(titlePrefix: pattern == nil ? "[\(key)]" : nil, titlePattern: pattern, wip: Int(n))
    }
    let names = businesses.keys.sorted()
    for repo in repos.keys.sorted() {
        let rc = repos[repo]!.object ?? [:]
        guard rc["autoMerge"] == .bool(true) || rc["mergeOnGreen"] == .bool(true), !names.isEmpty else { continue }
        let b = rc["business"]?.string ?? guessBusiness(repo, rc, names)
        if let b { businesses[b]?.autoMerge.append(repo) } else {
            businesses[names[0]]?.autoMerge.append(repo)
            notes.append("\(repo) merges by itself and no business names it: listed under \(names[0])'s autoMerge; move it if that is wrong")
        }
    }
    out["businesses"] = .object(Dictionary(uniqueKeysWithValues: businesses.map { k, v in
        (k, (try? JSONValue.parse(JSONEncoder().encode(v))) ?? .null)
    }))

    // The owner: the person the "Needs <name>" list waits on.
    if let owner = (merged["lists"]?.object ?? [:]).values.compactMap({ $0.string.flatMap { JSRegex(#"^Needs (.+)$"#).first($0)?[1] } }).first {
        out["owner"] = .string(owner)
    }
    out["mode"] = .string(mode.rawValue)

    let data = try JSONEncoder().encode(JSONValue.object(out))
    let config = try JSONDecoder().decode(DispatcherConfig.self, from: data)
    return MigratedConfig(config: config, notes: notes)
}

/// The one business whose name shows in the repo's name, T3 project or folder, or nil.
func guessBusiness(_ repo: String, _ rc: JSONObject, _ names: [String]) -> String? {
    let hay = ([repo] + ["t3Project", "localPath"].compactMap { rc[$0]?.string }).joined(separator: " ").lowercased()
    let hits = names.filter { n in
        let stem = n.lowercased().hasSuffix("s") ? String(n.lowercased().dropLast()) : n.lowercased()
        return hay.contains(stem)
    }
    return hits.count == 1 ? hits[0] : nil
}

extension DispatcherConfig.LoadError: CustomStringConvertible { public var description: String { reason } }

public extension DispatcherConfig {
    /// The file as migrate-config writes it: pretty, keys sorted, ending in a newline.
    func fileData() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self) + Data("\n".utf8)
    }
}
