import CherryCore
import SwiftUI

/// The user's path through a feature in BPMN notation, left to right. Each node is a real `Button` placed over a Canvas
/// that only draws the arrows, so keyboard and VoiceOver reach every node. What it shows comes from `diagramNodes` and
/// `diagramEdges` in CherryCore.
struct UserFlowDiagram: View {
    let flow: UserFlow

    /// Fixed cell size: wide flows scroll sideways instead of shrinking.
    static let cell = CGSize(width: 176, height: 108)
    /// Room under the rows for each arrow that goes back.
    static let lane: CGFloat = 16

    var body: some View {
        let nodes = diagramNodes(flow)
        let edges = diagramEdges(flow)
        let columns = (nodes.map(\.column).max() ?? 0) + 1
        let rows = (nodes.map(\.row).max() ?? 0) + 1
        let back = edges.filter(\.backward).count
        let size = CGSize(width: CGFloat(columns) * Self.cell.width,
                          height: CGFloat(rows) * Self.cell.height + CGFloat(back) * Self.lane + (back > 0 ? Self.lane : 0))
        let shapes = Dictionary(nodes.map { (UserFlowLayout.Cell(column: $0.column, row: $0.row), $0.shape) }, uniquingKeysWith: { a, _ in a })

        ScrollView(.horizontal) {
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    var lane = 0
                    for edge in edges {
                        DiagramArrow.draw(edge, shapes: shapes, rows: rows, lane: edge.backward ? lane : nil, in: &context)
                        if edge.backward { lane += 1 }
                    }
                }
                .frame(width: size.width, height: size.height)
                .accessibilityHidden(true)

                ForEach(nodes, id: \.id) { node in
                    DiagramNodeButton(node: node)
                        .position(Self.center(column: node.column, row: node.row))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        .scrollIndicators(.automatic)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("User flow", tableName: "UserFlow", bundle: .cherry))
    }

    static func center(column: Int, row: Int) -> CGPoint {
        CGPoint(x: (CGFloat(column) + 0.5) * cell.width, y: (CGFloat(row) + 0.5) * cell.height)
    }

    static func center(_ cell: UserFlowLayout.Cell) -> CGPoint { center(column: cell.column, row: cell.row) }

    /// The drawn size of each shape; arrows start and end on its edge.
    static func size(_ shape: UserFlowShape) -> CGSize {
        switch shape {
        case .thinCircle, .thickCircle: CGSize(width: 40, height: 40)
        case .roundedRect: CGSize(width: 148, height: 60)
        case .diamond: CGSize(width: 50, height: 50)
        }
    }
}

/// The arrows, drawn in the Canvas under the nodes.
private enum DiagramArrow {
    static func draw(_ edge: DiagramEdge, shapes: [UserFlowLayout.Cell: UserFlowShape], rows: Int, lane: Int?, in context: inout GraphicsContext) {
        let from = UserFlowDiagram.center(edge.from), to = UserFlowDiagram.center(edge.to)
        let fromSize = UserFlowDiagram.size(shapes[edge.from] ?? .roundedRect)
        let toSize = UserFlowDiagram.size(shapes[edge.to] ?? .roundedRect)
        var path = Path()
        let tip: CGPoint, heading: CGVector, labelAt: CGPoint
        if let lane {
            // Back arrows leave the bottom of the shape, run along their own lane under every row, and come up into the target.
            let y = CGFloat(rows) * UserFlowDiagram.cell.height + CGFloat(lane + 1) * UserFlowDiagram.lane
            let start = CGPoint(x: from.x, y: from.y + fromSize.height / 2)
            tip = CGPoint(x: to.x + (to.x == from.x ? 12 : 0), y: to.y + toSize.height / 2)
            path.move(to: start)
            path.addLine(to: CGPoint(x: start.x, y: y))
            path.addLine(to: CGPoint(x: tip.x, y: y))
            path.addLine(to: tip)
            heading = CGVector(dx: 0, dy: -1)
            labelAt = CGPoint(x: (start.x + tip.x) / 2, y: y - 7)
        } else {
            // Forward arrows leave the right side, turn at the gap after the source column, and enter from the left.
            let start = CGPoint(x: from.x + fromSize.width / 2, y: from.y)
            tip = CGPoint(x: to.x - toSize.width / 2, y: to.y)
            let turn = from.x + UserFlowDiagram.cell.width / 2
            path.move(to: start)
            if start.y != tip.y {
                path.addLine(to: CGPoint(x: turn, y: start.y))
                path.addLine(to: CGPoint(x: turn, y: tip.y))
            }
            path.addLine(to: tip)
            heading = CGVector(dx: 1, dy: 0)
            labelAt = start.y == tip.y ? CGPoint(x: (start.x + tip.x) / 2, y: start.y - 9) : CGPoint(x: turn + 4, y: (start.y + tip.y) / 2)
        }
        let ink = Color.secondary
        context.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round,
                                                                   dash: edge.backward ? [4, 3] : []))
        var head = Path()
        let side = CGVector(dx: -heading.dy, dy: heading.dx)
        head.move(to: tip)
        head.addLine(to: CGPoint(x: tip.x - heading.dx * 8 + side.dx * 4.5, y: tip.y - heading.dy * 8 + side.dy * 4.5))
        head.addLine(to: CGPoint(x: tip.x - heading.dx * 8 - side.dx * 4.5, y: tip.y - heading.dy * 8 - side.dy * 4.5))
        head.closeSubpath()
        context.fill(head, with: .color(ink))
        if let label = edge.label {
            let leading = lane == nil && edge.from.row != edge.to.row
            context.draw(Text(verbatim: label).font(.caption2).foregroundStyle(.secondary), at: labelAt, anchor: leading ? .leading : .center)
        }
    }
}

/// A diamond, for gateways.
private struct Diamond: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        path.closeSubpath()
        return path
    }
}

/// One node: its shape and short label, a click target at least 44 pt, and a popover with the full text.
private struct DiagramNodeButton: View {
    let node: DiagramNode
    @State private var showsFull = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Button { showsFull = true } label: { face }
            .buttonStyle(.plain)
            .help(node.accessibilityHint)
            .accessibilityLabel(Text(verbatim: node.accessibilityLabel))
            .accessibilityHint(Text(verbatim: node.accessibilityHint))
            .onHover { hovering = $0 }
            .scaleEffect(hovering && !still ? 1.03 : 1)
            .animation(Motion.a(Motion.snap, still), value: hovering)
            .popover(isPresented: $showsFull, arrowEdge: .bottom) { FullTextPopover(title: node.accessibilityLabel, full: node.accessibilityHint) }
    }

    /// The shape centred in the cell, with the label inside a task and under the other shapes.
    private var face: some View {
        let size = UserFlowDiagram.size(node.shape)
        return ZStack {
            shape.frame(width: size.width, height: size.height)
            if node.shape == .roundedRect {
                label.frame(width: size.width - 14, height: size.height - 8)
            } else {
                label.frame(width: UserFlowDiagram.cell.width - 24).offset(y: size.height / 2 + 14)
            }
        }
        .frame(width: max(size.width, 44), height: max(size.height, 44))
        .frame(width: UserFlowDiagram.cell.width - 24, height: UserFlowDiagram.cell.height - 12)
        .contentShape(.rect)
    }

    private var label: some View {
        Text(verbatim: node.shown)
            .font(.callout)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .foregroundStyle(.primary)
    }

    @ViewBuilder private var shape: some View {
        let stroke = hovering ? Color.cherryLight : Color.cherry
        switch node.shape {
        case .thinCircle:
            Circle().fill(Color.panelRaised).overlay { Circle().strokeBorder(stroke, lineWidth: 1.5) }
        case .thickCircle:
            Circle().fill(Color.panelRaised).overlay { Circle().strokeBorder(stroke, lineWidth: 4) }
        case .roundedRect:
            RoundedRectangle(cornerRadius: 10).fill(Color.panelRaised).overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(stroke, lineWidth: 1.5) }
        case .diamond:
            Diamond().fill(Color.panelRaised).overlay { Diamond().stroke(stroke, lineWidth: 1.5) }
        }
    }
}

/// The full text a click opens: selectable, about 320 pt wide, scrolling past 400 pt. Esc or a click outside closes it.
struct FullTextPopover: View {
    /// Shown above the text when it says something the text does not.
    var title: String?
    let full: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let title, title != full {
                    Text(verbatim: title).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: full)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .frame(width: 320)
        .frame(maxHeight: 400)
    }
}
