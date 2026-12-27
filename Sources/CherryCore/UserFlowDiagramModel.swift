import Foundation

// What the user flow diagram and the full-text tile show, worked out here so it is tested without SwiftUI.
// The views in Sources/CherryFlow only read these values.

/// The BPMN shape of a node: thin circle for the start, thick circle for an end, rounded box for a task, diamond for a gateway.
public enum UserFlowShape: Equatable, Sendable { case thinCircle, thickCircle, roundedRect, diamond }

public func userFlowShape(_ kind: UserFlow.Node.Kind) -> UserFlowShape {
    switch kind {
    case .start: .thinCircle
    case .end: .thickCircle
    case .task: .roundedRect
    case .gateway: .diamond
    }
}

/// One node as the diagram draws it.
public struct DiagramNode: Equatable, Sendable {
    public var id: String
    public var shape: UserFlowShape
    /// The short label inside or under the shape.
    public var shown: String
    /// The whole label, for VoiceOver.
    public var accessibilityLabel: String
    /// The full text: the node's detail, or its label when the detail is empty. The click shows it too.
    public var accessibilityHint: String
    public var column: Int
    public var row: Int
    public init(id: String, shape: UserFlowShape, shown: String, accessibilityLabel: String, accessibilityHint: String, column: Int, row: Int) {
        self.id = id; self.shape = shape; self.shown = shown
        self.accessibilityLabel = accessibilityLabel; self.accessibilityHint = accessibilityHint
        self.column = column; self.row = row
    }
}

/// The nodes in the order the flow lists them, the first of each id only, each in its cell of `layout()`.
public func diagramNodes(_ flow: UserFlow) -> [DiagramNode] {
    let positions = flow.layout().positions
    var seen = Set<String>()
    return flow.nodes.compactMap { node in
        guard seen.insert(node.id).inserted, let cell = positions[node.id] else { return nil }
        let label = node.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = node.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return DiagramNode(id: node.id, shape: userFlowShape(node.kind), shown: shortLabel(label),
                           accessibilityLabel: label, accessibilityHint: detail.isEmpty ? label : detail,
                           column: cell.column, row: cell.row)
    }
}

/// One arrow as the diagram draws it.
public struct DiagramEdge: Equatable, Sendable {
    public var from: UserFlowLayout.Cell
    public var to: UserFlowLayout.Cell
    /// Short text on the arrow, such as a gateway's "yes"; nil when there is none.
    public var label: String?
    /// The arrow goes back to an earlier or the same column, so it is drawn under the nodes.
    public var backward: Bool
    public init(from: UserFlowLayout.Cell, to: UserFlowLayout.Cell, label: String?, backward: Bool) {
        self.from = from; self.to = to; self.label = label; self.backward = backward
    }
}

/// The arrows in the order the flow lists them; an arrow with an unknown end is left out.
public func diagramEdges(_ flow: UserFlow) -> [DiagramEdge] {
    let positions = flow.layout().positions
    return flow.edges.compactMap { edge in
        guard let from = positions[edge.from], let to = positions[edge.to] else { return nil }
        let label = edge.label.map { shortLabel($0) }.flatMap { $0.isEmpty ? nil : $0 }
        return DiagramEdge(from: from, to: to, label: label, backward: to.column <= from.column)
    }
}

/// What a full-text tile shows and what its click opens.
public struct TileText: Equatable, Sendable {
    public var shown: String
    public var full: String
    /// False only when the full text is the same as what is shown, so there is nothing more to open.
    public var opensFull: Bool
    public init(shown: String, full: String, opensFull: Bool) { self.shown = shown; self.full = full; self.opensFull = opensFull }
}

/// `label` cut to `max` characters; `full` trimmed, or the whole label when `full` is empty.
public func tileText(label: String, full: String, max: Int) -> TileText {
    let shown = shortLabel(label, max: max)
    let trimmed = full.trimmingCharacters(in: .whitespacesAndNewlines)
    let whole = trimmed.isEmpty ? label.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    return TileText(shown: shown, full: whole, opensFull: whole != shown)
}

/// A vertical stretch of an arrow in the gap left of column `gap` (the gap after the last column is `columns`).
/// `slot` is its own place across that gap, so no two legs in one gap share a line.
public struct DiagramLeg: Equatable, Hashable, Sendable {
    public var gap: Int
    public var slot: Int
    public init(gap: Int, slot: Int) { self.gap = gap; self.slot = slot }
}

/// How an arrow gets to its target without crossing a node or running along another arrow.
public struct DiagramRoute: Equatable, Sendable {
    public enum Lane: Equatable, Sendable {
        /// Into the next column: along the rows and, when the row changes, up or down the gap between the two columns.
        case none
        /// Over more than one column, along its own lane above every row; lanes are numbered from the rows outward.
        case above(Int)
        /// Back to an earlier or the same column, along its own lane under every row.
        case below(Int)
    }
    public var lane: Lane
    /// Where it leaves the source's right side: `outPort` of `outPorts`, top to bottom.
    public var outPort: Int
    public var outPorts: Int
    /// Where it enters the target's left side: `inPort` of `inPorts`, top to bottom.
    public var inPort: Int
    public var inPorts: Int
    /// The leg in the gap after the source: the lane's way out, or the turn of an arrow that changes row.
    public var outLeg: DiagramLeg?
    /// The leg in the gap before the target, for lanes only.
    public var inLeg: DiagramLeg?
    public init(lane: Lane, outPort: Int, outPorts: Int, inPort: Int, inPorts: Int, outLeg: DiagramLeg?, inLeg: DiagramLeg?) {
        self.lane = lane; self.outPort = outPort; self.outPorts = outPorts; self.inPort = inPort; self.inPorts = inPorts
        self.outLeg = outLeg; self.inLeg = inLeg
    }
}

/// One route per arrow, in the same order. Every arrow leaves and enters at a port of its own, every vertical leg has a slot
/// of its own in its gap, and every arrow that would pass a column of nodes has a lane of its own.
public func diagramRoutes(_ edges: [DiagramEdge]) -> [DiagramRoute] {
    var above = 0, below = 0
    let lanes: [DiagramRoute.Lane] = edges.map { edge in
        if edge.backward { below += 1; return .below(below - 1) }
        if edge.to.column - edge.from.column > 1 { above += 1; return .above(above - 1) }
        return .none
    }

    // Ports top to bottom: arrows to the upper lanes first (the farthest highest), then the rows in order, then the lower lanes
    // (the farthest lowest), so the lines fan out without crossing next to the node.
    func rank(_ lane: DiagramRoute.Lane, row: Int) -> (Int, Int) {
        switch lane {
        case .above(let n): (0, -n)
        case .none: (1, row)
        case .below(let n): (2, n)
        }
    }
    func ports(by end: (DiagramEdge) -> UserFlowLayout.Cell, other: (DiagramEdge) -> UserFlowLayout.Cell) -> [(port: Int, count: Int)] {
        var result = Array(repeating: (port: 0, count: 0), count: edges.count)
        let groups = Dictionary(grouping: edges.indices, by: { end(edges[$0]) })
        for (_, members) in groups {
            let ordered = members.sorted { a, b in
                let ra = rank(lanes[a], row: other(edges[a]).row), rb = rank(lanes[b], row: other(edges[b]).row)
                return ra != rb ? ra < rb : a < b
            }
            for (port, index) in ordered.enumerated() { result[index] = (port, ordered.count) }
        }
        return result
    }
    let outs = ports(by: \.from, other: \.to)
    let ins = ports(by: \.to, other: \.from)

    var slots: [Int: Int] = [:]
    func leg(_ gap: Int) -> DiagramLeg {
        let slot = slots[gap, default: 0]
        slots[gap] = slot + 1
        return DiagramLeg(gap: gap, slot: slot)
    }
    return edges.indices.map { i in
        let edge = edges[i]
        var outLeg: DiagramLeg?, inLeg: DiagramLeg?
        switch lanes[i] {
        case .none:
            if edge.from.row != edge.to.row { outLeg = leg(edge.to.column) }
        case .above, .below:
            outLeg = leg(edge.from.column + 1)
            inLeg = leg(edge.to.column)
        }
        return DiagramRoute(lane: lanes[i], outPort: outs[i].port, outPorts: outs[i].count, inPort: ins[i].port, inPorts: ins[i].count,
                            outLeg: outLeg, inLeg: inLeg)
    }
}

/// How many slots each gap needs, so the view can make the gap wide enough for all of them.
public func diagramGapSlots(_ routes: [DiagramRoute]) -> [Int: Int] {
    var count: [Int: Int] = [:]
    for leg in routes.flatMap({ [$0.outLeg, $0.inLeg] }).compactMap({ $0 }) { count[leg.gap] = max(count[leg.gap] ?? 0, leg.slot + 1) }
    return count
}
