import Foundation
import Testing
@testable import CherryCore

// dispatcher.json: loading, the checks a reload runs, and migrate-config against Node's own merge (CF-368). Invented data.

private let fixtures = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/dispatcher")

/// A dispatcher.json a person could have written, with the keys the Node dispatcher needed and the Swift one ignores.
private func file(_ edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
    var o: [String: Any] = [
        "mode": "shadow", "owner": "Robin", "slots": 2, "slotMinutes": 30,
        "t3ctl": "~/bin/t3ctl", "keychain": ["service": "invented"], "boardId": "board-1", "store": ["kind": "cherry"],
        "businesses": [
            "orchard": ["titlePrefix": "[Orchard]", "wip": 2, "autoMerge": ["example-org/gamma-docs"]],
            "harbor": ["titlePattern": #"^\s*\[Harbou?rs?\]"#, "wip": 1],
        ],
        "lists": ["ready": "Ready", "needsSergio": "Needs Robin"],
        "maxSendBacks": 2, "maxDiffLines": 400, "protectedPaths": ["(^|/)migrations/"],
        "repos": [
            "example-org/alpha-api": ["t3Project": "p-alpha", "level": "C", "business": "orchard",
                                      "builder": ["provider": "antigravity", "model": "model-c"], "verifier": ["provider": "codex", "model": "model-b", "effort": "high"]],
            "example-org/gamma-docs": ["t3Project": "p-gamma", "level": "A", "autoMerge": true,
                                       "builder": ["provider": "claudeAgent", "model": "model-a"], "verifier": ["provider": "codex", "model": "model-b"]],
        ],
    ]
    edit(&o)
    return try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
}
private func repo(_ o: inout [String: Any], _ name: String, _ edit: (inout [String: Any]) -> Void) {
    var repos = o["repos"] as! [String: Any]; var r = repos[name] as! [String: Any]; edit(&r); repos[name] = r; o["repos"] = repos
}

@Suite struct DispatcherConfigTests {
    @Test("T17 dispatcher.json loads and ignores retired keys") func loads() throws {
        var logs: [String] = []
        let c = try DispatcherConfig.load(file(), log: { logs.append($0) }).get()
        #expect(c.mode == .shadow); #expect(c.owner == "Robin"); #expect(c.slots == 2); #expect(c.slotMinutes == 30)
        #expect(c.businesses["orchard"] == DispatcherBusinessConfig(titlePrefix: "[Orchard]", wip: 2, autoMerge: ["example-org/gamma-docs"]))
        #expect(c.businesses["harbor"]?.titlePattern == #"^\s*\[Harbou?rs?\]"#)
        #expect(c.repos["example-org/alpha-api"]?.business == "orchard")
        #expect(c.repos["example-org/gamma-docs"]?.level == .a)
        #expect(c.repos["example-org/alpha-api"]?.verifier == DispatcherPick(provider: "codex", model: "model-b", effort: "high"))
        #expect(c.maxSendBacks == 2); #expect(c.maxDiffLines == 400); #expect(c.protectedPaths == ["(^|/)migrations/"]); #expect(c.lists["ready"] == "Ready")
        #expect(logs == ["dispatcher.json: ignored retired keys t3ctl, keychain, boardId, store"])
        // The engine's title rules come from here, never from code.
        #expect(DispatcherCore.businessOf("[orchard] Plant", businesses: c.titleMatchers) == "orchard")
        #expect(DispatcherCore.businessOf("[Harbours] Dock", businesses: c.titleMatchers) == "harbor")
        #expect(DispatcherCore.autoMergeAllowed("example-org/gamma-docs", c.repos["example-org/gamma-docs"]!.rules, policy: c.autoMergePolicy))
        #expect(!DispatcherCore.autoMergeAllowed("example-org/alpha-api", DispatcherRepoRules(level: .a, autoMerge: true), policy: c.autoMergePolicy))
    }

    @Test("T17 a new install: mode off, 3 slots of 45 minutes, no retired keys to name") func defaults() throws {
        var logs: [String] = []
        let c = try DispatcherConfig.load(Data("{}".utf8), log: { logs.append($0) }).get()
        #expect(c.mode == .off); #expect(c.slots == 3); #expect(c.slotMinutes == 45); #expect(c.owner == nil)
        #expect(logs.isEmpty)
        var pi: [String] = []
        _ = DispatcherConfig.load(Data(#"{"pi34Verifier637": true, "pi34EcsReview": {}}"#.utf8), log: { pi.append($0) })
        #expect(pi == ["dispatcher.json: ignored retired keys pi34EcsReview, pi34Verifier637"])
    }

    enum BadEdit: String, CaseIterable, CustomTestStringConvertible {
        case brokenJSON = "broken JSON", placeholder = "SET_FROM_", sameProvider = "same provider", autoMerge = "autoMerge not allowed", unknownBusiness = "unknown business"
        var testDescription: String { rawValue }
        var data: Data {
            switch self {
            case .brokenJSON: return Data(String(decoding: file(), as: UTF8.self).dropLast(3).utf8)
            case .placeholder: return file { repo(&$0, "example-org/alpha-api") { $0["t3Project"] = "SET_FROM_T3_LIST" } }
            case .sameProvider: return file { repo(&$0, "example-org/alpha-api") { $0["verifier"] = ["provider": "antigravity", "model": "model-x"] } }
            case .autoMerge: return file { repo(&$0, "example-org/alpha-api") { $0["level"] = "A"; $0["autoMerge"] = true } }
            case .unknownBusiness: return file { repo(&$0, "example-org/alpha-api") { $0["business"] = "meadow" } }
            }
        }
        var reason: String {
            switch self {
            case .brokenJSON: "not valid JSON"
            case .placeholder: "SET_FROM_T3_LIST"
            case .sameProvider: "builder and verifier must use different providers"
            case .autoMerge: "autoMerge not allowed"
            case .unknownBusiness: "meadow"
            }
        }
    }

    @Test("T18 a bad edit keeps the old config", arguments: BadEdit.allCases) func badEdit(_ edit: BadEdit) {
        var loader = DispatcherConfigLoader()
        #expect(loader.reload(file()) { _ in })
        let good = loader.active
        var logs: [String] = []
        #expect(!loader.reload(edit.data) { logs.append($0) })
        #expect(loader.active == good, "the config before stays active")
        let rejected = logs.filter { $0.hasPrefix("config rejected: ") }
        #expect(rejected.count == 1, "\(logs)")
        #expect(rejected.first?.contains(edit.reason) == true, "\(rejected)")
    }

    @Test("T19 migrate-config matches Node's merge") func migrate() throws {
        let config = try Data(contentsOf: fixtures.appendingPathComponent("config-in.json"))
        let overrides = try Data(contentsOf: fixtures.appendingPathComponent("overrides-in.json"))
        let expected = try JSONValue.parse(Data(contentsOf: fixtures.appendingPathComponent("settings-expected.json"))).object!
        let migrated = try migrateConfig(config: config, overrides: overrides)
        // Through the file and back, as the dispatcher will read it.
        var logs: [String] = []
        let c = try DispatcherConfig.load(migrated.config.fileData(), log: { logs.append($0) }).get()
        #expect(logs.isEmpty, "the written file has no retired keys")
        #expect(Set(c.repos.keys) == Set(expected.keys))
        var compared = 0
        for (repo, byBusiness) in expected {
            for (business, want) in byBusiness.object! {
                #expect(c.settings(repo: repo, business: business).effective == want, "\(repo) \(business)")
                compared += 1
            }
        }
        #expect(compared == 15)
        // The rest of the schema: businesses from wip and added, the owner from the lists, retired keys gone, mode off.
        #expect(c.businesses.keys.sorted() == ["Glass Meadow", "harbor", "orchard"])
        #expect(c.businesses["orchard"] == DispatcherBusinessConfig(titlePrefix: "[orchard]", wip: 3, autoMerge: ["example-org/gamma-docs"]))
        #expect(c.repos["example-org/meadow-app"]?.business == "Glass Meadow")
        #expect(c.repos["example-org/alpha-api"]?.pinned == ["builder"])
        #expect(c.owner == "Robin"); #expect(c.mode == .off)
        #expect(c.vaults == ["orchard": "~/Vaults/Orchard", "harbor": "/Volumes/Data/Harbor"])
        #expect(c.fallback?.waitMinutes == 20)
        #expect(migrated.notes.contains("dropped retired keys boardId, keychain, pi34Verifier, store, t3ctl"))
        #expect(migrated.notes.contains { $0.hasPrefix("example-org/delta-site merges by itself") })
        #expect(migrated.notes.contains("overrides: wip.meadow: no such business in config.json; ignored"))
    }

    @Test("T19 core.mjs's fixed title regexes become businesses' titlePattern") func titlePatterns() throws {
        let core = #"""
        const OLD = { orchard: /^\s*\[Orchards?\]/i, harbor: /^\s*\[Harbo(u)?r\]/i };
        export const BUSINESSES = Object.keys(OLD);
        """#
        let patterns = nodeTitlePatterns(core: core)
        #expect(patterns == ["orchard": #"^\s*\[Orchards?\]"#, "harbor": #"^\s*\[Harbo(u)?r\]"#])
        let config = try Data(contentsOf: fixtures.appendingPathComponent("config-in.json"))
        let c = try migrateConfig(config: config, overrides: nil, titlePatterns: patterns).config
        #expect(c.businesses["orchard"]?.titlePattern == #"^\s*\[Orchards?\]"#); #expect(c.businesses["orchard"]?.titlePrefix == nil)
        #expect(DispatcherCore.businessOf("[Harbour] Dock", businesses: c.titleMatchers) == "harbor")
        #expect(DispatcherCore.businessOf("[Orchards] Plant", businesses: c.titleMatchers) == "orchard")
    }
}
