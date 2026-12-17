import Foundation
import Testing
@testable import CherryCore

// CF-374: the Node dispatcher's per-business test file, listed as lane.test.mjs in node-tests.txt: a business with its own WIP,
// repo rules and a merge-on-green repo. Invented business Lane and repo org2/deals.

private let dealsPR = "https://github.com/org2/deals/pull/1"

private func lane(_ id: String, _ list: ListKind, dep: String = "none") -> BoardCard {
    BoardCard(id: id, list: list, title: "[Lane] \(id)", desc: "Type: build\nRepo: org2/deals · Path: x\nDepends on: \(dep)\n\n## Open questions\nnone")
}

private func laneWorld(_ cards: [BoardCard]) throws -> FlowWorld {
    let w = try FlowWorld(cards, start: noon.addingTimeInterval(-86400))
    w.gh.requiredChecks = []
    return w
}

@Suite struct DispatcherLaneTests {
    // Ported up to the verifier start. The verifier's PASS, the wait while the gate check is red and the merge commit once
    // every check is green are the verify and merge part (D25), which adds them to this test.
    @Test("N lane.test.mjs Lane card: To Do -> Ready -> Building -> Verifying -> waits while red -> merge commit once every check is green")
    func laneCardFlow() async throws {
        var w = try laneWorld([lane("k1", .toDo)])
        await w.tick(); await w.tick()
        #expect(w.list("k1") == .building)
        let builder = try #require(w.t3.starts.first)
        #expect(builder.project == "deals")
        #expect(builder.pick.provider == "claudeAgent")
        #expect(builder.prompt.contains("has nothing to do with the Alpha repos"))
        #expect(builder.prompt.contains("Use the sandbox account only."))
        w.reply("T1", "RESULT: PR \(dealsPR)"); await w.tick(); await w.tick()
        #expect(w.list("k1") == .verifying)
        let verifier = try #require(w.t3.starts.dropFirst().first)
        #expect(verifier.pick.provider == "codex")
        #expect(verifier.prompt.contains("you are the CI gate"))
        #expect(w.comments("k1").last?.hasPrefix("Dispatcher | No required CI check on aaaaaaa. Verifier started: T3 thread T2") == true)
        #expect(w.merges.isEmpty)
    }

    @Test("N lane.test.mjs Lane card waits in To Do until its dependency is Done")
    func waitsForDependency() async throws {
        #expect(DispatcherCore.depsOf("Depends on: D1 aB3dE5fG merged; D3 Hk2mPq9R merged") == ["aB3dE5fG", "Hk2mPq9R"])
        let dep = BoardCard(id: "aB3dE5fG", list: .verifying, title: "dependency")
        var w = try laneWorld([lane("k2", .toDo, dep: "D1 aB3dE5fG merged"), dep])
        await w.tick()
        #expect(w.list("k2") == .toDo)
        #expect(w.t3.starts.isEmpty)
        w.board.cards[1].list = .done
        await w.tick(); await w.tick()
        #expect(w.list("k2") == .building)
    }

    @Test("N lane.test.mjs Lane has its own WIP lane: a full Alpha lane does not block it, and Lane stops at its own limit")
    func ownWIPLane() async throws {
        let config = flowConfig()
        let alpha = (0..<config.businesses["Alpha"]!.wip).map { pilot("v\($0)", "[Alpha] v\($0)") }
        let lanes = (0...config.businesses["Lane"]!.wip).map { lane("w\($0)", .ready) }
        var w = try laneWorld(alpha + lanes)
        await w.tick()
        #expect(w.t3.starts.filter { $0.project != "deals" }.count == config.businesses["Alpha"]!.wip)
        #expect(w.t3.starts.filter { $0.project == "deals" }.count == config.businesses["Lane"]!.wip)
        #expect(w.list(lanes.last!.id) == .ready)
    }

    @Test("N lane.test.mjs Backlog Lane cards are never picked up")
    func backlogNeverPicked() async throws {
        var w = try laneWorld([lane("b1", .backlog)])
        await w.tick()
        #expect(w.t3.starts.isEmpty)
    }

    @Test("N lane.test.mjs ORG1 repos get no Lane rules and keep exactly the template prompt")
    func otherReposKeepTheTemplate() async throws {
        for (repo, rc) in flowConfig().repos where repo.hasPrefix("acme/") { #expect(rc.repoRules == nil, "\(repo)") }
        var w = try laneWorld([pilot("v1", "[Alpha] x")])
        await w.tick()
        #expect(w.t3.starts.count == 1)
        let prompt = try #require(w.t3.starts.first?.prompt)
        #expect(!prompt.contains("Lane") && !prompt.contains("Rules for this repo"))
        let template = try #require(DispatcherPrompts.defaultText(role: "builder"))
        #expect(prompt.hasSuffix(String(template.suffix(120))))
    }

    @Test("N lane.test.mjs ORG2/deals merges on green and uses two providers")
    func dealsMergesOnGreen() throws {
        let config = flowConfig()
        let rc = try #require(config.repos["org2/deals"])
        #expect(DispatcherCore.autoMergeAllowed("org2/deals", rc.rules, policy: config.autoMergePolicy))
        #expect(rc.mergeGate == "gate")
        #expect(rc.builder?.provider != rc.verifier?.provider)
    }
}
