import Foundation

// CF-504: reading, validating, editing and rewriting a card's repositories (`Repo:` / `Repos:`)
// and dependencies (`Depends on:`) from the Cherry Flow interface.

private let cardRelationsTable = "CardRelations"
private let cardRelationsMaxLength = 16_384
private let cardRelationsToDoMaxLength = 8_000

/// True when `raw` is a clean `owner/repo` slug (not `.`, `..`, punctuation-only, or the literal placeholder `owner/repo`).
public func isValidCardRepo(_ raw: String) -> Bool {
    let trimmed = normalizeCardRepo(raw)
    guard let match = trimmed.wholeMatch(of: /([\w.-]+)\/([\w.-]+)/) else { return false }
    let owner = String(match.output.1), name = String(match.output.2)
    guard owner != ".", owner != "..", name != ".", name != "..",
          owner.contains(where: { $0.isLetter || $0.isNumber }),
          name.contains(where: { $0.isLetter || $0.isNumber }),
          "\(owner)/\(name)".lowercased() != "owner/repo" else {
        return false
    }
    return true
}

/// Trims outer spaces and line breaks from a repository input.
public func normalizeCardRepo(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Why a repository input cannot be added to a card, or nil when it is valid.
public func cardRepoProblem(_ raw: String, existing: [String] = []) -> String? {
    let trimmed = normalizeCardRepo(raw)
    if trimmed.isEmpty {
        return coreText("Enter a repository as owner/repo.", table: cardRelationsTable)
    }
    guard isValidCardRepo(trimmed) else {
        return coreText("Use the owner/repo format (for example, acme/web).", table: cardRelationsTable)
    }
    if existing.contains(where: { $0.lowercased() == trimmed.lowercased() }) {
        return coreText("%@ is already listed on this card.", table: cardRelationsTable, trimmed)
    }
    return nil
}

/// Lists where a card needs at least one repository so the dispatcher can work on it.
public func cardRelationsListRequiresRepo(_ list: ListKind) -> Bool {
    switch list {
    case .toDo, .ready, .building, .verifying, .needsYou:
        return true
    case .backlog, .discarded, .done:
        return false
    }
}

/// True when `id` has the shape of a card reference on a `Depends on:` line (`CF-12` or an 8-character short link).
public func isValidCardDependencyID(_ id: String) -> Bool {
    id.wholeMatch(of: /CF-\d+|[A-Za-z0-9]{8}/) != nil
}

/// Board knowledge used to validate dependency references and detect circular dependencies.
public struct CardDependencyContext: Equatable, Sendable {
    public var cardID: String
    public var cardShortLink: String
    public var knownCards: Set<String>
    /// Maps lowercased card IDs and short links to the canonical dependency reference (`CF-N`, else 8-char short link).
    public var canonicalIDs: [String: String]
    /// Canonical dependency reference -> canonical dependency references that card depends on.
    public var dependenciesByCard: [String: [String]]

    public init(
        cardID: String,
        cardShortLink: String = "",
        knownCards: Set<String> = [],
        canonicalIDs: [String: String] = [:],
        dependenciesByCard: [String: [String]] = [:]
    ) {
        self.cardID = cardID
        self.cardShortLink = cardShortLink
        self.knownCards = knownCards
        self.canonicalIDs = canonicalIDs
        self.dependenciesByCard = dependenciesByCard
    }

    public init(cardID: String, cardShortLink: String = "", lists: [TrelloList], dispatcher: DispatcherData? = nil) {
        self.cardID = cardID
        self.cardShortLink = cardShortLink
        var known: Set<String> = []
        var canonical: [String: String] = [:]
        var rawDeps: [(ref: String, deps: [String])] = []

        func register(_ id: String, shortLink: String) -> String? {
            let ref: String?
            if id.wholeMatch(of: /CF-\d+/) != nil {
                ref = id
            } else if shortLink.wholeMatch(of: /[A-Za-z0-9]{8}/) != nil {
                ref = shortLink
            } else if id.wholeMatch(of: /[A-Za-z0-9]{8}/) != nil {
                ref = id
            } else {
                ref = nil
            }
            if !id.isEmpty { known.insert(id) }
            if !shortLink.isEmpty { known.insert(shortLink) }
            if let ref {
                known.insert(ref)
                if !id.isEmpty { canonical[id.lowercased()] = ref }
                if !shortLink.isEmpty { canonical[shortLink.lowercased()] = ref }
                canonical[ref.lowercased()] = ref
            }
            return ref
        }

        for list in lists {
            for card in list.cards {
                let ref = register(card.id, shortLink: card.shortLink)
                if let ref {
                    rawDeps.append((ref: ref, deps: dependencies(card.desc)))
                }
            }
        }
        if let dispatcher {
            for (key, state) in dispatcher.cards {
                if canonical[key.lowercased()] == nil {
                    _ = register(key, shortLink: state.shortLink)
                } else if !state.shortLink.isEmpty {
                    known.insert(state.shortLink)
                    if canonical[state.shortLink.lowercased()] == nil, let ref = canonical[key.lowercased()] {
                        canonical[state.shortLink.lowercased()] = ref
                    }
                }
            }
        }

        var graph: [String: [String]] = [:]
        for item in rawDeps {
            graph[item.ref] = item.deps.map { canonical[$0.lowercased()] ?? $0 }
        }
        self.knownCards = known
        self.canonicalIDs = canonical
        self.dependenciesByCard = graph
    }

    /// The canonical dependency reference for this card itself, when it has one.
    public var selfReference: String {
        canonicalIDs[cardID.lowercased()]
            ?? (cardShortLink.isEmpty ? nil : canonicalIDs[cardShortLink.lowercased()])
            ?? (isValidCardDependencyID(cardID) ? cardID : (isValidCardDependencyID(cardShortLink) ? cardShortLink : cardID))
    }

    /// Resolves an input token (such as `cf-12` or a short link) to its canonical reference when known.
    public func canonical(_ raw: String) -> String {
        let extracted = extractDependencyToken(raw)
        if let mapped = canonicalIDs[extracted.lowercased()] { return mapped }
        if let match = extracted.wholeMatch(of: /(?i:cf)-(\d+)/) {
            return "CF-\(match.output.1)"
        }
        return extracted
    }

    public func isSelf(_ candidate: String) -> Bool {
        let lower = canonical(candidate).lowercased()
        let selfKeys = Set([cardID, cardShortLink, selfReference].filter { !$0.isEmpty }.map { $0.lowercased() })
        return selfKeys.contains(lower)
    }

    public func isKnown(_ candidate: String) -> Bool {
        let normalized = canonical(candidate)
        if canonicalIDs[normalized.lowercased()] != nil { return true }
        return knownCards.contains(normalized) || knownCards.contains(where: { $0.lowercased() == normalized.lowercased() })
    }

    /// True when making this card depend on `candidate` would form a dependency cycle back to this card.
    public func wouldCycle(adding candidate: String) -> Bool {
        let start = canonical(candidate)
        if isSelf(start) { return true }
        let targets = Set([cardID, cardShortLink, selfReference].filter { !$0.isEmpty }.map { $0.lowercased() })
        var visited: Set<String> = [start.lowercased()]
        var queue = [start]
        var index = 0
        while index < queue.count {
            let current = queue[index]
            index += 1
            for next in dependenciesByCard[current] ?? [] {
                let resolved = canonical(next)
                let key = resolved.lowercased()
                if targets.contains(key) { return true }
                if visited.insert(key).inserted { queue.append(resolved) }
            }
        }
        return false
    }
}

/// Accepts either a bare card ID (`CF-12`, `Aaaa1111`) or a pasted `Depends on:` entry (`D1 CF-12 merged`).
private func extractDependencyToken(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let match = trimmed.wholeMatch(of: /[A-Za-z]\d+[A-Za-z]?[ \t]+((?i:cf)-\d+|[A-Za-z0-9]{8})(?:[ \t]+(?i:merged|done))?/) {
        return String(match.output.1)
    }
    return trimmed
}

/// Normalizes a dependency input against the board context.
public func normalizeCardDependency(_ raw: String, context: CardDependencyContext) -> String {
    context.canonical(raw)
}

/// Why a dependency input cannot be added to a card, or nil when it is valid.
public func cardDependencyProblem(_ raw: String, existing: [String] = [], context: CardDependencyContext) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        return coreText("Enter a card ID (for example, CF-12).", table: cardRelationsTable)
    }
    let normalized = normalizeCardDependency(trimmed, context: context)
    guard isValidCardDependencyID(normalized) else {
        return coreText("\"%@\" is not a valid card ID (use CF-12 or an 8-character card link).", table: cardRelationsTable, trimmed)
    }
    if context.isSelf(normalized) {
        return coreText("A card cannot depend on itself.", table: cardRelationsTable)
    }
    if existing.contains(where: { context.canonical($0).lowercased() == normalized.lowercased() }) {
        return coreText("%@ is already listed as a dependency.", table: cardRelationsTable, normalized)
    }
    if !context.isKnown(normalized) {
        return coreText("Card %@ was not found on the board.", table: cardRelationsTable, normalized)
    }
    if context.wouldCycle(adding: normalized) {
        return coreText("Adding %@ would create a dependency cycle.", table: cardRelationsTable, normalized)
    }
    return nil
}

/// Rewrites the `Repo:` / `Repos:` and `Depends on:` lines of a card description while leaving the rest of the card
/// (including any `Path:`/`Spec:` metadata after `·` and any appended `<project-rules>` block) untouched.
public func updatingCardRelations(
    in desc: String,
    repos: [String],
    dependencies: [String],
    reposChanged: Bool = true,
    dependenciesChanged: Bool = true
) -> String {
    guard reposChanged || dependenciesChanged else { return desc }
    let (body, rulesSuffix) = splitProjectRulesBlock(desc)
    let lineEnding = body.contains("\r\n") ? "\r\n" : "\n"
    var lines = body.isEmpty ? [] : splitLinesPreservingStructure(body)

    if reposChanged {
        lines = rewriteRepoLines(in: lines, repos: repos, isStageCard: stageLine(body) != nil)
    }
    if dependenciesChanged {
        lines = rewriteDependsOnLines(in: lines, dependencies: dependencies)
    }

    let rebuiltBody = lines.joined(separator: lineEnding)
    return rebuiltBody + rulesSuffix
}

private func splitProjectRulesBlock(_ desc: String) -> (body: String, suffix: String) {
    guard let start = desc.range(of: projectRulesHeading + "<project-rules ", options: .backwards),
          desc.range(of: "</project-rules>", range: start.upperBound..<desc.endIndex) != nil else {
        return (desc, "")
    }
    return (String(desc[..<start.lowerBound]), String(desc[start.lowerBound...]))
}

private func splitLinesPreservingStructure(_ text: String) -> [String] {
    var out: [String] = []
    var start = text.startIndex
    var index = start
    while index < text.endIndex {
        if text[index] == "\r" {
            out.append(String(text[start..<index]))
            let next = text.index(after: index)
            if next < text.endIndex && text[next] == "\n" {
                index = text.index(after: next)
            } else {
                index = next
            }
            start = index
        } else if text[index] == "\n" {
            out.append(String(text[start..<index]))
            index = text.index(after: index)
            start = index
        } else {
            index = text.index(after: index)
        }
    }
    out.append(String(text[start..<text.endIndex]))
    return out
}

/// The card header before the first markdown `## ` section heading (skipping fenced code blocks).
func cardMetadataHeader(_ body: String) -> String {
    let lines = splitLinesPreservingStructure(body)
    var out: [String] = []
    var inFence = false
    for line in lines {
        if line.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).hasPrefix("```") {
            inFence.toggle()
            continue
        }
        if !inFence && line.firstMatch(of: /^##\s/) != nil { break }
        if !inFence { out.append(line) }
    }
    return out.joined(separator: "\n")
}

/// Line indices in the header area (before the first `## ` heading and outside fenced code blocks).
private func headerLineIndices(in lines: [String]) -> [Int] {
    var indices: [Int] = []
    var inFence = false
    for (i, line) in lines.enumerated() {
        if line.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).hasPrefix("```") {
            inFence.toggle()
            continue
        }
        if !inFence && line.firstMatch(of: /^##\s/) != nil { break }
        if !inFence { indices.append(i) }
    }
    return indices
}

private func rewriteRepoLines(in source: [String], repos: [String], isStageCard: Bool) -> [String] {
    var lines = source
    let headerIndices = headerLineIndices(in: lines)
    let repoIndices = headerIndices.filter { lines[$0].firstMatch(of: /^Repo:/) != nil }
    let reposIndices = headerIndices.filter { lines[$0].firstMatch(of: /^Repos:/) != nil }
    let allIndices = Set(repoIndices + reposIndices)

    // Keep any trailing ` · Path: ... · Spec: ...` suffix from the existing `Repo:` line.
    var trailingSuffix = ""
    if let firstRepo = repoIndices.first,
       let value = lines[firstRepo].firstMatch(of: /^Repo:(.*)$/)?.output.1,
       let dot = value.firstIndex(of: "·") {
        let rest = value[dot...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        if !rest.isEmpty { trailingSuffix = " " + rest }
    }

    let replacement: [String]
    if repos.isEmpty {
        if !trailingSuffix.isEmpty {
            let stripped = trailingSuffix.trimmingCharacters(in: CharacterSet(charactersIn: " \t·"))
            replacement = stripped.isEmpty ? [] : [stripped]
        } else {
            replacement = []
        }
    } else if repos.count == 1 {
        let primary = "Repo: \(repos[0])\(trailingSuffix)"
        replacement = isStageCard ? [primary, "Repos: \(repos[0])"] : [primary]
    } else {
        let primary = "Repo: \(repos[0])\(trailingSuffix)"
        let all = "Repos: \(repos.joined(separator: ", "))"
        replacement = [primary, all]
    }

    if let insertAt = allIndices.min() {
        lines = lines.enumerated().compactMap { allIndices.contains($0.offset) ? nil : $0.element }
        let clamped = min(insertAt, lines.count)
        lines.insert(contentsOf: replacement, at: clamped)
        if replacement.isEmpty, clamped == 0 {
            while lines.first == "" && lines.count > 1 { lines.removeFirst() }
        }
        return lines
    }

    guard !replacement.isEmpty else { return lines }
    return insertHeaderLines(replacement, into: lines, beforeDependsOn: true)
}

private func rewriteDependsOnLines(in source: [String], dependencies: [String]) -> [String] {
    var lines = source
    let formatted: String
    if dependencies.isEmpty {
        formatted = "Depends on: none"
    } else {
        let entries = dependencies.enumerated().map { "D\($0.offset + 1) \($0.element)" }.joined(separator: ", ")
        formatted = "Depends on: \(entries)"
    }
    let indices = headerLineIndices(in: lines).filter { lines[$0].firstMatch(of: /^Depends on:/) != nil }
    if let first = indices.first {
        lines[first] = formatted
        for i in indices.dropFirst().reversed() { lines.remove(at: i) }
        return lines
    }
    return insertHeaderLines([formatted], into: lines, beforeDependsOn: false)
}

private func insertHeaderLines(_ inserted: [String], into source: [String], beforeDependsOn: Bool) -> [String] {
    var lines = source
    if lines.isEmpty { return inserted }
    let headerIndices = headerLineIndices(in: lines)
    if beforeDependsOn, let depIndex = headerIndices.first(where: { lines[$0].firstMatch(of: /^Depends on:/) != nil }) {
        lines.insert(contentsOf: inserted, at: depIndex)
        return lines
    }
    if !beforeDependsOn, let repoIndex = headerIndices.last(where: { lines[$0].firstMatch(of: /^Repos?:/) != nil }) {
        lines.insert(contentsOf: inserted, at: repoIndex + 1)
        return lines
    }
    if let headerEnd = headerIndices.last(where: { lines[$0].firstMatch(of: /^(?:Topic|Type|Stage|Executor|Base|Branch|Single PR):/) != nil }) {
        lines.insert(contentsOf: inserted, at: headerEnd + 1)
        return lines
    }
    if lines[0].hasPrefix("#") {
        lines.insert(contentsOf: inserted + [""], at: 0)
    } else {
        lines.insert(contentsOf: inserted, at: 0)
    }
    return lines
}

/// Validates a full set of repositories and dependencies for a card before saving.
public func validateCardRelations(
    repos: [String],
    dependencies: [String],
    list: ListKind,
    currentDesc: String,
    reposChanged: Bool = true,
    dependenciesChanged: Bool = true,
    context: CardDependencyContext
) -> String? {
    if repos.isEmpty && cardRelationsListRequiresRepo(list) {
        return coreText("Cards in %@ need at least one repository.", table: cardRelationsTable, list.title)
    }

    var seenRepos: [String] = []
    for repo in repos {
        if let problem = cardRepoProblem(repo, existing: seenRepos) { return problem }
        seenRepos.append(normalizeCardRepo(repo))
    }

    var seenDeps: [String] = []
    for dep in dependencies {
        if let problem = cardDependencyProblem(dep, existing: seenDeps, context: context) { return problem }
        seenDeps.append(normalizeCardDependency(dep, context: context))
    }

    let updated = updatingCardRelations(
        in: currentDesc,
        repos: seenRepos,
        dependencies: seenDeps,
        reposChanged: reposChanged,
        dependenciesChanged: dependenciesChanged
    )
    let count = withoutProjectRulesBlock(updated).utf16.count
    if (list == .toDo || list == .ready) && count > cardRelationsToDoMaxLength {
        return coreText("Card text in %@ takes at most 8,000 characters.", table: cardRelationsTable, list.title)
    }
    if count > cardRelationsMaxLength {
        return coreText("Card text takes at most 16,384 characters.", table: cardRelationsTable)
    }
    return nil
}

/// Validation or persistence error while editing a card's repositories and dependencies.
public enum CardRelationsError: Error, Equatable, Sendable {
    case validation(String)
    case save(String)

    public var message: String {
        switch self {
        case .validation(let text), .save(let text): text
        }
    }
}

/// Pending edits to a card's repositories and dependencies. Kept intact across validation and save failures.
public struct CardRelationsDraft: Equatable, Sendable {
    public var originalRepos: [String]
    public var originalDependencies: [String]
    public var repos: [String]
    public var dependencies: [String]
    public var repoInput: String = ""
    public var dependencyInput: String = ""
    public var repoError: String? = nil
    public var dependencyError: String? = nil
    public var validationError: String? = nil
    public var saveError: String? = nil
    public var saving: Bool = false

    public init(repos: [String], dependencies: [String]) {
        self.originalRepos = repos
        self.originalDependencies = dependencies
        self.repos = repos
        self.dependencies = dependencies
    }

    public init(desc: String) {
        let initialRepos = cardRepos(desc)
        var initialDeps: [String] = []
        var seen: Set<String> = []
        for dep in CherryCore.dependencies(desc) where seen.insert(dep.lowercased()).inserted {
            initialDeps.append(dep)
        }
        self.init(repos: initialRepos, dependencies: initialDeps)
    }

    public var reposChanged: Bool { repos != originalRepos }
    public var dependenciesChanged: Bool { dependencies != originalDependencies }
    public var hasChanges: Bool { reposChanged || dependenciesChanged }
    public var hasPendingInputs: Bool {
        !repoInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !dependencyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    public var canAttemptSave: Bool { !saving && (hasChanges || hasPendingInputs) }

    @discardableResult
    public mutating func addRepo(_ raw: String) -> Bool {
        saveError = nil
        if let problem = cardRepoProblem(raw, existing: repos) {
            repoError = problem
            return false
        }
        repos.append(normalizeCardRepo(raw))
        repoError = nil
        validationError = nil
        return true
    }

    @discardableResult
    public mutating func addRepoFromInput() -> Bool {
        guard addRepo(repoInput) else { return false }
        repoInput = ""
        return true
    }

    public mutating func removeRepo(_ repo: String) {
        repos.removeAll { $0.lowercased() == repo.lowercased() }
        repoError = nil
        validationError = nil
        saveError = nil
    }

    @discardableResult
    public mutating func addDependency(_ raw: String, context: CardDependencyContext) -> Bool {
        saveError = nil
        if let problem = cardDependencyProblem(raw, existing: dependencies, context: context) {
            dependencyError = problem
            return false
        }
        dependencies.append(normalizeCardDependency(raw, context: context))
        dependencyError = nil
        validationError = nil
        return true
    }

    @discardableResult
    public mutating func addDependencyFromInput(context: CardDependencyContext) -> Bool {
        guard addDependency(dependencyInput, context: context) else { return false }
        dependencyInput = ""
        return true
    }

    public mutating func removeDependency(_ dep: String) {
        dependencies.removeAll { $0.lowercased() == dep.lowercased() }
        dependencyError = nil
        validationError = nil
        saveError = nil
    }

    /// Attempts to add any non-empty text left in the repo or dependency fields before saving.
    /// Keeps invalid text in place with its error so pending edits are never lost.
    @discardableResult
    public mutating func commitPendingInputs(context: CardDependencyContext) -> Bool {
        var ok = true
        if !repoInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !addRepoFromInput() { ok = false }
        }
        if !dependencyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !addDependencyFromInput(context: context) { ok = false }
        }
        return ok
    }

    /// Card-level validation problem shown live before clicking Save, or nil.
    public func liveValidationProblem(desc: String, list: ListKind, context: CardDependencyContext) -> String? {
        guard hasChanges else { return nil }
        return validateCardRelations(
            repos: repos,
            dependencies: dependencies,
            list: list,
            currentDesc: desc,
            reposChanged: reposChanged,
            dependenciesChanged: dependenciesChanged,
            context: context
        )
    }

    /// Validates all pending edits and returns the updated description ready to persist, or records the error while
    /// keeping every pending edit intact.
    public mutating func prepareSave(
        desc: String,
        list: ListKind,
        context: CardDependencyContext
    ) -> Result<String, CardRelationsError> {
        saveError = nil
        validationError = nil
        guard commitPendingInputs(context: context) else {
            let msg = repoError ?? dependencyError ?? coreText("Fix the highlighted errors before saving.", table: cardRelationsTable)
            return .failure(.validation(msg))
        }
        if let problem = validateCardRelations(
            repos: repos,
            dependencies: dependencies,
            list: list,
            currentDesc: desc,
            reposChanged: reposChanged,
            dependenciesChanged: dependenciesChanged,
            context: context
        ) {
            validationError = problem
            return .failure(.validation(problem))
        }
        let updated = updatingCardRelations(
            in: desc,
            repos: repos,
            dependencies: dependencies,
            reposChanged: reposChanged,
            dependenciesChanged: dependenciesChanged
        )
        return .success(updated)
    }

    /// Records a persistence failure without discarding pending repositories, dependencies or typed inputs.
    public mutating func recordSaveFailure(_ message: String) {
        saving = false
        saveError = message
    }
}

/// One candidate card offered in the dependency picker.
public struct CardDependencyOption: Equatable, Identifiable, Sendable {
    public var id: String
    public var cardID: String
    public var title: String
    public var project: String
    public var list: ListKind

    public init(id: String, cardID: String, title: String, project: String, list: ListKind) {
        self.id = id
        self.cardID = cardID
        self.title = title
        self.project = project
        self.list = list
    }
}

/// Repositories to suggest in the quick picker: project repos first, then other known repos, excluding already-selected ones.
public func cardRelationRepoSuggestions(
    projectRepos: [String],
    otherRepos: [String],
    excluding current: [String]
) -> (project: [String], other: [String]) {
    var seen = Set(current.map { $0.lowercased() })
    var projectOut: [String] = []
    var otherOut: [String] = []
    for repo in projectRepos.sorted(by: { $0.lowercased() < $1.lowercased() }) {
        let trimmed = normalizeCardRepo(repo)
        guard isValidCardRepo(trimmed), seen.insert(trimmed.lowercased()).inserted else { continue }
        projectOut.append(trimmed)
    }
    for repo in otherRepos.sorted(by: { $0.lowercased() < $1.lowercased() }) {
        let trimmed = normalizeCardRepo(repo)
        guard isValidCardRepo(trimmed), seen.insert(trimmed.lowercased()).inserted else { continue }
        otherOut.append(trimmed)
    }
    return (projectOut, otherOut)
}

/// Candidate cards to suggest in the dependency picker: same-project cards first, excluding self, discarded, already listed,
/// and any card that would introduce a dependency cycle.
public func cardRelationDependencySuggestions(
    project: String,
    tasks: [TaskItem],
    lists: [TrelloList] = [],
    excluding current: [String],
    context: CardDependencyContext
) -> (project: [CardDependencyOption], other: [CardDependencyOption]) {
    var seen = Set(current.map { context.canonical($0).lowercased() })
    var projectOut: [CardDependencyOption] = []
    var otherOut: [CardDependencyOption] = []

    func appendCandidate(id: String, shortLink: String, title: String, cardProject: String, list: ListKind) {
        guard list != .discarded else { return }
        let ref = context.canonical(id)
        let candidate = isValidCardDependencyID(ref) ? ref : context.canonical(shortLink)
        guard isValidCardDependencyID(candidate) else { return }
        guard !context.isSelf(candidate), !context.wouldCycle(adding: candidate) else { return }
        guard seen.insert(candidate.lowercased()).inserted else { return }
        let option = CardDependencyOption(id: candidate, cardID: id, title: title, project: cardProject, list: list)
        if sameName(cardProject, project) {
            projectOut.append(option)
        } else {
            otherOut.append(option)
        }
    }

    for task in tasks {
        appendCandidate(id: task.id, shortLink: task.shortLink, title: task.title, cardProject: task.project, list: task.list)
    }
    for list in lists {
        guard let kind = ListKind(listName: list.name) else { continue }
        for card in list.cards {
            let (cardProject, title) = parseTitle(card.name)
            appendCandidate(id: card.id, shortLink: card.shortLink, title: title, cardProject: cardProject, list: kind)
        }
    }

    let order: (CardDependencyOption, CardDependencyOption) -> Bool = { a, b in
        if let an = cfNumber(a.id), let bn = cfNumber(b.id), an != bn { return an > bn }
        return a.id.localizedStandardCompare(b.id) == .orderedAscending
    }
    return (projectOut.sorted(by: order), otherOut.sorted(by: order))
}

private func cfNumber(_ id: String) -> Int? {
    guard id.hasPrefix("CF-") else { return nil }
    return Int(id.dropFirst(3))
}
