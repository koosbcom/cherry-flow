import CherryCore
import SwiftUI

/// The user's path through a feature in BPMN notation, left to right. Each node is a real `Button` placed over a Canvas
/// that only draws the arrows, so keyboard and VoiceOver reach every node. What it shows comes from `diagramNodes`,
/// `diagramEdges` and `diagramRoutes` in CherryCore; this file only turns their cells, ports, slots and lanes into points.
struct UserFlowDiagram: View {
    let flow: UserFlow

    /// Fixed node size: wide flows scroll sideways instead of shrinking.
    static let face = CGSize(width: 152, height: 96)
    /// Height of a row; the space between faces is where rows of arrows pass.
    static let rowHeight: CGFloat = 108
    /// Height of each arrow's own lane above or under the rows.
    static let lane: CGFloat = 18
    /// Space between two legs side by side in a gap.
    static let slot: CGFloat = 7

    var body: some View {
        let nodes = diagramNodes(flow)
        let edges = diagramEdges(flow)
        let routes = diagramRoutes(edges)
        let shapes = Dictionary(nodes.map { (UserFlowLayout.Cell(column: $0.column, row: $0.row), $0.shape) }, uniquingKeysWith: { a, _ in a })
        let grid = DiagramGrid(columns: (nodes.map(\.column).max() ?? 0) + 1, rows: (nodes.map(\.row).max() ?? 0) + 1,
                               routes: routes)
        let arrows = zip(edges, routes).map { DiagramArrow(edge: $0, route: $1, grid: grid, shapes: shapes) }

        ScrollView(.horizontal) {
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in arrows.forEach { $0.drawLine(in: &context) } }
                    .frame(width: grid.size.width, height: grid.size.height)
                    .accessibilityHidden(true)

                ForEach(nodes, id: \.id) { node in
                    DiagramNodeButton(node: node)
                        .position(grid.center(UserFlowLayout.Cell(column: node.column, row: node.row)))
                }

                // Labels go over the nodes, so a node never hides the label of an arrow that passes it.
                Canvas { context, _ in arrows.forEach { $0.drawLabel(in: &context) } }
                    .frame(width: grid.size.width, height: grid.size.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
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

/// Where the rows, the lanes and the gaps between columns sit. Each gap is wide enough for all of its legs, and nodes
/// never reach into a gap or a lane, so arrows drawn there cross no node.
private struct DiagramGrid {
    let rows: Int
    /// The left edge of each gap; gap `c` is left of column `c`, and the last one is right of the last column.
    let gapLeft: [CGFloat]
    let gapWidth: [CGFloat]
    let slots: [Int: Int]
    let top: CGFloat
    let bottom: CGFloat
    let size: CGSize

    init(columns: Int, rows: Int, routes: [DiagramRoute]) {
        self.rows = rows
        let slots = diagramGapSlots(routes)
        self.slots = slots
        var left: [CGFloat] = [], width: [CGFloat] = [], x: CGFloat = 0
        for gap in 0...columns {
            let w = max(28, CGFloat((slots[gap] ?? 0) + 1) * UserFlowDiagram.slot)
            left.append(x); width.append(w)
            x += w + (gap < columns ? UserFlowDiagram.face.width : 0)
        }
        gapLeft = left; gapWidth = width
        let above = routes.filter { if case .above = $0.lane { true } else { false } }.count
        let below = routes.filter { if case .below = $0.lane { true } else { false } }.count
        top = above > 0 ? CGFloat(above) * UserFlowDiagram.lane + 6 : 0
        bottom = top + CGFloat(rows) * UserFlowDiagram.rowHeight
        size = CGSize(width: x, height: bottom + (below > 0 ? CGFloat(below) * UserFlowDiagram.lane + 6 : 0))
    }

    func center(_ cell: UserFlowLayout.Cell) -> CGPoint {
        CGPoint(x: gapLeft[cell.column] + gapWidth[cell.column] + UserFlowDiagram.face.width / 2,
                y: top + (CGFloat(cell.row) + 0.5) * UserFlowDiagram.rowHeight)
    }

    /// The x of a leg: the legs of one gap sit side by side, centred in it.
    func x(_ leg: DiagramLeg) -> CGFloat {
        let count = CGFloat(slots[leg.gap] ?? 1)
        return gapLeft[leg.gap] + gapWidth[leg.gap] / 2 + (CGFloat(leg.slot) - (count - 1) / 2) * UserFlowDiagram.slot
    }

    func laneY(_ lane: DiagramRoute.Lane) -> CGFloat? {
        switch lane {
        case .none: nil
        case .above(let n): top - 6 - CGFloat(n) * UserFlowDiagram.lane - UserFlowDiagram.lane / 2
        case .below(let n): bottom + 6 + CGFloat(n) * UserFlowDiagram.lane + UserFlowDiagram.lane / 2
        }
    }
}

/// One arrow, a solid sequence flow: it leaves its source's right side at its own port, climbs or drops only in the gaps,
/// and enters its target's left side at its own port.
private struct DiagramArrow {
    let path: Path
    let tip: CGPoint
    let label: String?
    let labelAt: CGPoint

    init(edge: DiagramEdge, route: DiagramRoute, grid: DiagramGrid, shapes: [UserFlowLayout.Cell: UserFlowShape]) {
        let start = Self.port(route.outPort, of: route.outPorts, on: shapes[edge.from] ?? .roundedRect, at: grid.center(edge.from), side: 1)
        let tip = Self.port(route.inPort, of: route.inPorts, on: shapes[edge.to] ?? .roundedRect, at: grid.center(edge.to), side: -1)
        var path = Path()
        path.move(to: start)
        var labelAt = CGPoint(x: (start.x + tip.x) / 2, y: start.y - 9)
        if let y = grid.laneY(route.lane), let out = route.outLeg.map(grid.x), let into = route.inLeg.map(grid.x) {
            path.addLine(to: CGPoint(x: out, y: start.y))
            path.addLine(to: CGPoint(x: out, y: y))
            path.addLine(to: CGPoint(x: into, y: y))
            path.addLine(to: CGPoint(x: into, y: tip.y))
            labelAt = CGPoint(x: (out + into) / 2, y: y)
        } else if let turn = route.outLeg.map(grid.x) {
            path.addLine(to: CGPoint(x: turn, y: start.y))
            path.addLine(to: CGPoint(x: turn, y: tip.y))
            labelAt = CGPoint(x: turn, y: (start.y + tip.y) / 2)
        }
        path.addLine(to: tip)
        self.path = path; self.tip = tip; self.label = edge.label; self.labelAt = labelAt
    }

    /// A point on the right (`side` 1) or left (-1) edge of a shape, ports spread top to bottom around its middle.
    static func port(_ index: Int, of count: Int, on shape: UserFlowShape, at center: CGPoint, side: CGFloat) -> CGPoint {
        let size = UserFlowDiagram.size(shape)
        let reach: CGFloat = switch shape { case .roundedRect: 24; case .diamond: 16; case .thinCircle, .thickCircle: 14 }
        let step = count > 1 ? min(12, 2 * reach / CGFloat(count - 1)) : 0
        let dy = (CGFloat(index) - CGFloat(count - 1) / 2) * step
        let half: CGFloat = switch shape {
        case .roundedRect: size.width / 2
        case .diamond: size.width / 2 - abs(dy)
        case .thinCircle, .thickCircle: (pow(size.width / 2, 2) - dy * dy).squareRoot()
        }
        return CGPoint(x: center.x + side * half, y: center.y + dy)
    }

    func drawLine(in context: inout GraphicsContext) {
        let ink = Color.secondary
        context.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        var head = Path()
        head.move(to: tip)
        head.addLine(to: CGPoint(x: tip.x - 8, y: tip.y - 4.5))
        head.addLine(to: CGPoint(x: tip.x - 8, y: tip.y + 4.5))
        head.closeSubpath()
        context.fill(head, with: .color(ink))
    }

    /// On a plate of the panel's colour, so the label stays readable over a line.
    func drawLabel(in context: inout GraphicsContext) {
        guard let label else { return }
        let text = context.resolve(Text(verbatim: label).font(.caption2).foregroundStyle(.secondary))
        let size = text.measure(in: CGSize(width: 140, height: 40))
        let plate = CGRect(x: labelAt.x - size.width / 2 - 3, y: labelAt.y - size.height / 2 - 1, width: size.width + 6, height: size.height + 2)
        context.fill(Path(roundedRect: plate, cornerRadius: 3), with: .color(.panel))
        context.draw(text, at: labelAt, anchor: .center)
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
                label.frame(width: UserFlowDiagram.face.width).offset(y: size.height / 2 + 14)
            }
        }
        .frame(width: max(size.width, 44), height: max(size.height, 44))
        .frame(width: UserFlowDiagram.face.width, height: UserFlowDiagram.face.height)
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
    var action: TileAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            text
            if let action {
                Button(action.title, action: action.run)
                    .buttonStyle(.borderedProminent)
                    .padding([.horizontal, .bottom], 16)
            }
        }
        .frame(width: 320)
    }

    private var text: some View {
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
        .frame(maxHeight: 400)
    }
}
