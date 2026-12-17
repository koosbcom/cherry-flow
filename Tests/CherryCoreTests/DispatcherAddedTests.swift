import Foundation
import Testing
@testable import CherryCore

// CF-380: one test per test of the Node dispatcher's added.test.mjs (14): businesses and repos Add project… registered in the
// overrides file's `added` section. The merge tests run OverridesMerge as the overrides tests do; the engine tests turn the
// merged files into dispatcher.json with migrateConfig, as a migration does, and run the engine on the fakes of FlowWorld.
// Every name is invented.
//
// One difference from Node: dispatcher.json has no "added" marker, so a repo without `business` serves every business. Node
// refused an added business's card on a config.json repo; here that holds for a repo that names its own business.

private func pick(_ provider: String, _ model: String, _ effort: String? = nil) -> JSONValue {
    var o: JSONObject = ["provider": .string(provider), "model": .string(model)]
    if let effort { o["effort"] = .string(effort) }
    return .object(o)
}
private let A = pick("claudeAgent", "model-a"), B = pick("codex", "model-b", "high"), C = pick("antigravity", "model-c")
private let ALPHA = "example-org/alpha-api", GLASS = "example-org/glass-app"
private func with(_ v: JSONValue, _ extra: JSONObject) -> JSONValue { .object((v.object ?? [:]).merging(extra) { $1 }) }

private func fileCfg(_ extra: JSONObject = [:]) -> JSONObject {
    var cfg: JSONObject = [
        "lists": ["todo": "To Do", "backlog": "Backlog", "ready": "Ready", "building": "Building", "verifying": "Verifying", "needsSergio": "Needs Robin", "done": "Done", "discarded": "Discarded"],
        "wip": ["orchard": 2, "harbor": 1],
        "maxSendBacks": 2, "maxBlocked": 3, "maxCiFixes": 3, "maxReverifies": 3, "maxErrors": 3, "maxPhaseMinutes": 120, "ciWaitMinutes": 60,
        "maxDecisions": 3, "maxDiffLines": 400, "protectedPaths": [],
        "repos": [ALPHA: ["t3Project": "p-alpha", "baseBranch": "main", "level": "C", "autoMerge": false, "worktree": .null, "localPath": "~/dev/alpha-api",
                          "builder": C, "verifier": B, "decider": with(C, ["authority": "technical"])]],
    ]
    cfg.merge(extra) { $1 }
    return cfg
}
/// One added repo as Cherry Flow's JSONEncoder writes it: sorted keys, nil fields left out.
private func glass(_ extra: JSONObject = [:]) -> JSONValue {
    var r: JSONObject = ["authority": "technical", "autoMerge": false, "baseBranch": "main", "builder": C, "business": "glass orchard", "converge": true, "level": "C",
                         "localPath": "~/dev/glass-app", "requireCi": true, "t3Project": "p-glass", "verifier": B]
    r.merge(extra) { $1 }
    return .object(r)
}
private func added(_ repos: JSONObject = [GLASS: glass()], _ businesses: JSONObject = ["glass orchard": 2]) -> JSONObject {
    ["version": 1, "added": ["businesses": .object(businesses), "repos": .object(repos)]]
}
private func merged(_ o: JSONObject?, _ extra: JSONObject = [:]) -> (cfg: JSONObject, warns: [String]) {
    var logs: [String] = []
    let cfg = OverridesMerge.merge(fileCfg(extra), o.map(JSONValue.object)) { logs.append($0) }
    return (cfg, logs)
}
private func repo(_ cfg: JSONObject, _ r: String) -> JSONValue? { cfg["repos"]?[r] }

/// dispatcher.json made from config.json and an overrides file, as migrate-config makes it.
private func dispatcherJSON(_ o: JSONObject?, _ extra: JSONObject = [:]) throws -> DispatcherConfig {
    let data = try JSONEncoder().encode(JSONValue.object(fileCfg(extra)))
    let over = try o.map { try JSONEncoder().encode(JSONValue.object($0)) }
    return try migrateConfig(config: data, overrides: over, mode: .live).config
}
private func card(_ id: String, _ business: String = "Glass Orchard", _ repo: String = GLASS, list: ListKind = .ready) -> BoardCard {
    BoardCard(id: id, list: list, title: "[\(business)] Invented task \(id)", desc: "Type: build\nRepo: \(repo)\n## Goal\nx")
}
private func started(_ w: FlowWorld, _ title: String) -> T3Start? { w.t3.starts.first { $0.title == title } }

extension FlowWorld {
    /// The dispatcher restarts with another dispatcher.json; the board, T3 and the saved state stay.
    mutating func restart(_ config: DispatcherConfig) throws {
        let sink = sink
        engine = try DispatcherEngine(board: board, t3: t3, gh: gh, access: access, config: config, state: store,
                                      prompts: DispatcherPromptBook(), clock: clock, log: { sink.add($0) })
    }
}

@Suite struct DispatcherAddedTests {
    // MARK: businessOf

    @Test("N added.test.mjs businessOf: today's three behave as before (default list), and the same with the merged wip's keys")
    func businessOfDefaults() {
        // The three fixed businesses carry title patterns that take a plural, as core.mjs's did; added ones are plain names.
        let three = ["orchard", "harbor", "meadow"].map { DispatcherBusiness($0, pattern: #"^\s*\[\s*"# + $0 + #"s?\s*\]"#) }
        let more = three + [DispatcherBusiness("glass orchard"), DispatcherBusiness("team")]
        func cap(_ b: String) -> String { b.prefix(1).uppercased() + b.dropFirst() }
        let titles = ["orchard", "harbor", "meadow"].flatMap { b in
            ["[\(cap(b))] x", "  [\(b.uppercased())]x", "[\(cap(b))s] x", "[\(cap(b).dropLast())] x", "[ \(cap(b))] x", "\(cap(b)) x", "x [\(cap(b))] y", "[\(cap(b))][Team] x"]
        }
        for t in titles + ["[Team] x", ""] {
            let old = DispatcherCore.businessOf(t, businesses: three)
            #expect(DispatcherCore.businessOf(t, businesses: more) == (old ?? (t == "[Team] x" ? "team" : nil)), "\(t)")
        }
        for b in ["orchard", "harbor", "meadow"] { #expect(DispatcherCore.businessOf("[\(cap(b))] x", businesses: three) == b) }
    }

    @Test("N added.test.mjs businessOf: any other business by the exact [Name], case-insensitive, whitespace collapsed, no plural")
    func businessOfPlain() {
        let list = ["orchard", "glass orchard", "harbor"].map { DispatcherBusiness($0) }
        #expect(DispatcherCore.businessOf("[Glass Orchard] Add a page", businesses: list) == "glass orchard")
        #expect(DispatcherCore.businessOf("[GLASS   ORCHARD]Add a page", businesses: list) == "glass orchard")
        #expect(DispatcherCore.businessOf("[ Glass Orchard ] x", businesses: list) == "glass orchard")
        #expect(DispatcherCore.businessOf("[Glass Orchards] x", businesses: list) == nil, "no plural rule")
        #expect(DispatcherCore.businessOf("[Orchards] x", businesses: list) == nil)
        #expect(DispatcherCore.businessOf("[Glass] x", businesses: list) == nil)
        #expect(DispatcherCore.businessOf("[Meadow] x", businesses: list) == nil, "a business not in the list is not matched")
        #expect(DispatcherCore.businessOf("[Harbor] x", businesses: [DispatcherBusiness("Harbor")]) == "Harbor", "the list's own key is returned")
    }

    // MARK: merge

    @Test("N added.test.mjs an added business and repo are merged; the repo entry has only the known fields, worktree null when left out")
    func mergedEntry() {
        let (cfg, warns) = merged(added([GLASS: glass(["mergeOnGreen": true, "protectedPaths": [], "repoRules": "- Stay in this repo.", "verifierRules": "- Check the page.", "decider": A])]))
        #expect(warns.isEmpty, "\(warns)")
        #expect(cfg["wip"] == ["orchard": 2, "harbor": 1, "glass orchard": 2])
        #expect(repo(cfg, GLASS) == ["t3Project": "p-glass", "localPath": "~/dev/glass-app", "baseBranch": "main", "level": "C", "autoMerge": false, "worktree": .null,
                                     "converge": true, "requireCi": true, "builder": C, "verifier": B, "decider": with(A, ["authority": "technical"]),
                                     "business": "glass orchard", "repoRules": "- Stay in this repo.", "verifierRules": "- Check the page."])
        #expect(repo(cfg, ALPHA) == fileCfg()["repos"]?[ALPHA])
        #expect(cfg["configJson"]?["repos"]?[GLASS] == nil, "config.json's own repos stay apart")
        let two = merged(added([GLASS: glass(["worktree": "main", "requireCi": false, "converge": false, "business": " Glass  Orchard"])])).cfg
        #expect(repo(two, GLASS)?["worktree"] == "main")
        #expect(repo(two, GLASS)?["requireCi"] == false)
        #expect(repo(two, GLASS)?["converge"] == false)
        #expect(repo(two, GLASS)?["decider"] == nil, "no decider when the app left it out")
        #expect(repo(two, GLASS)?["business"] == "glass orchard", "the repo's business resolves to the key")
        let three = merged(added([GLASS: glass(["worktree": "", "builder": with(C, ["effort": "xhigh"])])])).cfg
        #expect(repo(three, GLASS)?["worktree"] == .null, "an empty worktree is null")
        #expect(repo(three, GLASS)?["builder"] == with(C, ["effort": "xhigh"]))
    }

    @Test("N added.test.mjs config.json wins on a clash: its business and repo are kept, one log line each")
    func configWins() {
        let (cfg, warns) = merged(added([ALPHA: glass(["business": "orchard", "t3Project": "p-other"])], ["orchard": 9, "Harbor": 5]))
        #expect(cfg["wip"] == ["orchard": 2, "harbor": 1])
        #expect(repo(cfg, ALPHA) == fileCfg()["repos"]?[ALPHA])
        #expect(warns.count == 3, "\(warns)")
        for k in ["orchard", "Harbor", "alpha-api"] { #expect(warns.filter { $0.contains(k) }.count == 1, "\(k)") }
    }

    @Test("N added.test.mjs a repo clash ignores case and covers paths: config.json's repos win, case twins are both refused")
    func repoClash() {
        let twin = "example-org/Twin-App"
        let (cfg, warns) = merged(added(["Example-Org/Alpha-API": glass(["t3Project": "p-evil"]), twin: glass(), twin.lowercased(): glass(),
                                         "example-org/same-path": glass(["localPath": "~/dev/alpha-api", "t3Project": "p-x"]),
                                         "example-org/same-t3": glass(["localPath": "~/dev/other", "t3Project": "p-alpha"]), GLASS: glass()]))
        #expect((cfg["repos"]?.object ?? [:]).keys.sorted() == [ALPHA, GLASS].sorted())
        #expect(repo(cfg, ALPHA) == fileCfg()["repos"]?[ALPHA])
        #expect(warns.count == 5, "\(warns)")
    }

    @Test("N added.test.mjs added businesses: names are trimmed and collapsed; equal, plural or singular of a known one, duplicates, empty or WIP outside 1..5 are refused")
    func addedBusinesses() {
        let (cfg, warns) = merged(["version": 1, "added": ["repos": [:], "businesses": ["  Meadow   Lane ": 1, "orchards": 2, "Harbor": 1, " orchard": 1, "glass orchard": 3,
                                                                                       "glass orchards": 1, "pond": 1, "Pond": 1, "  ": 1, "zero": 0, "six": 6, "five": 5]]])
        #expect(cfg["wip"] == ["orchard": 2, "harbor": 1, "Meadow Lane": 1, "glass orchard": 3, "five": 5])
        #expect(warns.count == 9, "\(warns)")
        var o = added(); o["wip"] = ["glass orchard": 8, "orchard": 8]
        let (c2, w2) = merged(o)
        #expect(c2["wip"]?["glass orchard"] == 2, "the step 9 wip cannot lift an added business above 5")
        #expect(c2["wip"]?["orchard"] == 8)
        #expect(w2.count == 1, "\(w2)")
    }

    @Test("N added.test.mjs each refused repo is ignored with one log line; the rest still merges; nothing throws")
    func refusedRepos() {
        func without(_ k: String) -> JSONValue { var r = glass().object!; r[k] = nil; return .object(r) }
        let bad: JSONObject = [
            "example-org/level-b": glass(["level": "B"]),
            "example-org/auto": glass(["autoMerge": true]),
            "example-org/no-auto": without("autoMerge"),
            "example-org/same": glass(["builder": B, "verifier": pick("codex", "model-x")]),
            "example-org/mystery-b": glass(["builder": pick("mystery", "m")]),
            "example-org/mystery-d": glass(["decider": pick("mystery", "m")]),
            "example-org/no-t3": glass(["t3Project": ""]),
            "example-org/no-path": without("localPath"),
            "example-org/no-base": glass(["baseBranch": 5]),
            "example-org/stranger": glass(["business": "meadow"]),
            "example-org/placeholder": glass(["t3Project": "SET_FROM_T3"]),
            "example-org/rules": glass(["repoRules": ["x"]]),
            "example-org/full": glass(["authority": "full"]),
            "example-org/full-d": glass(["decider": A, "authority": "lenient"]),
            "example-org/effort": glass(["verifier": with(B, ["effort": "huge"])]),
            "example-org/effort-empty": glass(["builder": with(C, ["effort": ""])]),
            "example-org/relative": glass(["localPath": "dev/glass-app"]),
            "example-org/..": glass(),
            "../glass-app": glass(),
            "example-org/glass.git": glass(),
            "example-org/not-object": "yes",
            "no-slash": glass(),
            "a/b/c": glass(),
            "has space/x": glass(),
        ]
        var all = bad; all[GLASS] = glass()
        let (cfg, warns) = merged(added(all))
        for r in bad.keys { #expect(repo(cfg, r) == nil, "\(r)") }
        #expect(repo(cfg, GLASS) != nil, "the good one is merged")
        #expect(warns.count == bad.count, "\(warns)")
        for r in bad.keys { #expect(warns.filter { $0.contains("added.repos.\(r):") || $0.contains("added.repos.\(r) ") }.count == 1, "\(r)") }
    }

    @Test("N added.test.mjs odd shapes: __proto__ keys, wrong types, a bad wip; never throws, never pollutes")
    func oddShapes() throws {
        let o = try #require(try JSONValue.parse(Data(#"{"version":1,"added":{"businesses":{"__proto__":3,"constructor":2,"glass orchard":"two","bracket]":1,"":1},"repos":{"__proto__":{"level":"C"},"constructor":{"level":"C"}}}}"#.utf8)).object)
        let (cfg, warns) = merged(o)
        #expect(cfg["wip"] == fileCfg()["wip"])
        #expect((cfg["repos"]?.object ?? [:]).keys.sorted() == [ALPHA])
        #expect(warns.count == 7, "\(warns)")
        for k in ["__proto__", "constructor"] { #expect(warns.filter { $0.contains("added.repos.\(k)") }.count == 1, "\(k)") }
        for a: JSONValue in ["x", [], ["businesses": [], "repos": "y"], ["businesses": .null, "repos": .null]] {
            _ = OverridesMerge.merge(fileCfg(), .object(["version": 1, "added": a]))
        }
        #expect(merged(["version": 1, "added": ["businesses": [], "repos": "y"]]).warns.count == 2)
    }

    @Test("N added.test.mjs an added business and repo take the step 9 sections like config.json's own")
    func step9Sections() {
        var o = added()
        o["wip"] = ["glass orchard": 4]; o["vaults"] = ["glass orchard": "~/Vaults/Glass"]; o["repos"] = [GLASS: ["maxRulings": 1, "builder": A]]
        let (cfg, warns) = merged(o)
        #expect(warns.isEmpty, "\(warns)")
        #expect(cfg["wip"]?["glass orchard"] == 4)
        #expect(cfg["vaults"]?["glass orchard"] == "~/Vaults/Glass")
        #expect(repo(cfg, GLASS)?["maxRulings"] == 1)
        #expect(repo(cfg, GLASS)?["builder"] == A)
        let snap = OverridesMerge.freeze(cfg, GLASS, "glass orchard")
        #expect(snap["builder"] == A)
        #expect(snap["maxRulings"] == 1)
        #expect(snap["added"]?["builder"] == C, "the frozen repo entry is the added one, under the file's repo settings")
    }

    @Test("N added.test.mjs without an added section nothing changes and nothing new is frozen")
    func noAdded() {
        let (cfg, warns) = merged(["version": 1, "wip": ["orchard": 3]])
        #expect(warns.isEmpty)
        #expect((cfg["repos"]?.object ?? [:]).keys.sorted() == [ALPHA])
        #expect(OverridesMerge.freeze(cfg, ALPHA, "orchard")["added"] == nil)
        #expect(OverridesMerge.merge(fileCfg(), nil) == fileCfg())
    }

    // MARK: The engine, on dispatcher.json made from the files

    @Test("N added.test.mjs a [Glass Orchard] card on the added repo is claimed and built there, with the repo's rules")
    func addedRepoBuilds() async throws {
        let config = try dispatcherJSON(added([GLASS: glass(["repoRules": "- Never touch the orchard repo.", "verifierRules": "- Check the glass page."])]))
        var w = try FlowWorld([card("g1"), card("g2", "glass  orchard"), card("g3"), card("o1", "Orchard", ALPHA)], config: config)
        await w.tick()
        let b = try #require(started(w, "DSP g1 build"))
        #expect(b.project == "p-glass")
        #expect(b.pick.provider == "antigravity")
        // dispatcher.json cannot hold a null worktree, so the thread starts on the base branch, as on every Swift repo.
        #expect(b.worktree == "main")
        #expect(b.prompt.contains("Never touch the orchard repo"))
        #expect(w.record("g1")?.business == "glass orchard")
        #expect(w.record("g1")?.repo == GLASS)
        #expect(started(w, "DSP g2 build") != nil, "case and spaces")
        #expect(started(w, "DSP g3 build") == nil, "WIP 2 for the added business")
        #expect(started(w, "DSP o1 build") != nil, "config.json's business still runs")
        w.reply("T1", "RESULT: PR https://github.com/\(GLASS)/pull/7")
        await w.tick(); await w.tick()
        let v = try #require(started(w, "DSP g1 verify"))
        #expect(v.pick.provider == "codex")
        #expect(v.project == "p-glass")
        #expect(v.prompt.contains("Check the glass page"))
    }

    @Test("N added.test.mjs cards stay with their repo's business: no cross-business claims either way")
    func noCrossClaims() async throws {
        // ALPHA names its business here: see the note at the top of the file.
        var alpha = fileCfg()["repos"]![ALPHA]!.object!; alpha["business"] = "orchard"
        let extra = "example-org/orchard-extra"
        let config = try dispatcherJSON(added([GLASS: glass(), extra: glass(["business": "orchard", "t3Project": "p-extra", "localPath": "~/dev/orchard-extra"])]),
                                        ["repos": [ALPHA: .object(alpha)]])
        var w = try FlowWorld([card("x1", "Orchard", GLASS), card("x2", "Glass Orchard", ALPHA), card("x3", "Orchard", extra), card("x4", "Glass Orchard", extra),
                               card("x5", "Orchard", GLASS, list: .toDo)], config: config)
        await w.tick()
        #expect(started(w, "DSP x1 build") == nil, "a config.json business on an added repo of another business")
        #expect(started(w, "DSP x2 build") == nil, "an added business on a config.json repo")
        #expect(started(w, "DSP x3 build")?.project == "p-extra", "an added repo of a config.json business takes that business's cards")
        #expect(started(w, "DSP x4 build") == nil, "an added business on another business's added repo")
        #expect(started(w, "DSP x5 groom") == nil)
        #expect(w.engine.state.groom["x5"] == nil, "not groomed either")
    }

    @Test("N added.test.mjs without the added section a card of that business or repo is not claimed")
    func notClaimed() async throws {
        var w = try FlowWorld([card("g1"), card("g2", "Glass Orchard", ALPHA), card("g3", "Orchard", GLASS)], config: try dispatcherJSON(["version": 1]))
        await w.tick()
        #expect(w.t3.starts.isEmpty)
    }

    @Test("N added.test.mjs a removed added repo: the running card keeps its frozen repo; new cards of it are not claimed")
    func removedRepo() async throws {
        var w = try FlowWorld([card("g1")], config: try dispatcherJSON(added()))
        await w.tick()
        #expect(w.record("g1")?.settings["added"]?["t3Project"] == "p-glass")
        try w.restart(try dispatcherJSON(["version": 1])) // Stop building: the app rewrote the file without `added`
        w.board.cards.append(card("g2"))
        w.reply("T1", "RESULT: PR https://github.com/\(GLASS)/pull/7")
        await w.tick(); await w.tick()
        #expect(w.record("g1")?.phase == .verifying)
        let v = try #require(started(w, "DSP g1 verify"))
        #expect(v.project == "p-glass")
        #expect(v.pick.provider == "codex")
        #expect(w.record("g2") == nil)
        #expect(started(w, "DSP g2 build") == nil)
        // The file changes the repo instead: the running card keeps what it started with.
        try w.restart(try dispatcherJSON(added([GLASS: glass(["t3Project": "p-moved", "verifier": A])])))
        await w.tick()
        #expect(started(w, "DSP g2 build")?.project == "p-moved", "g2, waiting in Ready, is claimed again with the new entry")
        #expect(w.record("g1")?.settings["added"]?["t3Project"] == "p-glass")
    }
}
