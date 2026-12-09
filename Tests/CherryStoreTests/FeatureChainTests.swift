import Foundation
import Testing
import CherryCore
@testable import CherryStore

// One plan through every piece that touches it: the planner's reply, the checks, the order, the store, and the board reading it back.
// Spec: specs/step-4-new-feature.md (R71, R72, R75, R77). Every sample is invented.

private func card(_ ref: String, _ title: String, deps: [String], scenarios: [String], e2e: Bool = false, rollout: Bool = false) -> String {
    let line = deps.isEmpty ? "none" : deps.map { "\($0) {{\($0)}} merged" }.joined(separator: ", ")
    let desc = """
    Topic: Gift cards
    Type: build
    Repo: acme/shop · Path: Sources · Spec: none
    Depends on: \(line)
    Needs access: none

    ## Goal
    \(title).
    ## Acceptance criteria
    - The new test for \(ref) passes in CI.
    - PR merged with required checks green.
    ## Red tests
    Locked test changes: none
    ## Verify
    swift test
    ## Definition of Done
    Merged.
    """
    let json = try! JSONSerialization.data(withJSONObject: ["ref": ref, "title": "[Shop] \(title)", "repo": "acme/shop", "desc": desc, "dependsOn": deps,
        "scenarios": scenarios, "isEndToEnd": e2e, "isRollout": rollout, "size": "small", "lookAlikes": [String]()])
    return String(decoding: json, as: UTF8.self)
}

@Suite struct FeatureChainTests {
    @Test("R78 a planner reply passes the checks, is created in order, and the board sees the links") func chain() throws {
        let reply = """
        Here is the plan.
        === REPLY ===
        {"kind": "plan", "cards": [
          \(card("D1", "Store gift card balances", deps: [], scenarios: ["S1"])),
          \(card("D2", "Show the balance at checkout", deps: ["D1"], scenarios: ["S1", "S2"])),
          \(card("D3", "End-to-end tests for gift cards", deps: ["D1", "D2"], scenarios: ["S1", "S2"], e2e: true)),
          \(card("D4", "Roll gift cards out", deps: ["D3"], scenarios: [], rollout: true))
        ], "research": [], "checkChanges": []}
        === END ===
        """
        let parsed = parseFeatureReply(reply, expecting: ["plan"])
        guard case .success(.plan(let plan)) = parsed else { Issue.record("parse: \(parsed)"); return }

        let deliverable = DeliverableDraft(feature: "Gift cards", name: "Gift cards", promise: "Pay with a gift card",
                                           scenarios: [AcceptanceScenario(id: "S1", text: "I add a card and see its balance"), AcceptanceScenario(id: "S2", text: "I pay and the balance drops")],
                                           runsIn: .production)
        let problems = checkPlan(plan, deliverable: deliverable, project: "Shop", repos: ["acme/shop"], existing: [])
        #expect(blockingProblems(problems).isEmpty, "\(problems)")

        let store = try Store(path: ":memory:")
        _ = try store.importBoard(Data(#"{"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-done","name":"Done","pos":2}],"cards":[]}"#.utf8), actions: Data("[]".utf8))
        let byRef = Dictionary(uniqueKeysWithValues: plan.cards.map { ($0.ref, $0) })
        let order = orderForCreation(plan)
        #expect(order == ["D1", "D2", "D3", "D4"])
        let ids = try store.createFeature(order.map { NewFeatureCard(ref: $0, title: byRef[$0]!.title, desc: byRef[$0]!.desc, list: .toDo) }, by: .user)
        #expect(ids.count == 4)

        let lists = try decodeLists(store.lists())
        let created = lists.flatMap(\.cards)
        let rollout = try #require(created.first { $0.id == ids["D4"] })
        #expect(!rollout.desc.contains("{{"))
        #expect(dependencies(rollout.desc) == [ids["D3"]!])
        // The board waits: the rollout card can't start while the e2e card is open.
        let stage = featureCards(lists, dispatcher: DispatcherData(cards: [:])).first { $0.id == ids["D4"] }?.seen.stage
        #expect(stage == .resting)
    }
}
