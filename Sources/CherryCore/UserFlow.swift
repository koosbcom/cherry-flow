import Foundation

/// Longest short label a node may carry, in characters. The full text stays in `detail`.
public let userFlowLabelMax = 32
/// Longest full text of a node, in characters.
public let userFlowDetailMax = 400
/// How many nodes and arrows a flow may have.
public let userFlowNodeRange = 2...12
public let userFlowEdgeRange = 1...20

/// The user's path through a feature, drawn later in BPMN notation: start, tasks, gateways and ends joined by sequence arrows.
/// Plain JSON, no BPMN XML.
public struct UserFlow: Codable, Equatable, Sendable {
    public struct Node: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, CaseIterable, Sendable { case start, task, gateway, end }
        public var id: String
        public var kind: Kind
        /// Short text shown inside the shape.
        public var label: String
        /// The full text, shown on demand.
        public var detail: String
        public init(id: String, kind: Kind, label: String, detail: String) {
            self.id = id; self.kind = kind; self.label = label; self.detail = detail
        }
    }

    /// A sequence arrow.
    public struct Edge: Codable, Equatable, Sendable {
        public var from: String
        public var to: String
        /// Shown on the arrow, such as a gateway's "yes".
        public var label: String?
        public init(from: String, to: String, label: String? = nil) { self.from = from; self.to = to; self.label = label }
    }

    public var nodes: [Node]
    public var edges: [Edge]
    public init(nodes: [Node], edges: [Edge]) { self.nodes = nodes; self.edges = edges }

    /// What is wrong with it, in English for machines and logs. Empty means valid.
    public func validate() -> [String] {
        var problems: [String] = []
        if nodes.count < userFlowNodeRange.lowerBound { problems.append("too few nodes: \(nodes.count) < \(userFlowNodeRange.lowerBound)") }
        if nodes.count > userFlowNodeRange.upperBound { problems.append("too many nodes: \(nodes.count) > \(userFlowNodeRange.upperBound)") }
        if edges.count < userFlowEdgeRange.lowerBound { problems.append("too few edges: \(edges.count) < \(userFlowEdgeRange.lowerBound)") }
        if edges.count > userFlowEdgeRange.upperBound { problems.append("too many edges: \(edges.count) > \(userFlowEdgeRange.upperBound)") }

        var seen = Set<String>(), duplicated = Set<String>()
        for node in nodes {
            if node.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("empty node id")
            } else if !seen.insert(node.id).inserted, duplicated.insert(node.id).inserted {
                problems.append("duplicate node id: \(node.id)")
            }
            if node.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("empty label: \(node.id)")
            } else if node.label.count > userFlowLabelMax {
                problems.append("label too long: \(node.id) (\(node.label.count) > \(userFlowLabelMax))")
            }
            if node.detail.count > userFlowDetailMax {
                problems.append("detail too long: \(node.id) (\(node.detail.count) > \(userFlowDetailMax))")
            }
        }

        for edge in edges {
            for end in [edge.from, edge.to] where !seen.contains(end) {
                problems.append("edge \(edge.from) -> \(edge.to): unknown node \(end)")
            }
            if let label = edge.label {
                if label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    problems.append("empty edge label: \(edge.from) -> \(edge.to)")
                } else if label.count > userFlowLabelMax {
                    problems.append("edge label too long: \(edge.from) -> \(edge.to) (\(label.count) > \(userFlowLabelMax))")
                }
            }
        }

        let starts = nodes.filter { $0.kind == .start }.map(\.id)
        if starts.isEmpty { problems.append("no start node") }
        if starts.count > 1 { problems.append("more than one start node: \(starts.joined(separator: ", "))") }
        if !nodes.contains(where: { $0.kind == .end }) { problems.append("no end node") }

        // Reachability only means something once there is a start to walk from.
        if !starts.isEmpty {
            // Only arrows whose two ends exist count: a loose arrow is no path.
            let joined = edges.filter { seen.contains($0.from) && seen.contains($0.to) }
            let next = Dictionary(grouping: joined, by: \.from).mapValues { $0.map(\.to) }
            var reached = Set(starts), queue = starts
            while let id = queue.popLast() {
                for to in next[id] ?? [] where reached.insert(to).inserted { queue.append(to) }
            }
            var told = Set<String>()
            for node in nodes where !reached.contains(node.id) && told.insert(node.id).inserted {
                problems.append("unreachable node: \(node.id)")
            }
        }
        return problems
    }
}
