import Foundation
import Testing
@testable import CherryCore

// One test per test of the Node dispatcher's overrides.test.mjs (29), with its title. The Node tests that drive the whole engine
// check here what the engine reads from the merge: what a card freezes when it starts (freeze) and the repo settings it runs with
// afterwards (cardRc). Names are invented, as in the Node file.

private func pick(_ provider: String, _ model: String, _ effort: String? = nil) -> JSONValue {
    var o: JSONObject = ["provider": .string(provider), "model": .string(model)]
    if let effort { o["effort"] = .string(effort) }
    return .object(o)
}
private let A = pick("claudeAgent", "model-a"), B = pick("codex", "model-b", "high"), C = pick("antigravity", "model-c")
private let ALPHA = "example-org/alpha-api", BETA = "example-org/beta-web"
private let GRAPH: JSONValue = ["script": "~/bin/graph-card.sh", "version": "1.2.3"]

private func with(_ v: JSONValue, _ extra: JSONObject) -> JSONValue { .object((v.object ?? [:]).merging(extra) { $1 }) }

/// A config.json as the dispatcher reads it, with two invented businesses (orchard, harbor) and two invented repos.
private func fileCfg(_ extra: JSONObject = [:]) -> JSONObject {
    var cfg: JSONObject = [
        "lists": ["todo": "To Do", "backlog": "Backlog", "ready": "Ready", "building": "Building", "verifying": "Verifying", "needsSergio": "Needs Robin", "done": "Done", "discarded": "Discarded"],
        "wip": ["orchard": 2, "harbor": 1], "vaults": ["orchard": "~/Vaults/Orchard"],
        "maxSendBacks": 2, "maxBlocked": 3, "maxCiFixes": 3, "maxReverifies": 3, "maxErrors": 3, "maxPhaseMinutes": 120, "ciWaitMinutes": 60,
        "maxDecisions": 3, "maxDiffLines": 400, "protectedPaths": [],
        "repos": [
            ALPHA: ["t3Project": "p-alpha", "baseBranch": "main", "level": "C", "autoMerge": false, "localPath": "~/dev/alpha-api",
                    "builder": C, "verifier": B, "decider": with(C, ["authority": "technical"])],
            BETA: ["t3Project": "p-beta", "baseBranch": "main", "level": "C", "autoMerge": false, "localPath": "~/dev/beta-web", "builder": B, "verifier": A],
        ],
    ]
    cfg.merge(extra) { $1 }
    return cfg
}
private func merged(_ o: JSONObject?, _ extra: JSONObject = [:]) -> (cfg: JSONObject, warns: [String]) {
    var logs: [String] = []
    let cfg = OverridesMerge.merge(fileCfg(extra), o.map { .object($0.merging(["version": 1]) { a, _ in a }) }) { logs.append($0) }
    return (cfg, logs)
}
private func count(_ warns: [String], _ pattern: String) -> Int { warns.filter { JSRegex(pattern).test($0) }.count }
private func settings(_ cfg: JSONObject, _ repo: String, _ b: String?) -> MergedRepoSettings { OverridesMerge.settingsFor(cfg, repo, b) }
private func t3(_ v: JSONValue?) -> T3Pick? {
    guard let p = v?["provider"]?.string, let m = v?["model"]?.string else { return nil }
    return T3Pick(provider: p, model: m, effort: v?["effort"]?.string)
}
private func temp() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ovr-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite struct DispatcherOverridesTests {
    // MARK: merge rules

    @Test("N overrides.test.mjs no overrides file leaves config.json exactly as it was") func noFile() {
        let (cfg, logs) = merged(nil)
        #expect(cfg == fileCfg()); #expect(logs.isEmpty)
        #expect(OverridesMerge.merge(fileCfg(), [:]) == fileCfg())
    }

    @Test("N overrides.test.mjs wip, vaults and fallback are merged over config.json; a business config.json does not have is ignored") func wipVaultsFallback() {
        let fb: JSONValue = ["waitMinutes": 15, "builder": [A], "verifier": [A], "decider": [A]]
        let (cfg, logs) = merged(["wip": ["orchard": 5, "meadow": 4], "vaults": ["harbor": "/Volumes/Data/Harbor"], "fallback": ["builder": [B, C]], "fallbackWaitMinutes": 40], ["fallback": fb])
        #expect(cfg["wip"] == ["orchard": 5, "harbor": 1])
        #expect(cfg["vaults"] == ["orchard": "~/Vaults/Orchard", "harbor": "/Volumes/Data/Harbor"])
        #expect(cfg["fallback"] == ["waitMinutes": 40, "builder": [B, C], "verifier": [A], "decider": [A]])
        #expect(count(logs, "meadow") == 1)
    }

    @Test("N overrides.test.mjs repo settings and picks go over the repo; the decider keeps its authority; a repo config.json does not have is ignored") func repoSettings() {
        let (cfg, _) = merged(["repos": [ALPHA: ["requireCi": false, "converge": true, "maxReverifies": 1, "maxRulings": 2, "builder": A, "decider": ["provider": "codex", "model": "model-d"]],
                                         "example-org/unknown": ["converge": true]]])
        let rc = cfg["repos"]![ALPHA]!
        #expect(rc["requireCi"] == false); #expect(rc["converge"] == true); #expect(rc["maxReverifies"] == 1); #expect(rc["maxRulings"] == 2)
        #expect(rc["builder"] == A); #expect(rc["verifier"] == B)
        #expect(rc["decider"] == ["provider": "codex", "model": "model-d", "authority": "technical"])
        #expect(cfg["repos"]!["example-org/unknown"] == nil)
        #expect(cfg["repos"]![BETA] == fileCfg()["repos"]![BETA])
    }

    @Test("N overrides.test.mjs a wrong type ignores that key with one log line; unknown keys are ignored; the rest still applies") func wrongTypes() {
        let (cfg, w) = merged(["wip": "lots", "future": ["x": 1], "vaults": ["orchard": 7], "repos": [ALPHA: ["maxRulings": "5", "converge": true, "colour": "red"]], "fallbackWaitMinutes": "soon"])
        #expect(cfg["wip"] == fileCfg()["wip"])
        #expect(cfg["vaults"]!["orchard"] == "~/Vaults/Orchard")
        #expect(cfg["repos"]![ALPHA]!["converge"] == true); #expect(cfg["repos"]![ALPHA]!["maxRulings"] == nil)
        #expect(cfg["future"] == nil); #expect(cfg["repos"]![ALPHA]!["colour"] == nil)
        #expect(w.count == 4, "\(w)")
        for k in ["wip", #"vaults\.orchard"#, "maxRulings", "fallbackWaitMinutes"] { #expect(count(w, k) == 1, "\(k)") }
    }

    @Test("N overrides.test.mjs a pick whose provider is unknown is ignored with a log line") func unknownProvider() {
        let mystery: JSONValue = ["provider": "mystery", "model": "m"]
        let (cfg, logs) = merged(["repos": [ALPHA: ["builder": mystery]], "businessModels": ["orchard": ["builder": mystery]], "fallback": ["verifier": [mystery, A]]],
                                 ["fallback": ["verifier": [C]]])
        #expect(cfg["repos"]![ALPHA]!["builder"] == C)
        #expect(cfg["fallback"]!["verifier"] == [A])
        #expect(settings(cfg, ALPHA, "orchard").builder == C)
        #expect(count(logs, "mystery") == 3)
    }

    @Test("N overrides.test.mjs an override that would put builder and verifier on one provider is ignored") func sameProvider() {
        let (cfg, logs) = merged(["repos": [ALPHA: ["builder": B]]])
        #expect(cfg["repos"]![ALPHA]!["builder"] == C)
        #expect(logs.count == 1)
    }

    @Test("N overrides.test.mjs unreadable or missing files: missing says nothing, bad JSON is ignored whole with one log line") func unreadable() throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        var logs: [String] = []
        #expect(OverridesMerge.read(dir.appendingPathComponent("none.json").path) { logs.append($0) } == nil)
        #expect(OverridesMerge.read(nil) { logs.append($0) } == nil)
        #expect(logs.isEmpty)
        try Data(#"{ "wip": { "orchard": 4 "#.utf8).write(to: dir.appendingPathComponent("bad.json"))
        #expect(OverridesMerge.read(dir.appendingPathComponent("bad.json").path) { logs.append($0) } == nil)
        try Data("[1,2]".utf8).write(to: dir.appendingPathComponent("list.json"))
        #expect(OverridesMerge.read(dir.appendingPathComponent("list.json").path) { logs.append($0) } == nil)
        #expect(logs.count == 2)
        try Data(#"{"version":1,"wip":{"orchard":4},"graphify":{}}"#.utf8).write(to: dir.appendingPathComponent("ok.json"))
        #expect(OverridesMerge.read(dir.appendingPathComponent("ok.json").path) == ["version": 1, "wip": ["orchard": 4], "graphify": [:]])
    }

    // MARK: graphify per business

    @Test("N overrides.test.mjs graphify: on for every business by default, off where the overrides say false") func graphifyDefault() {
        let (cfg, _) = merged(["graphify": ["harbor": false]], ["graphify": GRAPH])
        #expect(settings(cfg, ALPHA, "orchard").graphify == true)
        #expect(settings(cfg, ALPHA, "harbor").graphify == false)
        #expect(cfg["graphify"] == GRAPH)
    }

    @Test("N overrides.test.mjs graphify: true in the overrides without config.json's graphify object cannot run: off, logged once per business") func graphifyWithoutObject() {
        let (cfg, logs) = merged(["graphify": ["orchard": true, "harbor": true]])
        #expect(settings(cfg, ALPHA, "orchard").graphify == false)
        #expect(settings(cfg, ALPHA, "harbor").graphify == false)
        #expect(logs.filter { $0.contains("graphify") && $0.contains("orchard") }.count == 1)
        #expect(logs.filter { $0.contains("graphify") && $0.contains("harbor") }.count == 1)
        #expect(settings(merged(nil).cfg, ALPHA, "orchard").graphify == false, "no graphify object, no overrides: off as today")
    }

    // MARK: model picks

    @Test("N overrides.test.mjs a repo pick beats a business pick; a business pick beats config.json; a business pick onto the verifier's provider is ignored") func pickOrder() {
        let D = pick("claudeAgent", "model-d")
        let (cfg, _) = merged(["repos": [ALPHA: ["builder": A]],
                               "businessModels": ["orchard": ["builder": pick("antigravity", "model-z"), "decider": D], "harbor": ["builder": pick("claudeAgent", "model-y")]]])
        let alpha = settings(cfg, ALPHA, "orchard")
        #expect(alpha.builder == A, "repo override wins")
        #expect(alpha.decider == with(D, ["authority": "technical"]), "business decider, authority kept")
        #expect(settings(cfg, BETA, "orchard").builder == pick("antigravity", "model-z"), "business beats config.json")
        #expect(settings(cfg, BETA, "orchard").decider == .null, "no decider in config.json: a business pick does not add one")
        #expect(settings(cfg, BETA, "harbor").builder == B, "verifier of beta is claudeAgent: that builder pick is ignored")
    }

    @Test("N overrides.test.mjs maxRulings and maxReverifies: the repo's value first, then the global one") func limits() {
        let (cfg, _) = merged(["repos": [ALPHA: ["maxReverifies": 0, "maxRulings": 1]]], ["maxRulings": 6])
        #expect(settings(cfg, ALPHA, "orchard").maxReverifies == 0)
        #expect(settings(cfg, ALPHA, "orchard").maxRulings == 1)
        #expect(settings(cfg, BETA, "orchard").maxReverifies == 3)
        #expect(settings(cfg, BETA, "orchard").maxRulings == 6)
        #expect(settings(merged(nil).cfg, BETA, "orchard").maxRulings == 4, "the old default")
    }

    // MARK: restart signature

    @Test("N overrides.test.mjs the restart signature changes when the overrides file appears, changes or goes") func signatureAppears() throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("overrides.json").path
        let none = OverridesMerge.signature(file)
        #expect(OverridesMerge.signature(file) == none)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: file))
        let one = OverridesMerge.signature(file)
        #expect(one != none)
        try Data("{ }".utf8).write(to: URL(fileURLWithPath: file))
        #expect(OverridesMerge.signature(file) != one)
        try FileManager.default.removeItem(atPath: file)
        #expect(OverridesMerge.signature(file) == none)
        #expect(OverridesMerge.signature(nil) != "", "no overrides key: a value of its own")
    }

    // MARK: the engine: snapshot at start, every later decision reads it

    @Test("N overrides.test.mjs a card snapshots its settings when it starts; a change afterwards reaches only new cards") func snapshot() {
        let first = merged(["repos": [ALPHA: ["builder": A, "maxReverifies": 0, "maxRulings": 1, "requireCi": false]], "graphify": ["orchard": false]], ["graphify": GRAPH]).cfg
        let snap = OverridesMerge.freeze(first, ALPHA, "orchard")
        #expect(snap == ["builder": A, "graphify": false, "maxReverifies": 0, "maxRulings": 1, "requireCi": false], "only what the file set is frozen")
        #expect(t3(settings(first, ALPHA, "orchard").builder)?.provider == "claudeAgent")

        // Settings change; the dispatcher restarts with the new merge and the same state.
        let second = merged(["repos": [ALPHA: ["builder": pick("antigravity", "model-n"), "verifier": A, "maxReverifies": 5]], "graphify": ["orchard": true]], ["graphify": GRAPH]).cfg
        let c1 = OverridesMerge.cardRc(second, ALPHA, snap)
        #expect(t3(c1["verifier"])?.provider == "codex", "c1 keeps the verifier it started with")
        #expect(c1["graphify"] == false, "c1 keeps graphify off")
        #expect(c1["maxReverifies"] == 0, "c1 keeps its own maxReverifies")
        let c2 = OverridesMerge.freeze(second, ALPHA, "orchard")
        #expect(t3(c2["builder"])?.provider == "antigravity", "c2 gets the new builder")
        #expect(c2["graphify"] == true, "c2 gets graphify")
        #expect(c2["maxReverifies"] == 5)
    }

    @Test("N overrides.test.mjs a card that was running before the kit (no snapshot) uses the merged config, as today") func noSnapshot() {
        let cfg = merged(["repos": [ALPHA: ["verifier": A]]]).cfg
        #expect(t3(settings(cfg, ALPHA, "orchard").verifier)?.provider == "claudeAgent")
    }

    @Test("N overrides.test.mjs converge and requireCi come from the snapshot") func convergeFromSnapshot() {
        let snap = OverridesMerge.freeze(merged(["repos": [ALPHA: ["converge": true]]]).cfg, ALPHA, "orchard")
        #expect(snap["converge"] == true)
        #expect(OverridesMerge.cardRc(merged(nil).cfg, ALPHA, snap)["converge"] == true, "converge runs for c1 although config.json has no converge")
        #expect(OverridesMerge.cardRc(merged(nil).cfg, ALPHA, [:])["converge"] == nil)
    }

    @Test("N overrides.test.mjs the authors rule holds whatever the overrides say: a provider never reviews code it wrote") func authorsRule() async throws {
        let fb: JSONValue = ["waitMinutes": 15, "builder": [A, B], "verifier": [A, C, B], "decider": [A]]
        let cfg = merged(["repos": [ALPHA: ["verifier": A]]], ["fallback": fb]).cfg
        let rc = OverridesMerge.cardRc(cfg, ALPHA, OverridesMerge.freeze(cfg, ALPHA, "orchard"))
        let fallback = FallbackSettings(waitMinutes: 15, builder: [t3(A)!, t3(B)!], verifier: [t3(A)!, t3(C)!, t3(B)!], decider: [t3(A)!])
        let roles = ProviderRoles(builder: t3(rc["builder"])!, verifier: t3(rc["verifier"])!)
        #expect(roles.verifier.provider == "claudeAgent", "the override names claudeAgent")
        let p = DispatcherProviders(fallback: fallback, t3: FakeT3(), clock: FixedClock())
        var card = ProviderCard(builder: "T1", authors: ["antigravity", "claudeAgent"]) // the build moved to claudeAgent when antigravity ran out
        let v = try await p.reviewer(&card, roles)
        #expect(v?.provider == "codex", "neither author reviews, though the override names claudeAgent")
    }

    // MARK: part 2 additions: global models, fallback only over an existing one, version

    @Test("N overrides.test.mjs a file whose version is not 1 is ignored whole, with one log line") func version() {
        for o: JSONValue in [["version": 2, "wip": ["orchard": 9]], ["wip": ["orchard": 9]], ["version": "1", "wip": ["orchard": 9]]] {
            var logs: [String] = []
            #expect(OverridesMerge.merge(fileCfg(), o) { logs.append($0) } == fileCfg())
            #expect(logs.count == 1); #expect(logs.first?.contains("version") == true)
        }
    }

    @Test("N overrides.test.mjs fallback and fallbackWaitMinutes replace config.json's only when config.json has a fallback") func fallbackOnlyOverExisting() {
        let (cfg, logs) = merged(["fallback": ["builder": [A]], "fallbackWaitMinutes": 30])
        #expect(cfg["fallback"] == nil)
        #expect(count(logs, "fallback") == 2)
    }

    @Test("N overrides.test.mjs global models: repo pick > business pick > global pick > config.json") func globalOrder() {
        let G = pick("antigravity", "model-g"), Z = pick("codex", "model-z")
        let (cfg, logs) = merged(["models": ["builder": G, "decider": pick("codex", "model-gd")], "businessModels": ["harbor": ["builder": Z]], "repos": [ALPHA: ["builder": A]]])
        #expect(logs.isEmpty)
        #expect(settings(cfg, ALPHA, "orchard").builder == A, "repo pick wins")
        #expect(settings(cfg, ALPHA, "orchard").decider == ["provider": "codex", "model": "model-gd", "authority": "technical"], "global decider, authority kept")
        #expect(settings(cfg, BETA, "orchard").builder == G, "global pick beats config.json; no effort means no effort")
        #expect(settings(cfg, BETA, "orchard").decider == .null, "no decider in config.json: the global pick does not add one")
        #expect(settings(cfg, BETA, "harbor").builder == Z, "business beats global")
    }

    @Test("N overrides.test.mjs global models: unknown provider ignored; builder and verifier never on one provider") func globalSafety() {
        let (cfg, logs) = merged(["models": ["builder": ["provider": "mystery", "model": "m"], "verifier": C]])
        #expect(count(logs, "mystery") == 1)
        #expect(settings(cfg, BETA, "orchard").verifier == C)
        #expect(settings(cfg, ALPHA, "orchard").verifier == B, "alpha builds on antigravity: the global verifier pick would review its own provider, so it is not used there")
        #expect(settings(cfg, ALPHA, "orchard").builder == C)
        let both = merged(["models": ["builder": A, "verifier": A]])
        #expect(both.warns.count == 1)
        #expect(settings(both.cfg, BETA, "orchard").builder == B)
        #expect(settings(both.cfg, BETA, "orchard").verifier == A)
    }

    @Test("N overrides.test.mjs a card snapshots the global pick it started with") func snapshotGlobal() {
        let c1 = OverridesMerge.freeze(merged(["models": ["builder": A]]).cfg, ALPHA, "orchard")
        #expect(t3(c1["builder"])?.provider == "claudeAgent")
        let c2 = OverridesMerge.freeze(merged(["models": ["builder": pick("antigravity", "model-n")]]).cfg, ALPHA, "orchard")
        #expect(c1["builder"] == A)
        #expect(t3(c2["builder"])?.provider == "antigravity")
    }

    // MARK: review fixes

    @Test("N overrides.test.mjs never crashes on odd input: a repo with no picks, __proto__ / constructor / prototype keys") func oddInput() throws {
        var cfg = fileCfg()
        var repos = cfg["repos"]!.object!; repos["example-org/bare"] = ["t3Project": "p"]; cfg["repos"] = .object(repos)
        _ = OverridesMerge.merge(cfg, ["version": 1, "repos": ["example-org/bare": ["converge": true, "builder": A]]])
        #expect(settings(OverridesMerge.merge(cfg, ["version": 1, "models": ["builder": A]]), "example-org/bare", "orchard").builder == .null)
        let o = try JSONValue.parse(Data(#"{"version":1,"repos":{"__proto__":{"converge":true},"constructor":{"converge":true}},"wip":{"__proto__":5,"constructor":5,"toString":5},"businessModels":{"__proto__":{"builder":{"provider":"claudeAgent","model":"m"}}},"graphify":{"prototype":false}}"#.utf8))
        let m = merged(o.object!).cfg
        #expect(m["wip"] == fileCfg()["wip"])
        #expect(m["repos"]!.object!.keys.sorted() == [ALPHA, BETA])
        #expect(m["businessModels"] == nil); #expect(m["graphifyByBusiness"] == nil)
        #expect(settings(merged(nil).cfg, "toString", "orchard").builder == .null, "an inherited name is not a repo")
    }

    @Test("N overrides.test.mjs an empty fallback list is ignored with a warning") func emptyFallback() {
        let (cfg, logs) = merged(["fallback": ["builder": []]], ["fallback": ["builder": [A]]])
        #expect(cfg["fallback"]!["builder"] == [A])
        #expect(count(logs, #"fallback\.builder"#) == 1)
    }

    @Test("N overrides.test.mjs a dropped business or global pick is logged once per business at load, never per card") func droppedOnce() {
        let (cfg, logs) = merged(["businessModels": ["harbor": ["builder": pick("claudeAgent", "y")]]])
        #expect(logs == ["overrides: businessModels.harbor: builder and verifier would share a provider on \(BETA); those picks are not used there"])
        for _ in 0..<3 { #expect(settings(cfg, BETA, "harbor").builder == B) }
        let g = merged(["models": ["verifier": C]])
        #expect(g.warns == ["overrides: models: builder and verifier would share a provider on \(ALPHA); those picks are not used there"])
    }

    @Test("N overrides.test.mjs the restart signature follows the file's bytes, not its time or size") func signatureBytes() throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("o.json")
        func write(_ text: String, at seconds: Double) throws {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file.path)
        }
        try write(#"{"a":1}"#, at: 1000); let one = OverridesMerge.signature(file.path)
        try write(#"{"a":2}"#, at: 1000)
        #expect(OverridesMerge.signature(file.path) != one)
        try write(#"{"a":1}"#, at: 5000)
        #expect(OverridesMerge.signature(file.path) == one)
    }

    @Test("N overrides.test.mjs without an overrides file a running card follows config.json after a restart, as in step 8 (decider removed)") func noFileFollowsConfig() {
        #expect(OverridesMerge.freeze(merged(nil).cfg, ALPHA, "orchard") == [:])
        var c2 = fileCfg()
        var repos = c2["repos"]!.object!; var alpha = repos[ALPHA]!.object!; alpha["decider"] = nil; repos[ALPHA] = .object(alpha); c2["repos"] = .object(repos)
        #expect(OverridesMerge.cardRc(OverridesMerge.merge(c2, nil), ALPHA, [:])["decider"] == nil, "no decider: the card asks its owner")
    }

    @Test("N overrides.test.mjs config.json's decider authority and requireCi reach a running card; a picked decider keeps the live authority") func liveAuthority() {
        var c1 = fileCfg()
        var repos = c1["repos"]!.object!; var alpha = repos[ALPHA]!.object!
        alpha["decider"] = with(C, ["authority": "full"]); alpha["requireCi"] = false
        repos[ALPHA] = .object(alpha); c1["repos"] = .object(repos)
        let snap = OverridesMerge.freeze(OverridesMerge.merge(c1, ["version": 1, "repos": [ALPHA: ["decider": pick("codex", "model-d")]]]), ALPHA, "orchard")
        #expect(snap == ["decider": pick("codex", "model-d")])
        let live = OverridesMerge.merge(fileCfg(), nil) // authority back to technical, requireCi back on, no file
        let rc = OverridesMerge.cardRc(live, ALPHA, snap)
        #expect(t3(rc["decider"])?.provider == "codex", "the picked decider stays")
        #expect(rc["decider"]?["authority"] == "technical", "the authority is config.json's, now")
        #expect(rc["requireCi"] != false, "requireCi tightened in config.json: the card waits for CI")
    }

    @Test("N overrides.test.mjs fallback lists are frozen per card; providers use the card's lists") func fallbackFrozen() {
        let fb: JSONValue = ["waitMinutes": 15, "builder": [B], "verifier": [C], "decider": [A]]
        let c1 = OverridesMerge.freeze(OverridesMerge.merge(fileCfg(["fallback": fb]), ["version": 1, "fallback": ["builder": [A]]]), ALPHA, "orchard")
        #expect(c1 == ["fallbacks": ["builder": [A]]])
        let c2 = OverridesMerge.freeze(OverridesMerge.merge(fileCfg(["fallback": fb]), ["version": 1, "fallback": ["builder": [pick("antigravity", "model-n")]]]), ALPHA, "orchard")
        #expect(c1["fallbacks"]!["builder"] == [A])
        #expect(c2["fallbacks"]!["builder"] == [pick("antigravity", "model-n")])
        let p = DispatcherProviders(fallback: FallbackSettings(builder: [t3(B)!]), t3: FakeT3(), clock: FixedClock())
        #expect(p.pick(.builder, ProviderRoles(builder: t3(C)!, verifier: t3(B)!, fallbacks: FallbackSettings(builder: [t3(A)!])), banned: ["antigravity"]) == t3(A))
        #expect(p.pick(.builder, ProviderRoles(builder: t3(C)!, verifier: t3(B)!), banned: ["antigravity"]) == t3(B))
    }

    @Test("N overrides.test.mjs a file of empty sections, as the app writes it, changes nothing and logs nothing") func emptySections() {
        let (cfg, logs) = merged(["wip": [:], "graphify": [:], "vaults": [:], "repos": [:], "businessModels": [:], "fallback": [:]])
        #expect(logs.isEmpty)
        var rest = cfg; rest["configJson"] = nil; rest["fromFile"] = nil
        #expect(rest == fileCfg())
        for r in [ALPHA, BETA] { #expect(OverridesMerge.freeze(cfg, r, "orchard") == [:]) }
    }
}
