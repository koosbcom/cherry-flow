import Foundation

extension InfraDiagram.Change {
    /// The sign shown on an item or a support line: + added, ~ changed, − removed.
    public var mark: String {
        switch self {
        case .added: "+"
        case .changed: "~"
        case .removed: "−"
        }
    }
}

/// Where each infra item sits, in whole cells, with its mark; the arrows between known items; and the support list,
/// which is never drawn as a box. No CoreGraphics, so it builds on Linux and iOS too.
public struct InfraDiagramLayout: Equatable, Sendable {
    /// Columns by role, left to right: what users reach, what runs, what keeps data, what is outside.
    public enum Column: Int, CaseIterable, Comparable, Sendable {
        case entry, middle, data, outside
        public static func < (a: Column, b: Column) -> Bool { a.rawValue < b.rawValue }
    }

    /// How the user flow and the infra diagram share the space that holds them.
    public enum Arrangement: Equatable, Sendable { case sideBySide, stacked }

    /// From this width (in points) of the area that holds both diagrams, they sit side by side; below it, infra goes under the flow.
    public static let sideBySideMinWidth: Double = 900

    public static func arrangement(width: Double) -> Arrangement {
        width >= sideBySideMinWidth ? .sideBySide : .stacked
    }

    public static func column(_ kind: InfraDiagram.Item.Kind) -> Column {
        switch kind {
        case .web: .entry
        case .service, .function, .queue: .middle
        case .database, .cache, .storage: .data
        case .external: .outside
        }
    }

    public struct Box: Equatable, Sendable {
        public var id: String
        public var kind: InfraDiagram.Item.Kind
        public var label: String
        public var detail: String
        public var change: InfraDiagram.Change
        public var mark: String
        public var fake: Bool
        public var column: Column
        public var row: Int
    }

    public struct Arrow: Equatable, Sendable {
        public var from: String
        public var to: String
        public var label: String?
        public init(from: String, to: String, label: String?) { self.from = from; self.to = to; self.label = label }
    }

    public struct SupportRow: Equatable, Sendable {
        public var label: String
        public var change: InfraDiagram.Change
        public var mark: String
    }

    /// In the order the items were written; the first item of a repeated id wins.
    public var boxes: [Box]
    /// Links whose two ends are boxes, in the order they were written.
    public var arrows: [Arrow]
    /// Support items in the order they were written, for the list under the diagram.
    public var support: [SupportRow]

    /// How many roles there are: four, whatever the diagram holds.
    public var columns: Int { Column.allCases.count }
    /// The columns that hold at least one box, left to right, so the drawing leaves no empty column.
    public var shownColumns: [Column] { Column.allCases.filter { c in boxes.contains { $0.column == c } } }
    /// The tallest column's count of boxes.
    public var rows: Int { (boxes.map(\.row).max() ?? -1) + 1 }

    /// The row is the item's order of arrival in its column. The same diagram always gives the same layout.
    public init(_ diagram: InfraDiagram) {
        var seen = Set<String>()
        var next: [Column: Int] = [:]
        var boxes: [Box] = []
        for item in diagram.items where seen.insert(item.id).inserted {
            let column = Self.column(item.kind)
            let row = next[column, default: 0]
            next[column] = row + 1
            boxes.append(Box(id: item.id, kind: item.kind, label: item.label, detail: item.detail, change: item.change,
                             mark: item.change.mark, fake: item.fake, column: column, row: row))
        }
        self.boxes = boxes
        arrows = diagram.links.filter { seen.contains($0.from) && seen.contains($0.to) }
            .map { Arrow(from: $0.from, to: $0.to, label: $0.label) }
        support = diagram.support.map { SupportRow(label: $0.label, change: $0.change, mark: $0.change.mark) }
    }
}
