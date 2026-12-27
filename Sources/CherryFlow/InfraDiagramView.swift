import CherryCore
import SwiftUI

/// The user flow and the infra diagram of one plan or deliverable. Side by side, flow on the left, when the width they get
/// is at least `InfraDiagramLayout.sideBySideMinWidth`; otherwise infra goes under the flow. With only one, it shows alone.
struct FlowAndInfra: View {
    let flow: UserFlow?
    let infra: InfraDiagram?
    @State private var width: CGFloat = 0

    var body: some View {
        Group {
            if let flow, let infra {
                if InfraDiagramLayout.arrangement(width: Double(width)) == .sideBySide {
                    HStack(alignment: .top, spacing: 24) {
                        UserFlowDiagram(flow: flow).frame(maxWidth: .infinity, alignment: .leading)
                        InfraDiagramView(diagram: infra).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 20) {
                        UserFlowDiagram(flow: flow)
                        InfraDiagramView(diagram: infra)
                    }
                }
            } else if let flow {
                UserFlowDiagram(flow: flow)
            } else if let infra {
                InfraDiagramView(diagram: infra)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // The room both diagrams share, which the infra diagram probe measures before it checks where they sit.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("flow-and-infra")
    }
}

/// What a delivery adds, changes or removes in the infrastructure: one box per item in the column of its role, arrows for
/// the links, and the support items listed under it. Where things go comes from `InfraDiagramLayout` in CherryCore.
struct InfraDiagramView: View {
    let diagram: InfraDiagram

    static let box = CGSize(width: 132, height: 64)
    static let columnGap: CGFloat = 44
    static let rowGap: CGFloat = 22
    /// How far a loop or a row-skipping route goes into the gap beside a box: a third of it, so it never shares a line
    /// with the column-skipping arrows that turn at the gap's middle.
    static let side: CGFloat = columnGap / 3

    var body: some View {
        let layout = InfraDiagramLayout(diagram)
        let grid = InfraGrid(layout: layout)
        VStack(alignment: .leading, spacing: 14) {
            ScrollView(.horizontal) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for arrow in layout.arrows { grid.draw(arrow, in: &context) }
                    }
                    .frame(width: grid.size.width, height: grid.size.height)
                    .accessibilityHidden(true)

                    ForEach(layout.boxes, id: \.id) { box in
                        InfraBoxButton(box: box).position(grid.center(box))
                    }
                }
                .frame(width: grid.size.width, height: grid.size.height, alignment: .topLeading)
            }
            .scrollIndicators(.automatic)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Infrastructure", tableName: "InfraDiagram", bundle: .cherry))
            .accessibilityIdentifier("infra-diagram")

            if !layout.support.isEmpty { InfraSupportList(rows: layout.support) }
        }
    }
}

/// Points for the cells of an `InfraDiagramLayout`; only the columns that hold a box take room.
private struct InfraGrid {
    let columnIndex: [InfraDiagramLayout.Column: Int]
    /// By id; the layout already keeps only the first box of an id.
    let boxes: [String: InfraDiagramLayout.Box]
    /// The rightmost column shown: a loop's label there has the room reserved right of the canvas.
    let lastColumn: InfraDiagramLayout.Column?
    let size: CGSize

    init(layout: InfraDiagramLayout) {
        let shown = layout.shownColumns
        let byID = Dictionary(layout.boxes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        boxes = byID
        columnIndex = Dictionary(uniqueKeysWithValues: shown.enumerated().map { ($1, $0) })
        let columns = CGFloat(max(shown.count, 1)), rows = CGFloat(max(layout.rows, 1))
        // A loop's label sits right of the loop; on the last column nothing is there, so when a loop there has a label the
        // canvas grows by the full width the canvas wraps a label at, with its plate's margins, beyond the side lane.
        lastColumn = shown.last
        let lastColumn = shown.last
        let labelledLoop = layout.arrows.contains { $0.from == $0.to && $0.label != nil && byID[$0.from]?.column == lastColumn }
        let trail = labelledLoop ? InfraGrid.labelWidth + 5 : 0
        // A side lane left of the first column for row-skipping routes and one right of the last for loops.
        size = CGSize(width: columns * InfraDiagramView.box.width + (columns - 1) * InfraDiagramView.columnGap + 2 * InfraDiagramView.side + 8 + trail,
                      height: rows * InfraDiagramView.box.height + rows * InfraDiagramView.rowGap + 8) // the last gap holds the lane under the bottom row
    }

    /// The width the canvas wraps an arrow's label at.
    static let labelWidth: CGFloat = 120

    func center(_ box: InfraDiagramLayout.Box) -> CGPoint {
        let c = CGFloat(columnIndex[box.column] ?? 0)
        return CGPoint(x: 4 + InfraDiagramView.side + c * (InfraDiagramView.box.width + InfraDiagramView.columnGap) + InfraDiagramView.box.width / 2,
                       y: 4 + CGFloat(box.row) * (InfraDiagramView.box.height + InfraDiagramView.rowGap) + InfraDiagramView.box.height / 2)
    }

    /// An arrow from the edge of one box to the edge of the other: straight between neighbouring columns or rows; one that
    /// skips a column turns in the gaps and passes in the space under its source's row, and one that skips a row in its
    /// column goes round by the gap on its left, so none crosses a box. A link from an item to itself is a loop on its right.
    func draw(_ arrow: InfraDiagramLayout.Arrow, in context: inout GraphicsContext) {
        guard let from = boxes[arrow.from], let to = boxes[arrow.to] else { return }
        let a = center(from), b = center(to)
        let half = CGSize(width: InfraDiagramView.box.width / 2, height: InfraDiagramView.box.height / 2)
        let span = (columnIndex[to.column] ?? 0) - (columnIndex[from.column] ?? 0)
        let side = InfraDiagramView.side
        let loop = arrow.from == arrow.to
        var points: [CGPoint]
        if loop {
            // Under the middle of the right edge, where an arrow from the right comes in, and clear of the mark above.
            let edge = a.x + half.width
            points = [CGPoint(x: edge, y: a.y + 4), CGPoint(x: edge + side, y: a.y + 4), CGPoint(x: edge + side, y: a.y + 24),
                      CGPoint(x: edge, y: a.y + 24)]
        } else if span == 0, abs(to.row - from.row) > 1 {
            // Away from the straight arrows between neighbouring rows, which run down the middle of the column, and off the
            // middle of the left edges, where arrows from the column before come in.
            let edge = a.x - half.width, down: CGFloat = b.y > a.y ? 1 : -1
            points = [CGPoint(x: edge, y: a.y + down * 12), CGPoint(x: edge - side, y: a.y + down * 12),
                      CGPoint(x: edge - side, y: b.y - down * 12), CGPoint(x: edge, y: b.y - down * 12)]
        } else if span == 0 {
            let down: CGFloat = b.y > a.y ? 1 : -1
            points = [CGPoint(x: a.x, y: a.y + down * half.height), CGPoint(x: b.x, y: b.y - down * half.height)]
        } else {
            let right: CGFloat = span > 0 ? 1 : -1
            let start = CGPoint(x: a.x + right * half.width, y: a.y)
            let tip = CGPoint(x: b.x - right * half.width, y: b.y)
            if abs(span) == 1 {
                points = [start, tip]
            } else {
                let outX = start.x + right * InfraDiagramView.columnGap / 2
                let inX = tip.x - right * InfraDiagramView.columnGap / 2
                let laneY = a.y + half.height + InfraDiagramView.rowGap / 2
                points = [start, CGPoint(x: outX, y: start.y), CGPoint(x: outX, y: laneY), CGPoint(x: inX, y: laneY),
                          CGPoint(x: inX, y: tip.y), tip]
            }
        }
        let start = points[0], tip = points[points.count - 1], before = points[points.count - 2]
        var line = Path()
        line.addLines(points)
        context.stroke(line, with: .color(.secondary), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
        let angle = atan2(tip.y - before.y, tip.x - before.x)
        var head = Path()
        head.move(to: tip)
        for turn in [CGFloat.pi - 0.5, CGFloat.pi + 0.5] {
            head.addLine(to: CGPoint(x: tip.x + 8 * cos(angle + turn), y: tip.y + 8 * sin(angle + turn)))
        }
        head.closeSubpath()
        context.fill(head, with: .color(.secondary))
        if let label = arrow.label {
            let text = context.resolve(Text(verbatim: label).font(.caption2).foregroundStyle(.secondary))
            // On the last column a loop's label has the reserved room right of the loop, beside the middle of its box, and the
            // box's height, so a long one wraps to more lines rather than being cut. Elsewhere the gap to the next column is
            // narrow, so it sits over the loop, under the box's mark; any other label over its arrow's first stretch.
            let reserved = loop && from.column == lastColumn
            let measured = text.measure(in: CGSize(width: InfraGrid.labelWidth, height: reserved ? InfraDiagramView.box.height - 4 : 30))
            var at = reserved ? CGPoint(x: start.x + side + 3 + measured.width / 2 + 3, y: a.y)
                : loop ? CGPoint(x: start.x + side / 2 + measured.width / 2 - 4, y: start.y - 3 - measured.height / 2)
                : CGPoint(x: (start.x + points[1].x) / 2, y: (start.y + points[1].y) / 2 - 9)
            // Never past the canvas's edges, where it would be cut.
            let halfPlate = measured.width / 2 + 3
            at.x = min(max(at.x, halfPlate + 1), size.width - halfPlate - 1)
            let plate = CGRect(x: at.x - measured.width / 2 - 3, y: at.y - measured.height / 2 - 1, width: measured.width + 6, height: measured.height + 2)
            context.fill(Path(roundedRect: plate, cornerRadius: 3), with: .color(.panel))
            // Drawn into its measured box, so a long label wraps there instead of running on one line past both ends.
            context.draw(text, in: plate.insetBy(dx: 3, dy: 1))
        }
    }
}

/// Colours and words for a change, shared by the boxes and the support list.
private extension InfraDiagram.Change {
    var color: Color {
        switch self {
        case .added: Color(red: 0.40, green: 0.82, blue: 0.48)
        case .changed: .amber
        case .removed: Color(red: 1.00, green: 0.42, blue: 0.42)
        }
    }

    var word: String {
        switch self {
        case .added: String(localized: "added", table: "InfraDiagram", bundle: .cherry)
        case .changed: String(localized: "changed", table: "InfraDiagram", bundle: .cherry)
        case .removed: String(localized: "removed", table: "InfraDiagram", bundle: .cherry)
        }
    }
}

private extension InfraDiagram.Item.Kind {
    var symbol: String {
        switch self {
        case .web: "globe"
        case .service: "server.rack"
        case .function: "function"
        case .queue: "tray.full"
        case .database: "cylinder.split.1x2"
        case .cache: "bolt.horizontal"
        case .storage: "archivebox"
        case .external: "cloud"
        }
    }

    var word: String {
        switch self {
        case .web: String(localized: "web", table: "InfraDiagram", bundle: .cherry)
        case .service: String(localized: "service", table: "InfraDiagram", bundle: .cherry)
        case .function: String(localized: "function", table: "InfraDiagram", bundle: .cherry)
        case .queue: String(localized: "queue", table: "InfraDiagram", bundle: .cherry)
        case .database: String(localized: "database", table: "InfraDiagram", bundle: .cherry)
        case .cache: String(localized: "cache", table: "InfraDiagram", bundle: .cherry)
        case .storage: String(localized: "storage", table: "InfraDiagram", bundle: .cherry)
        case .external: String(localized: "external", table: "InfraDiagram", bundle: .cherry)
        }
    }
}

/// One item: its kind's icon, its mark and short label; dashed with a "fake" badge when it is a stand-in. A click opens
/// the full text in the same popover a `FullTextTile` opens.
private struct InfraBoxButton: View {
    let box: InfraDiagramLayout.Box
    @State private var showsFull = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var still

    private var full: String { box.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? box.label : box.detail }
    private var fakeWord: String { String(localized: "fake", table: "InfraDiagram", bundle: .cherry) }
    private var spoken: String { ([box.kind.word, box.change.word] + (box.fake ? [fakeWord] : [])).joined(separator: ", ") }

    var body: some View {
        Button { showsFull = true } label: { face }
            .buttonStyle(.plain)
            .help(full)
            .accessibilityLabel(Text(verbatim: box.label))
            .accessibilityValue(Text(verbatim: "\(spoken), \(full)"))
            .accessibilityHint(Text("Opens the full text", tableName: "InfraDiagram", bundle: .cherry))
            .accessibilityIdentifier("infra-item-\(box.id)")
            .onHover { hovering = $0 }
            .scaleEffect(hovering && !still ? 1.03 : 1)
            .animation(Motion.a(Motion.snap, still), value: hovering)
            .popover(isPresented: $showsFull, arrowEdge: .bottom) { FullTextPopover(title: box.label, full: full) }
    }

    private var face: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        let tint = box.change.color
        return HStack(spacing: 8) {
            Image(systemName: box.kind.symbol).font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: box.label)
                    .font(.callout)
                    .strikethrough(box.change == .removed, color: tint)
                    .foregroundStyle(box.change == .removed ? .secondary : .primary)
                    .lineLimit(2)
                if box.fake {
                    Text("fake", tableName: "InfraDiagram", bundle: .cherry)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.amber.opacity(0.18), in: .capsule)
                        .foregroundStyle(Color.amber)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(width: InfraDiagramView.box.width, height: InfraDiagramView.box.height)
        .background(Color.panelRaised.opacity(hovering ? 1 : 0.9), in: shape)
        .overlay {
            shape.strokeBorder(tint.opacity(hovering ? 1 : 0.8),
                               style: StrokeStyle(lineWidth: 1.5, dash: box.fake ? [5, 4] : []))
        }
        .overlay(alignment: .topTrailing) {
            Text(verbatim: box.mark)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.black)
                .frame(width: 20, height: 20)
                .background(tint, in: .circle)
                .offset(x: 7, y: -7)
                .accessibilityHidden(true)
        }
        .contentShape(shape)
    }
}

/// The support items under the diagram: DNS records, certificates, roles and rules, each with its mark.
private struct InfraSupportList: View {
    let rows: [InfraDiagramLayout.SupportRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Support items", tableName: "InfraDiagram", bundle: .cherry)
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 8) {
                    Text(verbatim: row.mark)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(row.change.color)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    Text(verbatim: row.label)
                        .font(.system(size: 13))
                        .strikethrough(row.change == .removed, color: row.change.color)
                        .foregroundStyle(row.change == .removed ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(row.label), \(row.change.word)"))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Support items", tableName: "InfraDiagram", bundle: .cherry))
        .accessibilityIdentifier("infra-support")
    }
}
