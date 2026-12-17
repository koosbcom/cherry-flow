import Foundation

// Port of the Node dispatcher's lib/overrides.mjs: the overrides file merged over config.json, and what one card of a repo and a
// business uses. It works on plain JSON, as the Node code does, so wrong types, unknown keys and `__proto__` keys behave the same.
// `cherry-agent migrate-config` runs it once and writes the result into dispatcher.json (DispatcherConfig.swift).

/// A JSON value as JSONSerialization or Node would read it.
public enum JSONValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): if n.isInteger, abs(n) < 1e15 { try c.encode(Int(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public static func parse(_ data: Data) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: data) }

    public subscript(_ key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    public var string: String? { if case .string(let s) = self { return s }; return nil }

    /// JavaScript truthiness: null, false, 0 and "" are false; objects and lists are true.
    var truthy: Bool {
        switch self {
        case .null: false
        case .bool(let b): b
        case .number(let n): n != 0 && !n.isNaN
        case .string(let s): !s.isEmpty
        case .array, .object: true
        }
    }

    /// Compact JSON with sorted keys, as `JSON.stringify` writes a value in a log line.
    public var text: String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

private extension Double { var isInteger: Bool { isFinite && rounded() == self } }

// Literals, so tests and callers can write JSON as Swift.
extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral v: Bool) { self = .bool(v) }
    public init(integerLiteral v: Int) { self = .number(Double(v)) }
    public init(floatLiteral v: Double) { self = .number(v) }
    public init(stringLiteral v: String) { self = .string(v) }
    public init(arrayLiteral items: JSONValue...) { self = .array(items) }
    public init(dictionaryLiteral pairs: (String, JSONValue)...) { self = .object(Dictionary(pairs, uniquingKeysWith: { $1 })) }
}

public typealias JSONObject = [String: JSONValue]

/// What one card of a repo and a business would use: Node's `settingsFor`.
public struct MergedRepoSettings: Equatable, Sendable {
    public var builder: JSONValue
    public var verifier: JSONValue
    public var decider: JSONValue
    public var requireCi: Bool
    public var converge: Bool
    public var maxReverifies: JSONValue?
    public var maxRulings: JSONValue
    public var graphify: Bool
    /// The keys whose value came from the overrides file.
    public var fromFile: [String]
    /// The layers left out so that builder and verifier differ: "business", "global".
    public var dropped: [String]

    /// The settings themselves, without where they came from: what settings-expected.json holds per repo and business.
    public var effective: JSONValue {
        var o: JSONObject = ["builder": builder, "verifier": verifier, "decider": decider, "requireCi": .bool(requireCi),
                             "converge": .bool(converge), "maxRulings": maxRulings, "graphify": .bool(graphify)]
        if let m = maxReverifies, m != .null { o["maxReverifies"] = m }
        return .object(o)
    }

    func value(_ key: String) -> JSONValue {
        switch key {
        case "builder": builder
        case "verifier": verifier
        case "decider": decider
        case "requireCi": .bool(requireCi)
        case "converge": .bool(converge)
        case "maxReverifies": maxReverifies ?? .null
        case "maxRulings": maxRulings
        case "graphify": .bool(graphify)
        default: .null
        }
    }
}

public enum OverridesMerge {
    static let roles = ["builder", "verifier", "decider"]
    static let scalars = ["requireCi", "converge", "maxReverifies", "maxRulings"]
    /// Keys a JSON file can name but that Node never looks up or assigns as plain properties.
    static let bad: Set<String> = ["__proto__", "constructor", "prototype"]
    static let addedRules = ["repoRules", "verifierRules"]
    static let efforts = ["low", "medium", "high", "xhigh"]

    // MARK: Small JSON rules, named as in Node

    static func isObj(_ v: JSONValue?) -> Bool { v?.object != nil }
    static func isNull(_ v: JSONValue?) -> Bool { v == nil || v == .null }
    static func entries(_ o: JSONObject?) -> [(String, JSONValue)] {
        (o ?? [:]).filter { !bad.contains($0.key) }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    static func own(_ o: JSONValue?, _ k: String) -> Bool { !bad.contains(k) && o?.object?[k] != nil }
    static func isCount(_ v: JSONValue?) -> Bool { if case .number(let n)? = v { return n.isInteger && n >= 0 }; return false }
    static func isBool(_ v: JSONValue?) -> Bool { if case .bool? = v { return true }; return false }
    static func isText(_ v: JSONValue?) -> Bool { !(v?.string?.jsTrimmed.isEmpty ?? true) }
    static func isPick(_ p: JSONValue?) -> Bool {
        guard let p, isObj(p), isText(p["provider"]), isText(p["model"]) else { return false }
        return isNull(p["effort"]) || p["effort"]?.string != nil
    }
    static func isAddedWip(_ v: JSONValue?) -> Bool { if case .number(let n)? = v { return n.isInteger && n >= 1 && n <= 5 }; return false }
    static func provider(_ v: JSONValue?) -> JSONValue? { v?["provider"] }

    /// A pick replaces provider, model and effort, and keeps the rest (the decider's `authority`).
    static func pickOnly(_ p: JSONValue) -> JSONValue {
        var o: JSONObject = ["provider": p["provider"] ?? .null, "model": p["model"] ?? .null]
        if let e = p["effort"], e.truthy { o["effort"] = e }
        return .object(o)
    }
    static func withPick(_ old: JSONValue?, _ p: JSONValue) -> JSONValue {
        var o = old?.object ?? [:]
        for k in ["provider", "model", "effort"] { o[k] = nil }
        o["provider"] = p["provider"] ?? .null; o["model"] = p["model"] ?? .null
        if let e = p["effort"], e.truthy { o["effort"] = e }
        return .object(o)
    }
    static func kin(_ a: String, _ b: String) -> Bool { a == b || a + "s" == b || a == b + "s" }
    static func name(_ s: String) -> String { DispatcherCore.businessName(s) }

    // MARK: Reading the file

    /// The file's contents, or nil when there is none or it cannot be read (one log line; config.json stays as it is).
    public static func read(_ path: String?, log: (String) -> Void = { _ in }) -> JSONValue? {
        guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
        do {
            let o = try JSONValue.parse(Data(contentsOf: URL(fileURLWithPath: path)))
            guard isObj(o) else { throw Problem("not a JSON object") }
            return o
        } catch {
            log("overrides: \(path) ignored, config.json kept as is: \((error as? Problem)?.text ?? "not valid JSON")")
            return nil
        }
    }

    struct Problem: Error { let text: String; init(_ t: String) { text = t } }

    /// A signature of the file's bytes, so a reload sees a change whatever its time or size. A missing file has its own value.
    public static func signature(_ path: String?) -> String {
        guard let path, FileManager.default.fileExists(atPath: path) else { return "none" }
        guard let data = FileManager.default.contents(atPath: path) else { return "unreadable" }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in data { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(format: "%016llx-%d", h, data.count)
    }

    // MARK: The merge

    /// config.json with the overrides on top. Unknown keys are ignored; a key of the wrong type is ignored with one log line.
    /// Businesses are the keys of config.json's `wip` and repos those of its `repos`: the file cannot add either (only `added` can).
    /// Kept beside the result: config.json's own repos and fallback (`configJson`), and which keys came from the file (`fromFile`).
    public static func merge(_ cfg: JSONObject, _ o: JSONValue?, log: (String) -> Void = { _ in }) -> JSONObject {
        guard let o = o?.object else { return cfg }
        var lines: [String] = []
        defer { lines.forEach(log) }
        func warn(_ w: String) { lines.append("overrides: \(w)") }
        if o["version"] != .number(1) {
            warn("version \((o["version"] ?? .null).text) is not 1; the whole file is ignored, config.json kept as is")
            return cfg
        }
        let cfgV = JSONValue.object(cfg)
        var out = cfg
        var configJson: JSONObject = ["repos": cfg["repos"] ?? .object([:])]
        if let fb = cfg["fallback"] { configJson["fallback"] = fb }
        out["configJson"] = .object(configJson)
        var fromFile: JSONObject = ["repos": .object([:]), "fallback": .array([])]
        mergeAdded(cfgV, o["added"], &out, &fromFile, warn)
        let businesses = Array((out["wip"]?.object ?? [:]).keys)
        func pickOk(_ p: JSONValue, _ at: String) -> Bool {
            if !isPick(p) { warn("\(at) is not a {provider, model, effort} pick; ignored"); return false }
            if !DispatcherProviders.providers.contains(p["provider"]?.string ?? "") { warn("\(at): unknown provider \"\(p["provider"]?.string ?? "")\"; ignored"); return false }
            return true
        }
        func addedKey(_ n: String) -> String? {
            (fromFile["addedBusinesses"]?.object ?? [:]).keys.sorted().first { name($0) == name(n) }
        }
        // Each per-business section: an object keyed by business; entries for businesses config.json lacks are ignored.
        func perBusiness(_ key: String, _ ok: (JSONValue, String) -> Bool, _ apply: (String, JSONValue) -> Void) {
            guard let section = o[key], section != .null else { return }
            guard let obj = section.object else { return warn("\(key) is not an object; ignored") }
            for (k, v) in entries(obj) where v != .null {
                guard let b = businesses.contains(k) ? k : addedKey(k) else { warn("\(key).\(k): no such business in config.json; ignored"); continue }
                if !ok(v, "\(key).\(k)") { continue }
                apply(b, v)
            }
        }
        func typed(_ check: @escaping (JSONValue?) -> Bool, _ what: String) -> (JSONValue, String) -> Bool {
            { v, at in check(v) ? true : { warn("\(at) is not \(what); ignored"); return false }() }
        }
        func set(_ key: String, _ b: String, _ v: JSONValue) {
            var m = out[key]?.object ?? [:]; m[b] = v; out[key] = .object(m)
        }

        perBusiness("wip", typed(isCount, "a whole number")) { b, v in
            if own(fromFile["addedBusinesses"], b) && !isAddedWip(v) { return warn("wip.\(b): an added business's WIP must be 1 to 5; ignored") }
            set("wip", b, v)
        }
        perBusiness("vaults", typed(isText, "a path")) { b, v in set("vaults", b, v) }
        perBusiness("graphify", typed(isBool, "true or false")) { b, v in
            if v.truthy && !(cfg["graphify"]?.truthy ?? false) { warn("graphify.\(b) is on, but config.json has no graphify (script and version): off for \(b)") }
            set("graphifyByBusiness", b, v)
        }
        perBusiness("businessModels", typed(isObj, "an object")) { b, rolesV in
            for r in roles {
                guard let p = rolesV[r], p != .null, pickOk(p, "businessModels.\(b).\(r)") else { continue }
                var bm = out["businessModels"]?.object ?? [:]
                var mine = bm[b]?.object ?? [:]
                mine[r] = pickOnly(p); bm[b] = .object(mine)
                out["businessModels"] = .object(bm)
            }
        }

        // Global picks per dispatcher role, for every repo: below a repo's and a business's own pick, above config.json's.
        if let m = o["models"], m != .null, !isObj(m) { warn("models is not an object; ignored") }
        else {
            var g: JSONObject = [:]
            for r in roles { if let p = o["models"]?[r], p != .null, pickOk(p, "models.\(r)") { g[r] = pickOnly(p) } }
            if let b = g["builder"], let v = g["verifier"], provider(b) == provider(v) {
                warn("models: builder and verifier would both be \(provider(b)?.string ?? ""); their picks are ignored")
                g["builder"] = nil; g["verifier"] = nil
            }
            if !g.isEmpty { out["globalModels"] = .object(g) }
        }

        if let rs = o["repos"], rs != .null, !isObj(rs) { warn("repos is not an object; ignored") }
        else {
            for (repo, r) in entries(o["repos"]?.object) where r != .null {
                guard own(out["repos"], repo) else { warn("repos.\(repo): no such repo in config.json; ignored"); continue }
                guard let r = r.object else { warn("repos.\(repo) is not an object; ignored"); continue }
                var rc = out["repos"]?[repo]?.object ?? [:]
                var setKeys: [String] = []
                for k in ["requireCi", "converge"] where !isNull(r[k]) {
                    if isBool(r[k]) { rc[k] = r[k]; setKeys.append(k) } else { warn("repos.\(repo).\(k) is not true or false; ignored") }
                }
                for k in ["maxReverifies", "maxRulings"] where !isNull(r[k]) {
                    if isCount(r[k]) { rc[k] = r[k]; setKeys.append(k) } else { warn("repos.\(repo).\(k) is not a whole number; ignored") }
                }
                for role in roles {
                    guard let p = r[role], p != .null, pickOk(p, "repos.\(repo).\(role)") else { continue }
                    guard rc[role]?.truthy ?? false else { warn("repos.\(repo).\(role): config.json has no \(role) for this repo; ignored"); continue }
                    rc[role] = withPick(rc[role], p); setKeys.append(role)
                }
                if let b = rc["builder"], b.truthy, let v = rc["verifier"], v.truthy, provider(b) == provider(v) {
                    warn("repos.\(repo): builder and verifier would both be \(provider(b)?.string ?? ""); their picks are ignored")
                    let was = own(cfg["repos"], repo) ? cfg["repos"]?[repo] : fromFile["added"]?[repo]
                    rc["builder"] = was?["builder"]; rc["verifier"] = was?["verifier"]
                    setKeys.removeAll { $0 == "builder" || $0 == "verifier" }
                }
                var repos = out["repos"]?.object ?? [:]; repos[repo] = .object(rc); out["repos"] = .object(repos)
                if !setKeys.isEmpty {
                    var fr = fromFile["repos"]?.object ?? [:]; fr[repo] = .array(setKeys.map(JSONValue.string)); fromFile["repos"] = .object(fr)
                }
            }
        }

        // The fallback is replaced only where config.json has one: the file cannot turn provider switching on.
        let hasFallback = cfg["fallback"]?.truthy ?? false
        if !hasFallback {
            for k in ["fallback", "fallbackWaitMinutes"] {
                guard let v = o[k], v != .null else { continue }
                let emptySection = isObj(v) && !entries(v.object).contains { $0.1 != .null }
                if !emptySection { warn("\(k): config.json has no fallback; ignored") }
            }
        } else if let f = o["fallback"], f != .null, !isObj(f) { warn("fallback is not an object; ignored") }
        else {
            for role in roles {
                guard let list = o["fallback"]?[role], list != .null else { continue }
                guard case .array(let items) = list else { warn("fallback.\(role) is not a list; ignored"); continue }
                let ok = items.enumerated().filter { pickOk($0.element, "fallback.\(role)[\($0.offset)]") }.prefix(3).map { pickOnly($0.element) }
                if ok.isEmpty { warn("fallback.\(role) is empty; config.json's list is kept"); continue }
                var fb = out["fallback"]?.object ?? [:]; fb[role] = .array(Array(ok)); out["fallback"] = .object(fb)
                if case .array(let a)? = fromFile["fallback"] { fromFile["fallback"] = .array(a + [.string(role)]) }
            }
        }
        if hasFallback, let w = o["fallbackWaitMinutes"], w != .null {
            if isCount(w) { var fb = out["fallback"]?.object ?? [:]; fb["waitMinutes"] = w; out["fallback"] = .object(fb) }
            else { warn("fallbackWaitMinutes is not a whole number; ignored") }
        }
        out["fromFile"] = .object(fromFile)

        // A business or global pick that would put a card's builder and verifier on one provider is not used there: say so once, here.
        var clash: [(String, [String])] = []
        func note(_ k: String, _ repo: String) {
            if let i = clash.firstIndex(where: { $0.0 == k }) { if !clash[i].1.contains(repo) { clash[i].1.append(repo) } }
            else { clash.append((k, [repo])) }
        }
        let biz: [String?] = [nil] + (out["businessModels"]?.object ?? [:]).keys.sorted()
        for repo in (out["repos"]?.object ?? [:]).keys.sorted() {
            for b in biz {
                for d in settingsFor(out, repo, b).dropped where d == "global" ? b == nil : d == "business" {
                    note(d == "global" ? "models" : "businessModels.\(b!)", repo)
                }
            }
        }
        for (k, repos) in clash { warn("\(k): builder and verifier would share a provider on \(repos.joined(separator: ", ")); those picks are not used there") }
        return out
    }

    /// `added` holds the businesses (name -> WIP) and repos ("owner/name" -> entry) Add project… registered. Each is added only
    /// where config.json has none of that name (config.json wins); a repo must be level C, no auto-merge, technical authority.
    static func mergeAdded(_ cfg: JSONValue, _ a: JSONValue?, _ out: inout JSONObject, _ fromFile: inout JSONObject, _ warn: (String) -> Void) {
        guard let a, a != .null else { return }
        guard let a = a.object else { return warn("added is not an object; ignored") }
        var added: JSONObject = [:], addedBusinesses: JSONObject = [:]
        defer { fromFile["added"] = .object(added); fromFile["addedBusinesses"] = .object(addedBusinesses) }
        if let bs = a["businesses"], bs != .null, !isObj(bs) { warn("added.businesses is not an object; ignored") }
        else {
            let list = (a["businesses"]?.object ?? [:]).sorted { $0.key < $1.key }
            var count: [String: Int] = [:]
            for (b, _) in list { count[name(b), default: 0] += 1 }
            let known = (cfg["wip"]?.object ?? [:]).keys.map(name)
            for (raw, wip) in list {
                let b = raw.jsTrimmed.jsReplaceAll(#"\s+"#, with: " "), n = name(b)
                let why: String? = bad.contains(raw) || bad.contains(b) ? "not a usable name"
                    : b.isEmpty || JSRegex(#"[\]\n]"#).test(b) ? "not a name a card title can carry"
                    : !isAddedWip(wip) ? "its WIP is not a whole number from 1 to 5"
                    : count[n, default: 0] > 1 ? "another added business has the same name"
                    : known.contains(where: { kin($0, n) }) ? "config.json already has this business (or its plural or singular), and keeps it"
                    : addedBusinesses.keys.contains(where: { kin(name($0), n) }) ? "an earlier added business has this name with or without a final s" : nil
                if let why { warn("added.businesses.\(raw): \(why); ignored"); continue }
                var w = out["wip"]?.object ?? [:]; w[b] = wip; out["wip"] = .object(w)
                addedBusinesses[b] = wip
            }
        }
        if let rs = a["repos"], rs != .null, !isObj(rs) { return warn("added.repos is not an object; ignored") }
        let repos = (a["repos"]?.object ?? [:]).sorted { $0.key < $1.key }
        let keys = repos.map(\.key)
        for (repo, r) in repos {
            let why = keys.filter({ $0.lowercased() == repo.lowercased() }).count > 1 ? "another added repo has the same name but for case"
                : addedProblem(cfg, addedBusinesses, repo, r)
            if let why { warn("added.repos.\(repo): \(why); ignored"); continue }
            var rc: JSONObject = ["t3Project": r["t3Project"]!, "localPath": r["localPath"]!, "baseBranch": r["baseBranch"]!, "level": .string("C"),
                                  "autoMerge": .bool(false), "worktree": isText(r["worktree"]) ? r["worktree"]! : .null,
                                  "builder": pickOnly(r["builder"]!), "verifier": pickOnly(r["verifier"]!)]
            for k in ["converge", "requireCi"] where !isNull(r[k]) { rc[k] = r[k] }
            if let d = r["decider"], d.truthy { var p = pickOnly(d).object!; p["authority"] = .string("technical"); rc["decider"] = .object(p) }
            rc["business"] = businessKey(cfg, addedBusinesses, r["business"]).map(JSONValue.string) ?? .null
            for k in addedRules where isText(r[k]) { rc[k] = r[k] }
            var all = out["repos"]?.object ?? [:]; all[repo] = .object(rc); out["repos"] = .object(all)
            added[repo] = .object(rc)
        }
    }

    /// A business name as a merged `wip` key: config.json's or an added one, case and spacing aside. Nil when there is none.
    static func businessKey(_ cfg: JSONValue, _ addedBusinesses: JSONObject, _ n: JSONValue?) -> String? {
        guard let n = n?.string else { return nil }
        return (cfg["wip"]?.object ?? [:]).keys.sorted().first { !bad.contains($0) && name($0) == name(n) }
            ?? addedBusinesses.keys.sorted().first { name($0) == name(n) }
    }

    /// Why an added repo cannot be used, or nil.
    static func addedProblem(_ cfg: JSONValue, _ addedBusinesses: JSONObject, _ repo: String, _ r: JSONValue) -> String? {
        if bad.contains(repo) || !JSRegex(#"^[\w.-]+\/[\w.-]+$"#).test(repo) || repo.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." })
            || JSRegex(#"\.git$"#, "i").test(repo) { return "not an owner/name repo" }
        guard isObj(r) else { return "not an object" }
        let theirs = entries(cfg["repos"]?.object)
        if theirs.contains(where: { $0.0.lowercased() == repo.lowercased() }) { return "config.json already has this repo, and keeps it" }
        if r["level"] != .string("C") { return "level \((r["level"] ?? .null).text) is not C" }
        if r["autoMerge"] != .bool(false) { return "autoMerge is not false" }
        if let a = r["authority"], a != .null, a != .string("technical") { return "authority \(a.text) is not technical" }
        for k in ["t3Project", "localPath", "baseBranch"] where !isText(r[k]) { return "no \(k)" }
        if !JSRegex(#"^(\/|~\/)"#).test(r["localPath"]!.string!) { return "localPath is not an absolute or ~/ path" }
        for k in ["t3Project", "localPath"] {
            if let c = theirs.first(where: { $0.1.truthy && $0.1[k] == r[k] }) { return "\(k) is config.json's \(c.0)'s" }
        }
        if businessKey(cfg, addedBusinesses, r["business"]) == nil { return "business \((r["business"] ?? .null).text) is not a business config.json or added.businesses has" }
        for role in roles {
            if role == "decider" && isNull(r["decider"]) { continue }
            if !isPick(r[role]) { return "\(role) is not a {provider, model, effort} pick" }
            let p = r[role]!["provider"]!.string!
            if !DispatcherProviders.providers.contains(p) { return "\(role): unknown provider \"\(p)\"" }
            if let e = r[role]!["effort"], e != .null, !efforts.contains(e.string ?? "") { return "\(role): effort \"\(e.string ?? "")\" is not low, medium, high or xhigh" }
        }
        if provider(r["builder"]) == provider(r["verifier"]) { return "builder and verifier are both \(provider(r["builder"])?.string ?? "")" }
        if let w = r["worktree"], w != .null, w.string == nil { return "worktree is not a branch name" }
        for k in ["converge", "requireCi"] where !isNull(r[k]) && !isBool(r[k]) { return "\(k) is not true or false" }
        for k in addedRules where !isNull(r[k]) && r[k]?.string == nil { return "\(k) is not text" }
        if JSRegex(#"SET_FROM_\w+"#).test(r.text) { return "it still has a SET_FROM_ placeholder" }
        return nil
    }

    // MARK: What a card uses

    /// Everything a card of this repo and business would use with the merged config: the repo's own picks from the file, else the
    /// business's, else the global `models` ones, else config.json's; graphify unless the business turned it off.
    public static func settingsFor(_ cfg: JSONObject, _ repo: String, _ business: String?) -> MergedRepoSettings {
        let c = JSONValue.object(cfg)
        let rc: JSONObject = own(c["repos"], repo) ? (c["repos"]?[repo]?.object ?? [:]) : [:]
        var set: [String] = []
        if case .array(let a)? = c["fromFile"]?["repos"]?[repo] { set = a.compactMap(\.string) }
        let biz: JSONObject = business.flatMap { b in own(c["businessModels"], b) ? c["businessModels"]?[b]?.object : nil } ?? [:]
        let glob: JSONObject = c["globalModels"]?.object ?? [:]
        let layers = [biz, glob]
        func pickOf(_ role: String, _ use: [Int]) -> (JSONValue, Bool) {
            let mine = rc[role]
            let p = !(mine?.truthy ?? false) || set.contains(role) ? nil : use.map({ layers[$0][role] }).first { $0?.truthy ?? false } ?? nil
            if let p { return (withPick(mine, p), true) }
            return ((mine?.truthy ?? false) ? mine! : .null, set.contains(role))
        }
        // Never one provider for both: drop the business layer, then the global one, until builder and verifier differ.
        var b = (JSONValue.null, false), v = (JSONValue.null, false), used: [Int] = []
        for tryLayers in [[0, 1], [0], [1], []] {
            b = pickOf("builder", tryLayers); v = pickOf("verifier", tryLayers); used = tryLayers
            if !(b.0.truthy && v.0.truthy && provider(b.0) == provider(v.0)) { break }
        }
        func has(_ l: JSONObject) -> Bool { (l["builder"]?.truthy ?? false) || (l["verifier"]?.truthy ?? false) }
        let dropped = (has(biz) && !used.contains(0) ? ["business"] : []) + (has(glob) && !used.contains(1) ? ["global"] : [])
        let d = pickOf("decider", [0, 1])
        let gbb = c["graphifyByBusiness"]
        var fromFile = (b.1 ? ["builder"] : []) + (v.1 ? ["verifier"] : []) + (d.1 ? ["decider"] : []) + scalars.filter { set.contains($0) }
        if let business, own(gbb, business) { fromFile.append("graphify") }
        func given(_ x: JSONValue?) -> JSONValue? { isNull(x) ? nil : x }
        return MergedRepoSettings(
            builder: b.0, verifier: v.0, decider: d.0,
            requireCi: rc["requireCi"] != .bool(false), converge: rc["converge"]?.truthy ?? false,
            maxReverifies: given(rc["maxReverifies"]) ?? given(c["maxReverifies"]),
            maxRulings: given(rc["maxRulings"]) ?? given(c["maxRulings"]) ?? .number(4),
            graphify: (c["graphify"]?.truthy ?? false) && !(business.map { own(gbb, $0) && gbb?[$0] == .bool(false) } ?? false),
            fromFile: fromFile, dropped: dropped)
    }

    /// What a card freezes when it starts: only what came from the overrides file. Empty without a file.
    public static func freeze(_ cfg: JSONObject, _ repo: String, _ business: String?) -> JSONObject {
        let s = settingsFor(cfg, repo, business)
        var out: JSONObject = [:]
        for k in s.fromFile { out[k] = roles.contains(k) ? pickOnly(s.value(k)) : s.value(k) }
        let c = JSONValue.object(cfg)
        if case .array(let rs)? = c["fromFile"]?["fallback"], !rs.isEmpty {
            out["fallbacks"] = .object(Dictionary(uniqueKeysWithValues: rs.compactMap(\.string).map { ($0, c["fallback"]?[$0] ?? .null) }))
        }
        if own(c["fromFile"]?["added"], repo) { out["added"] = c["fromFile"]?["added"]?[repo] }
        return out
    }

    /// A card's repo settings: config.json as it is now (never the file's later changes), with what the card froze on top.
    public static func cardRc(_ cfg: JSONObject, _ repo: String, _ snap: JSONObject = [:]) -> JSONObject {
        let c = JSONValue.object(cfg)
        let base: JSONValue = snap["added"].map { .object([repo: $0]) }
            ?? ((c["configJson"]?.truthy ?? false) ? c["configJson"]?["repos"] : c["repos"]) ?? .object([:])
        var rc: JSONObject = own(base, repo) ? (base[repo]?.object ?? [:]) : [:]
        for r in roles where (snap[r]?.truthy ?? false) && (rc[r]?.truthy ?? false) { rc[r] = withPick(rc[r], snap[r]!) }
        if let b = rc["builder"], b.truthy, let v = rc["verifier"], v.truthy, provider(b) == provider(v) {
            rc["builder"] = base[repo]?["builder"]; rc["verifier"] = base[repo]?["verifier"]
        }
        for k in scalars where snap[k] != nil { rc[k] = snap[k] }
        let fb = (c["configJson"]?.truthy ?? false) ? c["configJson"]?["fallback"] : c["fallback"]
        rc["maxReverifies"] = isNull(rc["maxReverifies"]) ? c["maxReverifies"] : rc["maxReverifies"]
        rc["maxRulings"] = isNull(rc["maxRulings"]) ? (isNull(c["maxRulings"]) ? .number(4) : c["maxRulings"]) : rc["maxRulings"]
        rc["graphify"] = snap["graphify"] ?? .bool(true)
        if (fb?.truthy ?? false) || snap["fallbacks"] != nil {
            rc["fallbacks"] = .object((fb?.object ?? [:]).merging(snap["fallbacks"]?.object ?? [:]) { $1 })
        }
        return rc
    }
}
