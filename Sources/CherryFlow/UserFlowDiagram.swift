import CherryCore
import SwiftUI

/// The user's path through a feature in BPMN notation, left to right. Each node is a real `Button` placed over a Canvas
/// that only draws the arrows, so keyboard and VoiceOver reach every node. What it shows comes from `diagramNodes`,
/// `diagramEdges` and `diagramRoutes` in CherryCore.
struct UserFlowDiagram: View {
    let flow: UserFlow

    /// Fixed cell size: wide flows scroll sideways instead of shrinking.
    static let cell = CGSize(width: 176, height: 108)
    /// Height of each arrow's own lane above or under the rows.
    static let lane: CGFloat = 18

    var body: some View {
        let nodes = diagramNodes(flow)
        let edges = diagramEdges(flow)
        let routes = diagramRoutes(edges)
        let grid = DiagramGrid(columns: (nodes.map(\.column).max() ?? 0) + 1, rows: (nodes.map(\.row).max() ?? 0) + 1,
                               above: routes.filter { if case .above = $0 { true } else { false } }.count,
                               below: routes.filter { if case .below = $0 { true } else { false } }.count)
        let shapes = Dictionary(nodes.map { (UserFlowLayout.Cell(column: $0.column, row: $0.row), $0.shape) }, uniquingKeysWith: { a, _ in a })

        ScrollView(.horizontal) {
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for (edge, route) in zip(edges, routes) {
                        DiagramArrow.draw(edge, route: route, grid: grid, shapes: shapes, in: &context)
                    }
                }
                .frame(width: grid.size.width, height: grid.size.height)
                .accessibilityHidden(true)

                ForEach(nodes, id: \.id) { node in
                    DiagramNodeButton(node: node)
                        .position(grid.center(UserFlowLayout.Cell(column: node.column, row: node.row)))
                }
            }
            .frame(width: grid.size.width, height: grid.size.height, alignment: .topLeading)
        }
        .scrollIndicators(.automatic)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("User flow", tableName: "UserFlow", bundle: .cherry))
    }

    /// The drawn size of each shape; arrows start and end on its edge.
    static func size(_ shape: UserFlowShape) -> CGSize {
        switch shape {
        case .thinCircle, .thickCircle: CGSize(width: 40, height: 40)
        case .roundedRect: CGSize(width: 148, height: 60)
        case .diamond: CGSize(width: 50, height: 50)
        }
    }
}

/// Where the rows, the lanes and the gaps between columns sit. Nodes never reach into a gap or a lane, so arrows drawn
/// there cross no node.
private struct DiagramGrid {
    let columns: Int, rows: Int, above: Int, below: Int
    /// Room left of the first column for the gap arrows climb into it.
    static let margin: CGFloat = 16

    var top: CGFloat { above > 0 ? CGFloat(above) * UserFlowDiagram.lane + 6 : 0 }
    var bottom: CGFloat { top + CGFloat(rows) * UserFlowDiagram.cell.height }
    var size: CGSize {
        CGSize(width: Self.margin * 2 + CGFloat(columns) * UserFlowDiagram.cell.width,
               height: bottom + (below > 0 ? CGFloat(below) * UserFlowDiagram.lane + 6 : 0))
    }

    func center(_ cell: UserFlowLayout.Cell) -> CGPoint {
        CGPoint(x: Self.margin + (CGFloat(cell.column) + 0.5) * UserFlowDiagram.cell.width,
                y: top + (CGFloat(cell.row) + 0.5) * UserFlowDiagram.cell.height)
    }

    /// The middle of the gap left of a column. A lane's arrow is nudged off it, so it never shares a vertical line with
    /// the arrows that turn there or with the next lanes.
    func gap(before column: Int, lane: Int? = nil) -> CGFloat {
        let nudge: [CGFloat] = [-6, 6, -3, 3]
        return Self.margin + CGFloat(column) * UserFlowDiagram.cell.width + (lane.map { nudge[$0 % nudge.count] } ?? 0)
    }

    func laneY(_ route: DiagramRoute) -> CGFloat? {
        switch route {
        case .direct: nil
        case .above(let lane): top - 6 - CGFloat(lane) * UserFlowDiagram.lane - UserFlowDiagram.lane / 2
        case .below(let lane): bottom + 6 + CGFloat(lane) * UserFlowDiagram.lane + UserFlowDiagram.lane / 2
        }
    }
}

/// The arrows, drawn in the Canvas under the nodes. Every one is a solid sequence flow that leaves its source on the right
/// and enters its target from the left.
private enum DiagramArrow {
    static func draw(_ edge: DiagramEdge, route: DiagramRoute, grid: DiagramGrid, shapes: [UserFlowLayout.Cell: UserFlowShape],
                     in context: inout GraphicsContext) {
        let from = grid.center(edge.from), to = grid.center(edge.to)
        let start = CGPoint(x: from.x + UserFlowDiagram.size(shapes[edge.from] ?? .roundedRect).width / 2, y: from.y)
        let tip = CGPoint(x: to.x - UserFlowDiagram.size(shapes[edge.to] ?? .roundedRect).width / 2, y: to.y)
        var path = Path()
        path.move(to: start)
        let labelAt: CGPoint
        if let y = grid.laneY(route) {
            let lane: Int = switch route { case .above(let n), .below(let n): n; case .direct: 0 }
            let out = grid.gap(before: edge.from.column + 1, lane: lane)
            let into = grid.gap(before: edge.to.column, lane: lane)
            path.addLine(to: CGPoint(x: out, y: start.y))
            path.addLine(to: CGPoint(x: out, y: y))
            path.addLine(to: CGPoint(x: into, y: y))
            path.addLine(to: CGPoint(x: into, y: tip.y))
            labelAt = CGPoint(x: (out + into) / 2, y: y)
        } else {
            let turn = grid.gap(before: edge.to.column)
            if start.y != tip.y {
                path.addLine(to: CGPoint(x: turn, y: start.y))
                path.addLine(to: CGPoint(x: turn, y: tip.y))
            }
            labelAt = start.y == tip.y ? CGPoint(x: (start.x + tip.x) / 2, y: start.y - 9) : CGPoint(x: turn, y: (start.y + tip.y) / 2)
        }
        path.addLine(to: tip)
        let ink = Color.secondary
        context.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))

        var head = Path()
        head.move(to: tip)
        head.addLine(to: CGPoint(x: tip.x - 8, y: tip.y - 4.5))
        head.addLine(to: CGPoint(x: tip.x - 8, y: tip.y + 4.5))
        head.closeSubpath()
        context.fill(head, with: .color(ink))

        if let label = edge.label {
            // On a plate of the panel's colour, so the label stays readable over a line.
            let text = context.resolve(Text(verbatim: label).font(.caption2).foregroundStyle(.secondary))
            let size = text.measure(in: CGSize(width: 140, height: 40))
            let plate = CGRect(x: labelAt.x - size.width / 2 - 3, y: labelAt.y - size.height / 2 - 1, width: size.width + 6, height: size.height + 2)
            context.fill(Path(roundedRect: plate, cornerRadius: 3), with: .color(.panel))
            context.draw(text, at: labelAt, anchor: .center)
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
