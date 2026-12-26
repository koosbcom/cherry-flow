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

    /// What must hold for any routing: one port per arrow on each side of a node, one slot per leg in each gap,
    /// one lane per arrow that leaves the rows, and legs exactly where the route needs them.
    private func checkRoutes(_ edges: [DiagramEdge], _ routes: [DiagramRoute], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(routes.count == edges.count, sourceLocation: sourceLocation)
        var outPorts: [UserFlowLayout.Cell: Set<Int>] = [:], inPorts: [UserFlowLayout.Cell: Set<Int>] = [:]
        var legs = Set<DiagramLeg>(), lanes: [String] = []
        for (edge, route) in zip(edges, routes) {
            #expect(outPorts[edge.from, default: []].insert(route.outPort).inserted, "two arrows leave \(edge.from) at one port", sourceLocation: sourceLocation)
            #expect(inPorts[edge.to, default: []].insert(route.inPort).inserted, "two arrows enter \(edge.to) at one port", sourceLocation: sourceLocation)
            #expect(route.outPort < route.outPorts && route.inPort < route.inPorts, sourceLocation: sourceLocation)
            for leg in [route.outLeg, route.inLeg].compactMap({ $0 }) {
                #expect(legs.insert(leg).inserted, "two legs share \(leg)", sourceLocation: sourceLocation)
            }
            switch route.lane {
            case .none:
                #expect(edge.to.column == edge.from.column + 1, sourceLocation: sourceLocation)
                #expect(route.inLeg == nil, sourceLocation: sourceLocation)
                #expect(route.outLeg?.gap == (edge.from.row == edge.to.row ? nil : edge.to.column), sourceLocation: sourceLocation)
            case .above(let n), .below(let n):
                lanes.append("\(route.lane == .above(n) ? "above" : "below") \(n)")
                #expect(route.outLeg?.gap == edge.from.column + 1, sourceLocation: sourceLocation)
                #expect(route.inLeg?.gap == edge.to.column, sourceLocation: sourceLocation)
            }
        }
        #expect(Set(lanes).count == lanes.count, "two arrows share a lane", sourceLocation: sourceLocation)
        for (cell, ports) in outPorts { #expect(ports == Set(0..<ports.count), "\(cell)", sourceLocation: sourceLocation) }
        for (gap, slots) in diagramGapSlots(routes) {
            #expect(Set(legs.filter { $0.gap == gap }.map(\.slot)) == Set(0..<slots), "gap \(gap)", sourceLocation: sourceLocation)
        }
    }

    @Test("diagram routes") func routes() {
        // Decision -> Review -> Done and Decision -> Done ("Skip"): the skip goes over the row, leaves Decision above the
        // arrow into Review and enters Done above the arrow from Review, so the two never share a line.
        let flow = UserFlow(nodes: [Node(id: "s", kind: .start, label: "Start", detail: ""),
                                    Node(id: "d", kind: .gateway, label: "Decision", detail: ""),
                                    Node(id: "r", kind: .task, label: "Review", detail: ""),
                                    Node(id: "e", kind: .end, label: "Done", detail: "")],
                            edges: [Edge(from: "s", to: "d"), Edge(from: "d", to: "r"), Edge(from: "r", to: "e"),
                                    Edge(from: "d", to: "e", label: "Skip")])
        let edges = diagramEdges(flow)
        let routes = diagramRoutes(edges)
        checkRoutes(edges, routes)
        #expect(edges[3].label == "Skip")
        #expect(routes.map(\.lane) == [.none, .none, .none, .above(0)])
        #expect(routes[3].outPort == 0 && routes[1].outPort == 1 && routes[3].outPorts == 2)
        #expect(routes[3].inPort == 0 && routes[2].inPort == 1 && routes[3].inPorts == 2)
        #expect(routes[3].outLeg == DiagramLeg(gap: 2, slot: 0) && routes[3].inLeg == DiagramLeg(gap: 3, slot: 0))
        #expect(diagramRoutes([]) == [])
    }

    @Test("diagram routes with five returns") func fiveReturns() {
        // Five tasks in a row, each with a gateway after it that may send the user back: five lanes under the rows,
        // and every leg in a gap of its own, however many share it.
        var nodes = [Node(id: "s", kind: .start, label: "Start", detail: "")]
        var arrows = [Edge]()
        var last = "s"
        for n in 1...5 {
            nodes += [Node(id: "T\(n)", kind: .task, label: "Task \(n)", detail: ""), Node(id: "G\(n)", kind: .gateway, label: "OK?", detail: "")]
            arrows += [Edge(from: last, to: "T\(n)"), Edge(from: "T\(n)", to: "G\(n)"), Edge(from: "G\(n)", to: "T\(n)", label: "no")]
            last = "G\(n)"
        }
        // And every task may also go back to the first gateway, so one gap carries many legs.
        nodes.append(Node(id: "e", kind: .end, label: "Done", detail: ""))
        arrows += [Edge(from: last, to: "e")] + (2...5).map { Edge(from: "T\($0)", to: "G1") }
        let flow = UserFlow(nodes: nodes, edges: arrows)
        let edges = diagramEdges(flow)
        let routes = diagramRoutes(edges)
        checkRoutes(edges, routes)
        #expect(routes.filter { if case .below = $0.lane { true } else { false } }.count == 9)
        // The gap before G1 takes the return into it from T2…T5 and the turn out of T1's gateway loop: all on slots of their own.
        let intoG1 = routes.enumerated().filter { edges[$0.offset].to == edges[1].to }.compactMap { $0.element.inLeg }
        #expect(Set(intoG1).count == intoG1.count && intoG1.count == 4)
    }
}
