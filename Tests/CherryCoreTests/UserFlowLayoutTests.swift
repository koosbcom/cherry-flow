import Foundation
import Testing
@testable import CherryCore

@Suite struct UserFlowLayoutTests {
    private typealias Node = UserFlow.Node
    private typealias Edge = UserFlow.Edge
    private typealias Cell = UserFlowLayout.Cell

    private func node(_ id: String, _ kind: Node.Kind = .task) -> Node { Node(id: id, kind: kind, label: id, detail: "") }

    @Test("layout left to right") func layoutLeftToRight() {
        // A straight line of four nodes takes columns 0 to 3, all on row 0.
        let line = UserFlow(nodes: [node("s", .start), node("a"), node("b"), node("e", .end)],
                            edges: [Edge(from: "s", to: "a"), Edge(from: "a", to: "b"), Edge(from: "b", to: "e")])
        #expect(line.layout().positions == ["s": Cell(column: 0, row: 0), "a": Cell(column: 1, row: 0),
                                            "b": Cell(column: 2, row: 0), "e": Cell(column: 3, row: 0)])

        // A gateway's two branches share a column, rows 0 and 1 in arrow order; the join comes after the longer one.
        let fork = UserFlow(nodes: [node("s", .start), node("g", .gateway), node("yes"), node("no"), node("e", .end)],
                            edges: [Edge(from: "s", to: "g"), Edge(from: "g", to: "yes", label: "yes"), Edge(from: "g", to: "no", label: "no"),
                                    Edge(from: "yes", to: "e"), Edge(from: "no", to: "e")])
        let forked = fork.layout().positions
        #expect(forked["yes"] == Cell(column: 2, row: 0))
        #expect(forked["no"] == Cell(column: 2, row: 1))
        #expect(forked["e"] == Cell(column: 3, row: 0))

        // The longest path wins: a shortcut does not pull a node left.
        let shortcut = UserFlow(nodes: [node("s", .start), node("a"), node("b"), node("e", .end)],
                                edges: [Edge(from: "s", to: "a"), Edge(from: "s", to: "e"), Edge(from: "a", to: "b"), Edge(from: "b", to: "e")])
        #expect(shortcut.layout().positions["e"]?.column == 3)

        // An arrow back makes a cycle: the layout ends and every column is finite.
        let cycle = UserFlow(nodes: [node("s", .start), node("pick"), node("ok", .gateway), node("e", .end)],
                             edges: [Edge(from: "s", to: "pick"), Edge(from: "pick", to: "ok"),
                                     Edge(from: "ok", to: "pick", label: "no"), Edge(from: "ok", to: "e", label: "yes")])
        let looped = cycle.layout()
        #expect(looped.positions == ["s": Cell(column: 0, row: 0), "pick": Cell(column: 1, row: 0),
                                     "ok": Cell(column: 2, row: 0), "e": Cell(column: 3, row: 0)])
        // Same input, same answer.
        #expect(cycle.layout() == looped)
        #expect(fork.layout() == fork.layout())
    }

    @Test("layout places every node, even ones the start never reaches") func layoutPlacesStrays() {
        let flow = UserFlow(nodes: [node("s", .start), node("e", .end), node("lost")],
                            edges: [Edge(from: "s", to: "e"), Edge(from: "ghost", to: "e")])
        let positions = flow.layout().positions
        #expect(Set(positions.keys) == ["s", "e", "lost"])
        #expect(positions["s"] == Cell(column: 0, row: 0))
        #expect(positions["e"] == Cell(column: 1, row: 0))
        #expect(positions["lost"] == Cell(column: 0, row: 1))
    }

    @Test("layout keeps the start's columns when an unreachable node points into it") func layoutAnchorsStart() {
        let flow = UserFlow(nodes: [node("s", .start), node("e", .end), node("lost")],
                            edges: [Edge(from: "s", to: "e"), Edge(from: "lost", to: "s")])
        let positions = flow.layout().positions
        #expect(positions["s"]?.column == 0)
        #expect(positions["e"]?.column == 1)
        #expect(positions["lost"] != nil)
    }

    @Test("shortLabel") func shortLabels() {
        // Text that fits comes back the same, trimmed.
        #expect(shortLabel("  Picks a plan  ") == "Picks a plan")
        #expect(shortLabel("Picks a plan", max: 12) == "Picks a plan")
        // Cut on the last whole word that fits, with "…".
        #expect(shortLabel("Picks a plan and pays", max: 12) == "Picks a…")
        #expect(shortLabel("Picks a plan and pays", max: 13) == "Picks a plan…")
        // No whole word fits: only "…", never part of a word.
        #expect(shortLabel("Supercalifragilistic", max: 8) == "…")
        #expect(shortLabel("Supercalifragilistic later", max: 8) == "…")
        // Never longer than max, for any max.
        let long = "The visitor chooses between the basic and the full plan before paying"
        for max in 1...40 {
            let label = shortLabel(long, max: max)
            #expect(label.count <= max)
            #expect(label.hasSuffix("…"))
        }
        #expect(shortLabel(long).count <= userFlowLabelMax)
        #expect(shortLabel(long) == "The visitor chooses between the…")
    }

    private func draftWithFlow(_ flow: UserFlow?, stages: [StageChoice]?) -> FeatureDraft {
        var d = FeatureDraft(id: "d1", project: "Storefront", description: "x", at: noon)
        d.apply(.started(feature: "Carts", size: .medium), revision: d.revision, now: noon)
        var plan = FeaturePlan()
        plan.userFlow = flow
        d.plan = plan
        d.deliverable.stages = stages
        d.lock(now: noon)
        return d
    }

    @Test("createdDeliverable copies userFlow") func createdDeliverableCopiesUserFlow() {
        let flow = UserFlow(nodes: [node("s", .start), node("e", .end)], edges: [Edge(from: "s", to: "e")])
        let plain = draftWithFlow(flow, stages: nil).createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon)
        #expect(plain.userFlow == flow)
        let staged = draftWithFlow(flow, stages: [StageChoice(kind: .prod, on: true)])
            .createdDeliverable(rollout: nil, stageCards: [.prod: "CF-10"], settings: nil, at: noon)
        #expect(!staged.stages.isEmpty)
        #expect(staged.userFlow == flow)
        #expect(draftWithFlow(nil, stages: nil).createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).userFlow == nil)
        #expect(draftWithFlow(nil, stages: [StageChoice(kind: .prod, on: true)])
            .createdDeliverable(rollout: nil, stageCards: [.prod: "CF-10"], settings: nil, at: noon).userFlow == nil)
    }
}
