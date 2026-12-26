import Foundation

/// Where each node of a user flow sits, left to right. Whole cells, no CoreGraphics, so it builds on Linux and iOS too.
public struct UserFlowLayout: Equatable, Sendable {
    public struct Cell: Equatable, Hashable, Sendable {
        public var column: Int
        public var row: Int
        public init(column: Int, row: Int) { self.column = column; self.row = row }
    }

    /// Node id to its cell.
    public var positions: [String: Cell]
    public init(positions: [String: Cell]) { self.positions = positions }
}

extension UserFlow {
    /// The column is the longest path from the start, arrows back ignored; the row is the order of arrival in that column.
    /// The same flow always gives the same layout. Nodes the start never reaches are placed too, as if each began a path.
    public func layout() -> UserFlowLayout {
        // First node of each id wins; arrows with an unknown end are left out.
        var ids: [String] = []
        var known = Set<String>()
        for node in nodes where known.insert(node.id).inserted { ids.append(node.id) }
        let joined = edges.filter { known.contains($0.from) && known.contains($0.to) }
        var next: [String: [String]] = [:]
        for edge in joined { next[edge.from, default: []].append(edge.to) }

        // Walk from the start first, then from every node not yet seen, in the order they were written.
        let starts = nodes.filter { $0.kind == .start }.map(\.id)
        var roots: [String] = []
        var rooted = Set<String>()
        for id in starts + ids where rooted.insert(id).inserted { roots.append(id) }

        // Depth first: an arrow into a node still on the path closes a cycle and is dropped.
        var forward: [String: [String]] = [:]
        var visited = Set<String>(), onPath = Set<String>()
        var finished: [String] = []
        func visit(_ id: String) {
            visited.insert(id); onPath.insert(id)
            for to in next[id] ?? [] {
                if onPath.contains(to) { continue }
                forward[id, default: []].append(to)
                if !visited.contains(to) { visit(to) }
            }
            onPath.remove(id)
            finished.append(id)
        }
        for start in starts where !visited.contains(start) { visit(start) }
        // What the start reaches keeps the columns its own paths give; a node it never reaches cannot push them right.
        let anchored = visited
        for root in roots where !visited.contains(root) { visit(root) }

        // Longest path: reverse finishing order is a topological order of the forward arrows.
        var column: [String: Int] = [:]
        for id in finished.reversed() {
            let here = column[id] ?? 0
            column[id] = here
            for to in forward[id] ?? [] where anchored.contains(id) || !anchored.contains(to) {
                column[to] = max(column[to] ?? 0, here + 1)
            }
        }

        // Order of arrival: breadth first over the forward arrows, roots in the same order as above.
        var arrival: [String] = []
        var arrived = Set<String>()
        for root in roots where arrived.insert(root).inserted {
            var queue = [root], head = 0
            arrival.append(root)
            while head < queue.count {
                let id = queue[head]; head += 1
                for to in forward[id] ?? [] where arrived.insert(to).inserted {
                    arrival.append(to); queue.append(to)
                }
            }
        }

        var rows: [Int: Int] = [:]
        var positions: [String: UserFlowLayout.Cell] = [:]
        for id in arrival {
            let col = column[id] ?? 0
            let row = rows[col, default: 0]
            rows[col] = row + 1
            positions[id] = UserFlowLayout.Cell(column: col, row: row)
        }
        return UserFlowLayout(positions: positions)
    }
}

/// The text cut to at most `max` characters, on the last whole word that fits, with "…" added. Text that fits comes back
/// trimmed and otherwise the same. Keep the full text beside it: this is only what the shape shows.
public func shortLabel(_ text: String, max: Int = userFlowLabelMax) -> String {
    let whole = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard whole.count > max else { return whole }
    guard max > 0 else { return "" }
    // Room for the words, one character kept for "…".
    let room = whole.prefix(max - 1)
    let rest = whole.dropFirst(max - 1)
    var kept = Substring(room)
    if let after = rest.first, !after.isWhitespace {
        // The cut falls inside a word: drop it. With no whole word that fits, only "…" is left.
        kept = room.lastIndex(where: \.isWhitespace).map { room[..<$0] } ?? ""
    }
    return kept.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
}
