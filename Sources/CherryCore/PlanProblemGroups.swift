import Foundation

// CF-421: plan problems with the same message and the same fix, on any number of cards, are one line in the review,
// and the plan's repo rule is the chat's (`chatProjectRepos`).

/// One line of plan problems: the same message and fix on `cards` (in plan order), or a problem of the whole plan (`cards` empty).
public struct PlanProblemGroup: Equatable, Sendable {
    public var message: String
    public var blocking: Bool
    public var fix: PlanFix?
    public var cards: [String]
    /// What "Ask the planner to fix this" sends for the whole group: each card's English request, one per line.
    public var request: String?
}

/// Groups problems by message and fix, leaving out the card; a problem of the whole plan is never grouped with a card's.
/// Groups keep the order of their first problem, and each group's cards the order they came in.
public func groupProblems(_ problems: [PlanProblem]) -> [PlanProblemGroup] {
    struct Key: Hashable { var plan: Bool; var message: String; var blocking: Bool; var kind: PlanFixKind?; var how: String? }
    // A card is told apart by its place in the plan, so two cards sharing a ref both count (CF-421 F3); one card reported twice counts once.
    struct Seen: Hashable { var index: Int?; var ref: String }
    var groups: [PlanProblemGroup] = [], index: [Key: Int] = [:], requests: [[String]] = [], seen: [Set<Seen>] = []
    for p in problems {
        let key = Key(plan: p.card == nil, message: p.message, blocking: p.blocking, kind: p.fix?.kind, how: p.fix?.how)
        if let i = index[key] {
            if let card = p.card, seen[i].insert(Seen(index: p.index, ref: card)).inserted { groups[i].cards.append(card) }
            if let r = p.fix?.request, !requests[i].contains(r) { requests[i].append(r) }
        } else {
            index[key] = groups.count
            var fix = p.fix
            fix?.request = nil
            groups.append(PlanProblemGroup(message: p.message, blocking: p.blocking, fix: fix, cards: p.card.map { [$0] } ?? []))
            requests.append(p.fix?.request.map { [$0] } ?? [])
            seen.append(p.card.map { [Seen(index: p.index, ref: $0)] } ?? [])
        }
    }
    for i in groups.indices where !requests[i].isEmpty { groups[i].request = requests[i].joined(separator: "\n") }
    return groups
}

/// The repos a New feature plan may name for `project`: the chat's rule (`chatProjectRepos`), plus which other project
/// owns each repo it leaves out and the project's business, so the repo problem can say how to fix itself.
/// `added`: the repos Add project… added, by project.
public func featureProjectRepos(project: String, tasks: [TaskItem], served: Set<String>, added: [String: Set<String>],
                                businesses: [String: String] = [:], configBusinesses: Set<String> = []) -> ProjectRepos {
    func same(_ a: String, _ b: String) -> Bool { a.trimmingCharacters(in: .whitespaces).lowercased() == b.trimmingCharacters(in: .whitespaces).lowercased() }
    let own = added.filter { same($0.key, project) }.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    let others = added.filter { !same($0.key, project) }
    let repos = chatProjectRepos(project: project, tasks: tasks, served: served, added: own,
                                 addedByOthers: others.values.reduce(into: Set<String>()) { $0.formUnion($1) },
                                 businesses: businesses, configBusinesses: configBusinesses)
    // Another project's tracked cards first, then what it added; the first project by name wins a tie.
    var owners: [String: String] = [:]
    for t in tasks.sorted(by: { $0.project < $1.project }) where t.project != project {
        if let r = t.repo, !repos.contains(r), owners[r] == nil { owners[r] = t.project }
    }
    for (p, rs) in others.sorted(by: { $0.key < $1.key }) {
        for r in rs where !repos.contains(r) && owners[r] == nil { owners[r] = p }
    }
    let all = Set(businesses.values).union(configBusinesses.map { $0.lowercased() })
    // Resolved as the chat does: an exact match wins over the plural fallback (`Shops` → `shop`).
    func businessOf(_ name: String) -> String {
        let n = name.trimmingCharacters(in: .whitespaces).lowercased()
        return all.contains(n) ? n : all.sorted().first { n == $0 + "s" } ?? n
    }
    let business = businessOf(project)
    // A repo config.json gives another business belongs to the project of that business (F6), named as the app knows it.
    let names = Set(tasks.map(\.project)).union(added.keys).sorted()
    for (r, b) in businesses.sorted(by: { $0.key < $1.key }) where b != business && !repos.contains(r) && owners[r] == nil {
        owners[r] = names.first { businessOf($0) == b } ?? b
    }
    return ProjectRepos(repos: repos, owners: owners, business: business)
}
