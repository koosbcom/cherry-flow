import Foundation

/// `[Storefront] Keep the cart · to do (priority 3)` -> `Storefront`, `Keep the cart`.
/// The stage after the dot is left over from an older process and repeats what the column says.
public func parseTitle(_ raw: String) -> (project: String, title: String) {
    var title = raw.trimmingCharacters(in: .whitespacesAndNewlines), project = "Other"
    if let m = title.firstMatch(of: /^\[([^\]]+)\]\s*/) {
        project = String(m.1).trimmingCharacters(in: .whitespaces)
        title.removeSubrange(m.range)
    }
    if let m = title.firstMatch(of: /\s+·\s+(?:to do|backlog|ready|doing|validate|blocked|waiting review|waiting on dependency|not in prod|done)(?:\s+\(priority \d+\))?$/.ignoresCase()) { title.removeSubrange(m.range) }
    return (project, title)
}

/// The card's `Topic:` line, else its first label that is not a status, else the ticket its title starts with.
public func topic(desc: String, labels: [String], title: String = "") -> String? {
    if let m = desc.firstMatch(of: /(?m)^Topic:[ \t]*(\S.*?)[ \t\r]*$/) { return String(m.1) }
    if let label = labels.first(where: { l in l.lowercased() != "aging" && !l.hasPrefix("blocked:") && !l.hasPrefix("type:") }) { return label }
    return title.prefixMatch(of: /([A-Z][A-Z0-9]*-\d+)\b/).map { String($0.1) }
}

/// Cards on the `Depends on:` line, in the format the dispatcher understands: an id, then a CF id or an 8-character short link.
public func dependencies(_ desc: String) -> [String] {
    guard let line = desc.firstMatch(of: /(?m)^Depends on:(.*)$/)?.1, line.prefixMatch(of: /\s*none\b/.ignoresCase()) == nil else { return [] }
    return line.matches(of: /\b[A-Z]\d+[a-z]?\s+(CF-\d+|[A-Za-z0-9]{8})\b/).map { String($0.1) }
}

/// The card's `Repo:` line, which decides whether the dispatcher takes it.
public func repoLine(_ desc: String) -> String? { desc.firstMatch(of: /(?m)^Repo:\s*([\w.-]+\/[\w.-]+)/).map { String($0.1) } }

/// Agents write Markdown. `[cart.md:18](/long/path)` becomes `cart.md:18`, and bold and code marks go.
func plain(_ text: String) -> String {
    text.replacing(/\[([^\]\n]+)\]\([^)\n]+\)/) { String($0.1) }.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
}

/// Palette index per topic, stable between launches. Topics of one project differ until there are more than `count`.
public struct TopicColors: Codable, Equatable, Sendable {
    public static let count = 7
    private var assigned: [String: [String]] = [:]
    public init() {}
    public mutating func color(project: String, topic: String) -> Int {
        var slots = assigned[project] ?? []
        if let i = slots.firstIndex(of: topic) { return i % Self.count }
        let i = slots.firstIndex(of: "") ?? slots.count
        if i == slots.count { slots.append(topic) } else { slots[i] = topic }
        assigned[project] = slots
        return i % Self.count
    }

    /// Frees the colors of topics that left the board, but only when there would not be enough,
    /// so a topic that comes back usually keeps its color.
    public mutating func release(project: String, live: Set<String>) {
        guard var slots = assigned[project], slots.count + live.subtracting(slots).count > Self.count else { return }
        slots = slots.map { live.contains($0) ? $0 : "" }
        for i in slots.indices.dropFirst(Self.count) where !slots[i].isEmpty { // shares a color: give it a free one
            guard let free = slots.prefix(Self.count).firstIndex(of: "") else { break }
            slots[free] = slots[i]; slots[i] = ""
        }
        while slots.last == "" { slots.removeLast() }
        assigned[project] = slots
    }
}
