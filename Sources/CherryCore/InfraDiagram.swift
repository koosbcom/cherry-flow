import Foundation

/// Longest short label an infra item or link may carry, in characters. The full text stays in `detail`.
public let infraLabelMax = 32
/// Longest full text of an item, and longest support item label, in characters.
public let infraDetailMax = 400
/// How many items, links and support items a diagram may have.
public let infraItemRange = 1...15
public let infraLinkRange = 0...25
public let infraSupportRange = 0...15

/// What a delivery adds, changes or removes in the infrastructure, declared by the planner from the same diff as the code.
/// Items that are only there to make it work (DNS, certificates, IAM roles, rules) go in `support`, outside the drawing.
public struct InfraDiagram: Codable, Equatable, Sendable {
    public enum Change: String, Codable, CaseIterable, Sendable { case added, changed, removed }

    public struct Item: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, CaseIterable, Sendable { case web, service, function, queue, database, cache, storage, external }
        public var id: String
        public var kind: Kind
        /// Short text shown inside the shape.
        public var label: String
        /// The full text, shown on demand.
        public var detail: String
        public var change: Change
        /// A stand-in for the real thing, such as a stub or an emulator.
        public var fake: Bool
        public init(id: String, kind: Kind, label: String, detail: String, change: Change, fake: Bool = false) {
            self.id = id; self.kind = kind; self.label = label; self.detail = detail; self.change = change; self.fake = fake
        }
    }

    public struct Link: Codable, Equatable, Sendable {
        public var from: String
        public var to: String
        /// Shown on the line, such as "HTTPS" or "events".
        public var label: String?
        public init(from: String, to: String, label: String? = nil) { self.from = from; self.to = to; self.label = label }
    }

    /// A supporting piece listed beside the diagram.
    public struct Support: Codable, Equatable, Sendable {
        public var label: String
        public var change: Change
        public init(label: String, change: Change) { self.label = label; self.change = change }
    }

    public var items: [Item]
    public var links: [Link]
    public var support: [Support]
    public init(items: [Item], links: [Link] = [], support: [Support] = []) { self.items = items; self.links = links; self.support = support }

    /// What is wrong with it, in English for machines and logs. Empty means valid. A diagram where every item is removed is valid.
    public func validate() -> [String] {
        var problems: [String] = []
        if items.count < infraItemRange.lowerBound { problems.append("too few items: \(items.count) < \(infraItemRange.lowerBound)") }
        if items.count > infraItemRange.upperBound { problems.append("too many items: \(items.count) > \(infraItemRange.upperBound)") }
        if links.count > infraLinkRange.upperBound { problems.append("too many links: \(links.count) > \(infraLinkRange.upperBound)") }
        if support.count > infraSupportRange.upperBound { problems.append("too many support items: \(support.count) > \(infraSupportRange.upperBound)") }

        var seen = Set<String>(), duplicated = Set<String>()
        for item in items {
            if item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("empty item id")
            } else if !seen.insert(item.id).inserted, duplicated.insert(item.id).inserted {
                problems.append("duplicate item id: \(item.id)")
            }
            if item.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("empty label: \(item.id)")
            } else if item.label.count > infraLabelMax {
                problems.append("label too long: \(item.id) (\(item.label.count) > \(infraLabelMax))")
            }
            if item.detail.count > infraDetailMax {
                problems.append("detail too long: \(item.id) (\(item.detail.count) > \(infraDetailMax))")
            }
        }

        for link in links {
            for end in [link.from, link.to] where !seen.contains(end) {
                problems.append("link \(link.from) -> \(link.to): unknown item \(end)")
            }
            if let label = link.label {
                if label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    problems.append("empty link label: \(link.from) -> \(link.to)")
                } else if label.count > infraLabelMax {
                    problems.append("link label too long: \(link.from) -> \(link.to) (\(label.count) > \(infraLabelMax))")
                }
            }
        }

        for piece in support {
            if piece.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                problems.append("empty support label")
            } else if piece.label.count > infraDetailMax {
                problems.append("support label too long: \(piece.label.count) > \(infraDetailMax)")
            }
        }
        return problems
    }
}
