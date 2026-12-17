import Foundation
import Testing
@testable import CherryCore

// CF-374: the Node dispatcher's featurebase.test.mjs (CF-336): a PR into a feature branch closes its card once it shows merged.
// Invented repo acme/web, fake GitHub, fixed clock.

private let webPR = "https://github.com/acme/web/pull/7"

private func webConfig() -> DispatcherConfig {
    var c = flowConfig()
    var web = c.repos["acme/pilot"]!
    web.localPath = "~/dev/acme-web"
    web.level = .b; web.autoMerge = false
    c.repos["acme/web"] = web
    c.graphify = nil
    c.vaults = [:]
    return c
}

private func web(_ id: String, extra: String = "", list: ListKind = .ready) -> BoardCard {
    BoardCard(id: id, list: list, title: "[Alpha] Web — X", desc: "Type: build\nRepo: acme/web · Path: src\n\(extra)## Goal\nx")
}

/// Builder reports a PR into feature/x: the card asks the owner and is never reviewed.
private func toWrongBase(_ w: inout FlowWorld, _ id: String = "c1") async {
    w.gh.info.baseRef = "feature/x"
    await w.tick(); w.reply("T1", "RESULT: PR \(webPR)"); await w.tick(); await w.tick()
    #expect(w.list(id) == .needsYou)
    #expect(w.comments(id).last?.hasPrefix("Dispatcher | Pat ask: \(webPR) targets feature/x, not main. Not reviewing or merging it.") == true)
}

@Suite struct DispatcherFeaturebaseTests {
    @Test("N featurebase.test.mjs CF-336 PR into feature/x shows MERGED: the card is Done without a comment from the owner and its dependent is freed")
    func mergedFeaturePRClosesCard() async throws {
        var w = try FlowWorld([web("CF-901"), web("CF-902", extra: "Depends on: X1 CF-901 merged\n", list: .toDo)], config: webConfig())
        await toWrongBase(&w, "CF-901")
        w.clock.advance(5); await w.tick()
        #expect(w.list("CF-902") == .toDo) // still waiting while the PR is open
        let asked = w.comments("CF-901").count
        w.gh.info.state = "MERGED"; w.clock.advance(5)
        await w.tick()
        #expect(w.list("CF-901") == .done)
        #expect(w.record("CF-901")?.phase == .done)
        #expect(w.merges.isEmpty)
        #expect(w.comments("CF-901").count == asked + 1)
        #expect(w.comments("CF-901").last?.contains("PR merged: \(webPR) (into feature/x)") == true)
        w.clock.advance(5)
        await w.tick()
        #expect(w.list("CF-902") != .toDo)
        #expect(w.comments("CF-902").joined(separator: "\n").contains("Ready: no open questions, dependencies Done (CF-901)"))
    }

    @Test("N featurebase.test.mjs CF-336 PR into feature/x still open: the card stays in Needs the owner with the same ask and is never merged")
    func openFeaturePRWaits() async throws {
        var w = try FlowWorld([web("c1")], config: webConfig())
        await toWrongBase(&w)
        let asked = w.comments("c1").count
        for _ in 0..<3 { w.clock.advance(30); await w.tick() }
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.phase == .asking)
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.verifier == nil)
        #expect(w.comments("c1").count == asked)
    }

    @Test("N featurebase.test.mjs CF-336 a card asked before the change (no baseWatch) also closes once its feature PR is MERGED")
    func askTextFindsOldCards() async throws {
        var w = try FlowWorld([web("c1")], config: webConfig())
        await toWrongBase(&w)
        w.engine.state.cards["c1"]?.resume?.baseWatch = nil
        w.gh.info.state = "MERGED"; w.clock.advance(5)
        await w.tick()
        #expect(w.list("c1") == .done)
        #expect(w.merges.isEmpty)
    }

    @Test("N featurebase.test.mjs CF-336 PR into main: same flow as before, a MERGED state is not read while asking for something else")
    func otherAsksIgnoreMerged() async throws {
        var w = try FlowWorld([web("c1")], config: webConfig())
        await w.tick(); w.reply("T1", "RESULT: QUESTION: per line or per invoice?"); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.phase == .asking)
        w.gh.info.state = "MERGED"; w.clock.advance(5); await w.tick()
        #expect(w.list("c1") == .needsYou)
        #expect(w.record("c1")?.phase == .asking)
    }

    @Test("N featurebase.test.mjs CF-336 PR into main: verified and merged by the dispatcher as before")
    func mainPRIsVerified() async throws {
        var w = try FlowWorld([web("c1")], config: webConfig())
        await w.tick(); w.reply("T1", "RESULT: PR \(webPR)"); await w.tick()
        #expect(w.list("c1") == .verifying)
        #expect(w.record("c1")?.phase == .ci)
        await w.tick()
        #expect(w.record("c1")?.phase == .verifying)
    }
}
