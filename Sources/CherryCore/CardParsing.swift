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
    let header = cardMetadataHeader(withoutProjectRulesBlock(desc))
    guard let line = header.firstMatch(of: /(?m)^Depends on:(.*)$/)?.1, line.prefixMatch(of: /\s*none\b/.ignoresCase()) == nil else { return [] }
    return line.matches(of: /\b[A-Z]\d+[a-z]?\s+(CF-\d+|[A-Za-z0-9]{8})\b/).map { String($0.1) }
}

/// Every card reference named on the card header's `Depends on:` line(s), deduplicated with case-sensitive short links (CF-504).
public func cardDependencies(_ desc: String) -> [String] {
    let header = cardMetadataHeader(withoutProjectRulesBlock(desc))
    var out: [String] = []
    var seen: Set<String> = []
    for m in header.matches(of: /(?m)^Depends on:([^\r\n]*)/) {
        let line = m.output.1
        if line.prefixMatch(of: /\s*none\b/.ignoresCase()) != nil { continue }
        for dm in line.matches(of: /\b[A-Z]\d+[a-z]?\s+((?i:cf)-\d+|[A-Za-z0-9]{8})\b/) {
            let ref = cardDependencyKey(String(dm.output.1))
            if seen.insert(ref).inserted { out.append(ref) }
        }
    }
    return out
}

/// The card's `Repo:` line, which decides whether the dispatcher takes it.
public func repoLine(_ desc: String) -> String? { desc.firstMatch(of: /(?m)^Repo:\s*([\w.-]+\/[\w.-]+)/).map { String($0.1) } }
/// Every repository named on the card header's `Repo:` and `Repos:` lines, primary first, deduplicated without case.
public func cardRepos(_ desc: String) -> [String] {
    let body = withoutProjectRulesBlock(desc)
    let header = cardMetadataHeader(body)
    var out: [String] = []
    var seen: Set<String> = []
    func collect(_ raw: Substring) {
        let head = raw.split(separator: "·", maxSplits: 1, omittingEmptySubsequences: false).first ?? raw
        for part in head.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let trimmed = part.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard isValidCardRepo(trimmed) else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted { out.append(trimmed) }
        }
    }
    for m in header.matches(of: /(?m)^Repo:([^\r\n]*)/) { collect(m.output.1) }
    for m in header.matches(of: /(?m)^Repos:([^\r\n]*)/) { collect(m.output.1) }
    return out
}
/// CF-414: the stage on a stage card's `Stage:` line (`local`, `dev` or `prod`).
/// The whole value must be the stage: `Stage: prod-preview` is none.
public func stageLine(_ desc: String) -> StageKind? { desc.firstMatch(of: /(?m)^Stage:[ \t]*([A-Za-z]+)[ \t]*$/).flatMap { StageKind(rawValue: String($0.1).lowercased()) } }
/// CF-414: true when the card brings a feature branch in (`Promote:` line).
public func promoteLine(_ desc: String) -> Bool { desc.firstMatch(of: /(?m)^Promote:[ \t]*\S/) != nil }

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

    /// The project's colors go with it. Into a project that has its own, they stay its own.
    public mutating func rename(project from: String, to: String) {
        guard from != to, let slots = assigned.removeValue(forKey: from) else { return }
        if assigned[to] == nil { assigned[to] = slots }
    }

    /// The topic keeps its color. Into a topic that has one, that one stays.
    public mutating func rename(topic from: String, to: String, project: String) {
        guard from != to, var slots = assigned[project], let i = slots.firstIndex(of: from) else { return }
        slots[i] = slots.contains(to) ? "" : to
        assigned[project] = slots
    }
}

// MARK: Renaming and deleting projects and features (step 5)

/// Same name as people mean it: case and outer spaces don't count.
public func sameName(_ a: String, _ b: String) -> Bool { a.trimmingCharacters(in: .whitespaces).lowercased() == b.trimmingCharacters(in: .whitespaces).lowercased() }

/// `[Shop] Keep the cart` with Shop renamed, everything else as it was. Nil when the title names another project or none.
public func renamedTitle(_ raw: String, from: String, to: String) -> String? {
    guard let m = raw.firstMatch(of: /^\s*(\[([^\]\n]+)\])/), sameName(String(m.output.2), from) else { return nil }
    return raw.replacingCharacters(in: m.output.1.startIndex..<m.output.1.endIndex, with: "[\(to.trimmingCharacters(in: .whitespaces))]")
}

/// The description with its `Topic:` line naming `to`. Nil when that line names another feature or there is none.
public func renamedTopic(_ desc: String, from: String, to: String) -> String? {
    guard let m = desc.firstMatch(of: /(?m)^Topic:[ \t]*(\S.*?)[ \t\r]*$/), sameName(String(m.output.1), from) else { return nil }
    return desc.replacingCharacters(in: m.output.1.startIndex..<m.output.1.endIndex, with: to.trimmingCharacters(in: .whitespaces))
}

public enum GroupKind: Sendable { case project, feature }

/// Why a project or feature can't take this name, or nil.
public func groupNameProblem(_ name: String, _ kind: GroupKind) -> String? {
    let n = name.trimmingCharacters(in: .whitespacesAndNewlines), most = kind == .project ? 60 : 80
    if n.isEmpty { return coreText("Give it a name.", table: "AddProject") }
    if n.contains(where: \.isNewline) { return coreText("A name takes one line.", table: "AddProject") }
    if n.count > most { return coreText("A name takes at most %lld characters.", table: "AddProject", most) }
    if kind == .project, n.contains("[") || n.contains("]") { return coreText("A project name can't hold [ or ].", table: "AddProject") }
    if kind == .project, sameName(n, "Other") { return coreText("Other is where cards with no project go, so no project can be called that.", table: "AddProject") }
    return nil
}

/// The dispatcher's businesses: the keys of `wip` in its `config.json`. Its `businessOf` takes a card only when the title's project
/// is one of them (case ignored, also with an s), so a rename must not move cards in or out of one. Nil when that can't be read.
public func dispatcherBusinesses(config: Data) -> Set<String>? {
    struct C: Decodable { var wip: [String: Int]? }
    guard let c = try? JSONDecoder().decode(C.self, from: config), let wip = c.wip else { return nil }
    return Set(wip.keys.map { $0.lowercased() })
}

/// Which of the dispatcher's businesses takes cards of this project, or nil.
public func dispatcherBusiness(project: String, businesses: Set<String>) -> String? {
    let n = project.trimmingCharacters(in: .whitespaces).lowercased()
    return businesses.first { n == $0 || n == $0 + "s" }
}

/// Why a project can't be renamed to this, or nil. `shown` maps a renamed business's title name to the name the app shows
/// (CherryAgent keeps the title, so the dispatcher still takes its cards). No rename may move cards into or out of a business,
/// and two projects can't end up with one name if one of them is a business. Without the businesses nobody can tell: refused.
public func projectRenameProblem(from: String, to: String, businesses: Set<String>?, shown: [String: String] = [:]) -> String? {
    if sameName(from, "Other") { return coreText("Other holds the cards with no project, so it has no name to change.", table: "AddProject") }
    if let why = groupNameProblem(to, .project) { return why }
    guard let businesses else { return coreText("The dispatcher's config.json could not be read, so nobody can tell whether a rename would hide cards from it. Try again in a minute.", table: "AddProject") }
    let name = to.trimmingCharacters(in: .whitespaces)
    let stored = shown.first { sameName($0.value, from) }?.key ?? from
    if let other = shown.first(where: { !sameName($0.key, stored) && sameName($0.value, name) }) {
        return coreText("%1$@ is what the dispatcher's %2$@ cards are called now. Choose another name.", table: "AddProject", name, other.key)
    }
    let mine = dispatcherBusiness(project: stored, businesses: businesses), theirs = dispatcherBusiness(project: name, businesses: businesses)
    if let mine {
        if let theirs, theirs != mine { return coreText("%@ is another of the dispatcher's businesses. Choose another name.", table: "AddProject", name) }
        return nil
    }
    if theirs != nil { return coreText("The dispatcher works on every card titled [%1$@], so it would start on these cards. Add them to the dispatcher on purpose instead.", table: "AddProject", name) }
    return nil
}

/// A title as the app sees it: a renamed business shows its new name.
public func showingTitle(_ raw: String, _ shown: [String: String]) -> String {
    for (stored, name) in shown { if let t = renamedTitle(raw, from: stored, to: name) { return t } }
    return raw
}

/// A title as CherryAgent keeps it: a card created under a business's new name gets the title the dispatcher takes.
public func storingTitle(_ raw: String, _ shown: [String: String]) -> String {
    for (stored, name) in shown { if let t = renamedTitle(raw, from: name, to: stored) { return t } }
    return raw
}

/// The cards deleting a project or feature discards: every one not Done and not already dropped, running ones too.
public func cardsToDiscard(_ cards: [FeatureCard], project: String, feature: String?) -> [FeatureCard] {
    cards.filter { c in
        sameName(c.project, project) && (feature.map { f in c.feature.map { sameName($0, f) } == true } ?? true) && ![.done, .dropped].contains(c.seen.stage)
    }
}

/// For renaming a feature: the cards whose `Topic:` line names it, which the store rewrites, and the cards whose feature
/// the book must set, because it was set by hand or comes from a label or the title. A card can be in both.
public func featureRenameSplit(_ cards: [FeatureCard], descs: [String: String], handSet: [String: String], from: String) -> (store: [String], book: [String]) {
    var store: [String] = [], book: [String] = []
    for c in cards {
        let named = renamedTopic(descs[c.id] ?? "", from: from, to: from) != nil
        if named { store.append(c.id) }
        if handSet[c.id] != nil || !named { book.append(c.id) }
    }
    return (store, book)
}

/// The board as CherryAgent has just changed it, so the app agrees with it before the next read: each card changed in place.
public func editingCards(_ lists: [TrelloList], _ change: (inout TrelloCard) -> Void) -> [TrelloList] {
    lists.map { l in var l = l; for i in l.cards.indices { change(&l.cards[i]) }; return l }
}

/// The board with these cards moved to the top of Discarded. Cards in Done stay, as CherryAgent leaves them. Unchanged without a Discarded list.
public func discarding(_ lists: [TrelloList], cards ids: Set<String>) -> [TrelloList] {
    guard let target = lists.firstIndex(where: { ListKind(listName: $0.name) == .discarded }) else { return lists }
    var out = lists, taken: [TrelloCard] = []
    for i in out.indices where i != target && ListKind(listName: out[i].name) != .done {
        taken += out[i].cards.filter { ids.contains($0.id) }
        out[i].cards.removeAll { ids.contains($0.id) }
    }
    out[target].cards.insert(contentsOf: taken, at: 0)
    return out
}
