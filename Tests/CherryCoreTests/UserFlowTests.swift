import Foundation
import Testing
@testable import CherryCore

@Suite struct UserFlowTests {
    private typealias Node = UserFlow.Node
    private typealias Edge = UserFlow.Edge

    /// Open, pick a plan, pay or go back, done.
    private func sample() -> UserFlow {
        UserFlow(nodes: [
            Node(id: "s", kind: .start, label: "Opens the shop", detail: "The visitor lands on the plans page."),
            Node(id: "pick", kind: .task, label: "Picks a plan", detail: "Chooses between the basic and the full plan."),
            Node(id: "ok", kind: .gateway, label: "Card accepted?", detail: "The payment answers yes or no."),
            Node(id: "e", kind: .end, label: "Plan active", detail: "The receipt is shown and the plan starts."),
        ], edges: [
            Edge(from: "s", to: "pick"),
            Edge(from: "pick", to: "ok"),
            Edge(from: "ok", to: "e", label: "yes"),
            Edge(from: "ok", to: "pick", label: "no"),
        ])
    }

    private func problems(_ change: (inout UserFlow) -> Void) -> [String] {
        var flow = sample()
        change(&flow)
        return flow.validate()
    }

    @Test("S5 old deliverable decodes without userFlow")
    func oldDeliverable() throws {
        let json = """
        {"id":"d-1","project":"Exemplo","feature":"Loja","name":"Planos","promise":"He picks a plan","steps":"Open the shop",
         "link":"https://example.com","suggested":["steps"],"cards":{},"finishTried":false,"announced":false,"outOfScope":["refunds"]}
        """
        let d = try JSONDecoder().decode(Deliverable.self, from: Data(json.utf8))
        #expect(d.userFlow == nil)
        #expect(d.id == "d-1")
        #expect(d.project == "Exemplo")
        #expect(d.name == "Planos")
        #expect(d.promise == "He picks a plan")
        #expect(d.suggested == ["steps"])
        #expect(d.outOfScope == ["refunds"])
    }

    @Test("old FeaturePlan decodes without userFlow")
    func oldPlan() throws {
        let json = """
        {"cards":[{"ref":"D1","title":"Shop","repo":"exemplo/loja","desc":"Topic: Loja","dependsOn":[],"scenarios":[],
         "isEndToEnd":false,"isRollout":false,"size":"medium","lookAlikes":[]}],"research":[{"text":"Plans page exists"}],"checkChanges":[]}
        """
        let plan = try JSONDecoder().decode(FeaturePlan.self, from: Data(json.utf8))
        #expect(plan.userFlow == nil)
        #expect(plan.cards.map(\.ref) == ["D1"])
        #expect(plan.research.map(\.text) == ["Plans page exists"])
        #expect(plan.objections.isEmpty)
    }

    @Test("userFlow round-trips")
    func roundTrip() throws {
        var d = Deliverable(project: "Exemplo", feature: "Loja", name: "Planos", promise: "He picks a plan")
        d.userFlow = sample()
        let back = try JSONDecoder().decode(Deliverable.self, from: try JSONEncoder().encode(d))
        #expect(back == d)
        #expect(back.userFlow == sample())

        let plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "Shop", repo: "exemplo/loja", desc: "Topic: Loja")], userFlow: sample())
        let planBack = try JSONDecoder().decode(FeaturePlan.self, from: try JSONEncoder().encode(plan))
        #expect(planBack == plan)
        #expect(planBack.userFlow == sample())
        #expect(FeaturePlan().userFlow == nil)
    }

    @Test("validate rejects")
    func validateRejects() {
        #expect(sample().validate().isEmpty)
        #expect(userFlowLabelMax == 32)
        #expect(userFlowDetailMax == 400)

        #expect(problems { $0.nodes[1].id = "s" }.contains("duplicate node id: s"))
        #expect(problems { $0.nodes[1].id = "" }.contains("empty node id"))
        #expect(problems { $0.edges.append(Edge(from: "pick", to: "nowhere")) }.contains("edge pick -> nowhere: unknown node nowhere"))
        #expect(problems { $0.nodes[0].kind = .task }.contains("no start node"))
        #expect(problems {
            $0.nodes.append(Node(id: "s2", kind: .start, label: "Comes back", detail: ""))
            $0.edges.append(Edge(from: "s2", to: "pick"))
        }.contains("more than one start node: s, s2"))
        #expect(problems { $0.nodes[3].kind = .task }.contains("no end node"))
        #expect(problems { $0.nodes.append(Node(id: "lost", kind: .task, label: "Nobody gets here", detail: "")) }
            .contains("unreachable node: lost"))
        let long = String(repeating: "a", count: 33)
        #expect(problems { $0.nodes[1].label = long }.contains("label too long: pick (33 > 32)"))
        #expect(problems { $0.nodes[1].label = String(repeating: "a", count: 32) }.isEmpty)
        #expect(problems { $0.nodes[1].label = " " }.contains("empty label: pick"))
        #expect(problems { $0.nodes[1].detail = String(repeating: "b", count: 401) }.contains("detail too long: pick (401 > 400)"))

        // Arrow labels: nil is fine, empty or over the limit is not.
        #expect(problems { $0.edges[0].label = nil }.isEmpty)
        #expect(problems { $0.edges[2].label = "" }.contains("empty edge label: ok -> e"))
        #expect(problems { $0.edges[2].label = long }.contains("edge label too long: ok -> e (33 > 32)"))
        #expect(problems { $0.edges[2].label = String(repeating: "a", count: 32) }.isEmpty)

        // Loose arrows don't count as paths: s -> ghost -> e leaves e unreachable.
        let ghost = UserFlow(nodes: [
            Node(id: "s", kind: .start, label: "Go", detail: ""),
            Node(id: "e", kind: .end, label: "Done", detail: ""),
        ], edges: [Edge(from: "s", to: "ghost"), Edge(from: "ghost", to: "e")]).validate()
        #expect(ghost.contains("edge s -> ghost: unknown node ghost"))
        #expect(ghost.contains("edge ghost -> e: unknown node ghost"))
        #expect(ghost.contains("unreachable node: e"))

        let many = problems { flow in
            for i in 0..<9 {
                let prev = i == 0 ? "pick" : "t\(i - 1)"
                flow.nodes.append(Node(id: "t\(i)", kind: .task, label: "Step \(i)", detail: ""))
                flow.edges.append(Edge(from: prev, to: "t\(i)"))
            }
        }
        #expect(many == ["too many nodes: 13 > 12"])
        #expect(UserFlow(nodes: [Node(id: "s", kind: .start, label: "Go", detail: "")], edges: []).validate()
            .contains("too few nodes: 1 < 2"))
        #expect(problems { $0.edges = [] }.contains("too few edges: 0 < 1"))
        #expect(problems { $0.edges += Array(repeating: Edge(from: "s", to: "e"), count: 17) }.contains("too many edges: 21 > 20"))
    }
}
