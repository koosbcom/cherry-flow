import Foundation
import Testing
@testable import CherryCore

// CF-587: what the user flow diagram and the full-text tile show, worked out without SwiftUI.
@Suite struct UserFlowDiagramModelTests {
    private typealias Node = UserFlow.Node
    private typealias Edge = UserFlow.Edge
    private typealias Cell = UserFlowLayout.Cell

    @Test("shape per kind") func shapePerKind() {
        #expect(userFlowShape(.start) == .thinCircle)
        #expect(userFlowShape(.end) == .thickCircle)
        #expect(userFlowShape(.task) == .roundedRect)
        #expect(userFlowShape(.gateway) == .diamond)
    }

    @Test("diagram nodes") func nodes() {
        let long = "Review the order and confirm the payment"
        #expect(long.count == 40)
        let flow = UserFlow(nodes: [Node(id: "s", kind: .start, label: "Open the shop", detail: "The buyer opens the shop page."),
                                    Node(id: "pick", kind: .task, label: long, detail: "Every line of the order, then the card."),
                                    Node(id: "ok", kind: .gateway, label: "Paid?", detail: ""),
                                    Node(id: "done", kind: .end, label: "Order placed", detail: "  "),
                                    Node(id: "fail", kind: .end, label: "Payment refused", detail: "The bank said no.")],
                            edges: [Edge(from: "s", to: "pick"), Edge(from: "pick", to: "ok"),
                                    Edge(from: "ok", to: "done", label: "yes"), Edge(from: "ok", to: "fail", label: "no")])
        let made = diagramNodes(flow)
        #expect(made.map(\.id) == ["s", "pick", "ok", "done", "fail"])

        let pick = made[1]
        #expect(pick.shape == .roundedRect)
        #expect(pick.shown.count <= 32)
        #expect(pick.shown.hasSuffix("…"))
        #expect(pick.accessibilityLabel == long)
        #expect(pick.accessibilityHint == "Every line of the order, then the card.")

        // An empty detail falls back to the label.
        #expect(made[2].accessibilityHint == "Paid?")
        #expect(made[3].accessibilityHint == "Order placed")
        #expect(made[0].shown == "Open the shop")

        let positions = flow.layout().positions
        for node in made {
            #expect(Cell(column: node.column, row: node.row) == positions[node.id], "\(node.id)")
        }
    }

    @Test("diagram edges") func edges() {
        let flow = UserFlow(nodes: [Node(id: "s", kind: .start, label: "Start", detail: ""),
                                    Node(id: "pick", kind: .task, label: "Pick a plan", detail: ""),
                                    Node(id: "ok", kind: .gateway, label: "Happy?", detail: ""),
                                    Node(id: "e", kind: .end, label: "Done", detail: "")],
                            edges: [Edge(from: "s", to: "pick"), Edge(from: "pick", to: "ok"),
                                    Edge(from: "ok", to: "pick", label: "no"), Edge(from: "ok", to: "e", label: "yes"),
                                    Edge(from: "ok", to: "ghost")])
        let made = diagramEdges(flow)
        // The arrow to an unknown node is left out.
        #expect(made.count == 4)
        #expect(made.filter(\.backward) == [DiagramEdge(from: Cell(column: 2, row: 0), to: Cell(column: 1, row: 0), label: "no", backward: true)])
        #expect(made.contains(DiagramEdge(from: Cell(column: 2, row: 0), to: Cell(column: 3, row: 0), label: "yes", backward: false)))
        #expect(made[0] == DiagramEdge(from: Cell(column: 0, row: 0), to: Cell(column: 1, row: 0), label: nil, backward: false))
    }

    @Test("tile text") func tile() {
        // Fits, and the full text says the same: nothing to open.
        #expect(tileText(label: "Local stage", full: "Local stage", max: 32) == TileText(shown: "Local stage", full: "Local stage", opensFull: false))
        // A long label is cut.
        let cut = tileText(label: "The buyer pays with a card that was saved before", full: "", max: 20)
        #expect(cut.shown.count <= 20)
        #expect(cut.shown.hasSuffix("…"))
        // An empty full text falls back to the label, which then opens because the label was cut.
        #expect(cut.full == "The buyer pays with a card that was saved before")
        #expect(cut.opensFull)
        #expect(tileText(label: "Prod", full: "  \n", max: 32) == TileText(shown: "Prod", full: "Prod", opensFull: false))
        // A different full text opens.
        let more = tileText(label: "Prod", full: "  Deployed to prod at noon.  ", max: 32)
        #expect(more == TileText(shown: "Prod", full: "Deployed to prod at noon.", opensFull: true))
    }

    @Test("diagram routes") func routes() {
        // Decision -> Review -> Done, Decision -> Done ("Skip"), and Review back to Decision: the skip goes over the row,
        // the return under it, and the next-column arrows stay direct.
        let flow = UserFlow(nodes: [Node(id: "s", kind: .start, label: "Start", detail: ""),
                                    Node(id: "d", kind: .gateway, label: "Decision", detail: ""),
                                    Node(id: "r", kind: .task, label: "Review", detail: ""),
                                    Node(id: "x", kind: .task, label: "Fix", detail: ""),
                                    Node(id: "e", kind: .end, label: "Done", detail: "")],
                            edges: [Edge(from: "s", to: "d"), Edge(from: "d", to: "r"), Edge(from: "d", to: "x"),
                                    Edge(from: "r", to: "e"), Edge(from: "d", to: "e", label: "Skip"),
                                    Edge(from: "x", to: "d", label: "again"), Edge(from: "r", to: "d")])
        let edges = diagramEdges(flow)
        #expect(edges[4].label == "Skip")
        #expect(diagramRoutes(edges) == [.direct, .direct, .direct, .direct, .above(lane: 0), .below(lane: 0), .below(lane: 1)])
        #expect(diagramRoutes([]) == [])
    }
}
