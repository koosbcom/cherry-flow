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
