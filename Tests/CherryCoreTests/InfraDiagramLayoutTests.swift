import CherryCore
import Testing

// CF-623: where each infra item sits beside the user flow, the mark it carries and the support list under it.

@Suite struct InfraDiagramLayoutTests {
    typealias Item = InfraDiagram.Item

    /// One item of each kind, in an order that is not the columns' order, every change, one fake and two support items.
    static let sample = InfraDiagram(
        items: [
            Item(id: "db", kind: .database, label: "Carts table", detail: "A table for saved carts", change: .added),
            Item(id: "api", kind: .service, label: "Cart API", detail: "The cart service", change: .changed),
            Item(id: "web", kind: .web, label: "Storefront", detail: "The shop's web app", change: .changed),
            Item(id: "pay", kind: .external, label: "Payments", detail: "A stub of the payment provider", change: .added, fake: true),
            Item(id: "fn", kind: .function, label: "Merge carts", detail: "Merges a guest cart on sign in", change: .added),
            Item(id: "q", kind: .queue, label: "Cart events", detail: "Events when a cart changes", change: .added),
            Item(id: "cache", kind: .cache, label: "Session cache", detail: "The old session cache", change: .removed),
            Item(id: "files", kind: .storage, label: "Cart exports", detail: "A bucket for exports", change: .added),
        ],
        links: [InfraDiagram.Link(from: "web", to: "api", label: "HTTPS"), InfraDiagram.Link(from: "api", to: "db"),
                InfraDiagram.Link(from: "api", to: "ghost")],
        support: [InfraDiagram.Support(label: "DNS record for carts", change: .added),
                  InfraDiagram.Support(label: "IAM role of the old cache", change: .removed)])

    @Test("CF-623 each kind goes in the column of its role") func columnByKind() {
        #expect(InfraDiagramLayout.column(.web) == .entry)
        for kind in [Item.Kind.service, .function, .queue] { #expect(InfraDiagramLayout.column(kind) == .middle) }
        for kind in [Item.Kind.database, .cache, .storage] { #expect(InfraDiagramLayout.column(kind) == .data) }
        #expect(InfraDiagramLayout.column(.external) == .outside)
        #expect(InfraDiagramLayout.Column.allCases == [.entry, .middle, .data, .outside])

        let layout = InfraDiagramLayout(Self.sample)
        func box(_ id: String) -> InfraDiagramLayout.Box? { layout.boxes.first { $0.id == id } }
        #expect(box("web")?.column == .entry)
        #expect(box("api")?.column == .middle && box("fn")?.column == .middle && box("q")?.column == .middle)
        #expect(box("db")?.column == .data && box("cache")?.column == .data && box("files")?.column == .data)
        #expect(box("pay")?.column == .outside)
        // Rows follow the order the items were written in, within each column.
        #expect([box("api")?.row, box("fn")?.row, box("q")?.row] == [0, 1, 2])
        #expect([box("db")?.row, box("cache")?.row, box("files")?.row] == [0, 1, 2])
        #expect(box("web")?.row == 0 && box("pay")?.row == 0)
        #expect(layout.columns == 4 && layout.rows == 3)
    }

    @Test("CF-623 each item carries the mark of its change") func markByChange() {
        #expect(InfraDiagram.Change.added.mark == "+")
        #expect(InfraDiagram.Change.changed.mark == "~")
        #expect(InfraDiagram.Change.removed.mark == "−")
        let layout = InfraDiagramLayout(Self.sample)
        for item in Self.sample.items {
            let box = layout.boxes.first { $0.id == item.id }
            #expect(box?.change == item.change && box?.mark == item.change.mark, "\(item.id)")
            #expect(box?.label == item.label && box?.detail == item.detail && box?.kind == item.kind, "\(item.id)")
        }
    }

    @Test("CF-623 a fake item is flagged and the others are not") func fakeFlagged() {
        let layout = InfraDiagramLayout(Self.sample)
        #expect(layout.boxes.filter(\.fake).map(\.id) == ["pay"])
    }

    @Test("CF-623 support stays out of the boxes, in order, with its mark") func supportApart() {
        let layout = InfraDiagramLayout(Self.sample)
        #expect(layout.boxes.count == Self.sample.items.count)
        #expect(layout.support.map(\.label) == ["DNS record for carts", "IAM role of the old cache"])
        #expect(layout.support.map(\.mark) == ["+", "−"])
        #expect(layout.support.map(\.change) == [.added, .removed])
        #expect(!layout.boxes.contains { b in layout.support.contains { $0.label == b.label } })
    }

    @Test("CF-623 arrows join known boxes only") func arrows() {
        let layout = InfraDiagramLayout(Self.sample)
        #expect(layout.arrows == [InfraDiagramLayout.Arrow(from: "web", to: "api", label: "HTTPS"), InfraDiagramLayout.Arrow(from: "api", to: "db", label: nil)])
    }

    @Test("CF-623 only columns with a box are drawn, in role order") func shownColumns() {
        #expect(InfraDiagramLayout(Self.sample).shownColumns == [.entry, .middle, .data, .outside])
        let two = InfraDiagram(items: [Item(id: "d", kind: .database, label: "Data", detail: "", change: .added),
                                       Item(id: "w", kind: .web, label: "Site", detail: "", change: .changed)])
        #expect(InfraDiagramLayout(two).shownColumns == [.entry, .data])
    }

    @Test("CF-623 a repeated id keeps its first item") func repeatedID() {
        let diagram = InfraDiagram(items: [Item(id: "a", kind: .web, label: "One", detail: "", change: .added),
                                           Item(id: "a", kind: .database, label: "Two", detail: "", change: .removed)])
        let layout = InfraDiagramLayout(diagram)
        #expect(layout.boxes.map(\.label) == ["One"])
    }

    @Test("CF-623 the same diagram always gives the same layout") func stable() {
        #expect(InfraDiagramLayout(Self.sample) == InfraDiagramLayout(Self.sample))
        var shuffled = Self.sample
        shuffled.support.reverse()
        #expect(InfraDiagramLayout(shuffled).boxes == InfraDiagramLayout(Self.sample).boxes)
    }

    @Test("CF-623 side by side from 900 pt, stacked below") func arrangement() {
        #expect(InfraDiagramLayout.sideBySideMinWidth == 900)
        #expect(InfraDiagramLayout.arrangement(width: 899) == .stacked)
        #expect(InfraDiagramLayout.arrangement(width: 899.9) == .stacked)
        #expect(InfraDiagramLayout.arrangement(width: 900) == .sideBySide)
        #expect(InfraDiagramLayout.arrangement(width: 1400) == .sideBySide)
        #expect(InfraDiagramLayout.arrangement(width: 0) == .stacked)
    }
}
