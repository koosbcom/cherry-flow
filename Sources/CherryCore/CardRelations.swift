import Foundation

// CF-504: reading, validating, reconciling, editing and rewriting a card's repositories (`Repo:` / `Repos:`)
// and dependencies (`Depends on:`) from the Cherry Flow interface.

private let cardRelationsTable = "CardRelations"
private let cardRelationsMaxLength = 16_384
private let cardRelationsToDoMaxLength = 8_000
private let cardRelationsProjectRulesCRLF = "\r\n\r\n## Project rules\r\n"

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

/// Canonical lookup key matching CherryAgent (`Store.resolve`): `CF-N` is normalized to uppercase `CF-`,
/// while 8-character short links and Trello IDs remain strictly case-sensitive.
public func cardDependencyKey(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let match = trimmed.wholeMatch(of: /(?i:cf)-(\d+)/) {
        return "CF-\(match.output.1)"
    }
    return trimmed
}

/// Card metadata returned by CherryAgent's single-card lookup (`GET /1/cards/<id>`), including archived cards.
public struct ResolvedCardInfo: Equatable, Sendable, Decodable {
    public var id: String
    public var shortLink: String
    public var name: String
    public var desc: String?
    public var closed: Bool?
    public var idBoard: String?

    public init(id: String, shortLink: String, name: String, desc: String? = nil, closed: Bool? = nil, idBoard: String? = nil) {
        self.id = id
        self.shortLink = shortLink
        self.name = name
        self.desc = desc
        self.closed = closed
        self.idBoard = idBoard
    }

    public var title: String { parseTitle(name).title }
    public var dependencies: [String] { cardDependencies(desc ?? "") }
}

/// Identifies the board and store a card belongs to so drafts and saves never cross boards (CF-504).
public struct CardRelationsOrigin: Hashable, Sendable {
    public var folder: String
    public var store: CardStore
    public var trelloStore: CardStore?
    public var boardID: String?
    public var canonicalBoardID: String?
    public var sample: Bool

    public init(
        folder: String,
        store: CardStore,
        trelloStore: CardStore?,
        boardID: String?,
        canonicalBoardID: String?,
        sample: Bool
    ) {
        self.folder = folder
        self.store = store
        self.trelloStore = trelloStore
        self.boardID = boardID
        self.canonicalBoardID = canonicalBoardID
        self.sample = sample
    }
}

/// Draft key bound to both a card's board origin and its ID.
public struct CardRelationsDraftKey: Hashable, Sendable {
    public var origin: CardRelationsOrigin
    public var cardID: String

    public init(origin: CardRelationsOrigin, cardID: String) {
        self.origin = origin
        self.cardID = cardID
    }
}

/// A recently saved card description tracked with its monotonic write sequence so stale board polls never revert it.
public struct SavedCardDescription: Equatable, Sendable {
    public var origin: CardRelationsOrigin
    public var cardID: String
    public var desc: String
    public var seq: UInt64

    public init(origin: CardRelationsOrigin, cardID: String, desc: String, seq: UInt64) {
        self.origin = origin
        self.cardID = cardID
        self.desc = desc
        self.seq = seq
    }
}

/// Replaces `desc` on a single card within `lists`, leaving every other card untouched.
public func applyingCardDescription(_ desc: String, to lists: [TrelloList], cardID: String) -> [TrelloList] {
    lists.map { list in
        var copy = list
        copy.cards = list.cards.map { card in
            var c = card
            if c.id == cardID { c.desc = desc }
            return c
        }
        return copy
    }
}

/// Overlays any card descriptions saved after a board read began (`entry.seq > readSeq`) and retires older entries
/// whose saves are already reflected by the newer board read (`entry.seq <= readSeq`).
public func reconcileBoardRead(
    lists: [TrelloList],
    readSeq: UInt64,
    origin: CardRelationsOrigin,
    saved: inout [CardRelationsDraftKey: SavedCardDescription]
) -> (lists: [TrelloList], hadPendingNewerWrites: Bool) {
    var result = lists
    var pending = false
    var retired: [CardRelationsDraftKey] = []

    for (key, entry) in saved where key.origin == origin {
        if entry.seq > readSeq {
            result = applyingCardDescription(entry.desc, to: result, cardID: entry.cardID)
            pending = true
        } else {
            retired.append(key)
        }
    }
    for key in retired { saved.removeValue(forKey: key) }
    return (result, pending)
}

/// Board knowledge used to validate dependency references and detect circular dependencies.
/// Short-link matching is strictly case-sensitive to match CherryAgent (`Store.resolve`).
public struct CardDependencyContext: Equatable, Sendable {
    public var cardID: String
    public var cardShortLink: String
    public var knownCards: Set<String>
    /// Maps canonical lookup keys (`CF-N` uppercase; short links and Trello IDs exact case) to canonical references.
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

    public init(
        cardID: String,
        cardShortLink: String = "",
        lists: [TrelloList],
        dispatcher: DispatcherData? = nil,
        resolvedCards: [ResolvedCardInfo] = []
    ) {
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
            if let ref {
                known.insert(ref)
                canonical[cardDependencyKey(ref)] = ref
                if !id.isEmpty {
                    known.insert(id)
                    canonical[cardDependencyKey(id)] = ref
                }
                if !shortLink.isEmpty {
                    known.insert(shortLink)
                    canonical[cardDependencyKey(shortLink)] = ref
                }
            }
            return ref
        }

        var openDepRefs: Set<String> = []
        for list in lists {
            for card in list.cards {
                if let ref = register(card.id, shortLink: card.shortLink) {
                    openDepRefs.insert(ref)
                    rawDeps.append((ref: ref, deps: cardDependencies(card.desc)))
                }
            }
        }
        for info in resolvedCards {
            if let ref = register(info.id, shortLink: info.shortLink), !openDepRefs.contains(ref) {
                let deps = info.dependencies
                if !deps.isEmpty {
                    rawDeps.append((ref: ref, deps: deps))
                }
            }
        }
        if let dispatcher {
            for (key, state) in dispatcher.cards {
                let idKey = cardDependencyKey(key)
                if canonical[idKey] == nil {
                    _ = register(key, shortLink: state.shortLink)
                } else if !state.shortLink.isEmpty {
                    let shortKey = cardDependencyKey(state.shortLink)
                    known.insert(state.shortLink)
                    if canonical[shortKey] == nil, let ref = canonical[idKey] {
                        canonical[shortKey] = ref
                    }
                }
            }
        }

        var graph: [String: [String]] = [:]
        for item in rawDeps {
            graph[item.ref] = item.deps.map { canonical[cardDependencyKey($0)] ?? cardDependencyKey($0) }
        }
        self.knownCards = known
        self.canonicalIDs = canonical
        self.dependenciesByCard = graph
    }

    /// The canonical dependency reference for this card itself, when it has one.
    public var selfReference: String {
        canonicalIDs[cardDependencyKey(cardID)]
            ?? (cardShortLink.isEmpty ? nil : canonicalIDs[cardDependencyKey(cardShortLink)])
            ?? (isValidCardDependencyID(cardID) ? cardID : (isValidCardDependencyID(cardShortLink) ? cardShortLink : cardID))
    }

    /// Resolves an input token (such as `cf-12` or an exact-case short link) to its canonical reference when known.
    public func canonical(_ raw: String) -> String {
        let extracted = extractDependencyToken(raw)
        let key = cardDependencyKey(extracted)
        if let mapped = canonicalIDs[key] { return mapped }
        return key
    }

    /// Returns the canonical reference when `raw` matches a known card (with exact case for short links), else nil.
    public func resolve(_ raw: String) -> String? {
        let extracted = extractDependencyToken(raw)
        let key = cardDependencyKey(extracted)
        if let mapped = canonicalIDs[key] { return mapped }
        if knownCards.contains(key) { return key }
        return nil
    }

    public func isSelf(_ candidate: String) -> Bool {
        let key = cardDependencyKey(canonical(candidate))
        return selfTargetKeys.contains(key)
    }

    public func isKnown(_ candidate: String) -> Bool {
        resolve(candidate) != nil
    }

    private var selfTargetKeys: Set<String> {
        var out: Set<String> = []
        if !cardID.isEmpty { out.insert(cardDependencyKey(cardID)) }
        if !cardShortLink.isEmpty { out.insert(cardDependencyKey(cardShortLink)) }
        let selfRef = selfReference
        if !selfRef.isEmpty { out.insert(cardDependencyKey(selfRef)) }
        return out
    }

    /// True when making this card depend on `candidate` would form a dependency cycle back to this card.
    public func wouldCycle(adding candidate: String) -> Bool {
        let start = canonical(candidate)
        let targets = selfTargetKeys
        let startKey = cardDependencyKey(start)
        if targets.contains(startKey) { return true }
        var visited: Set<String> = [startKey]
        var queue = [start]
        var index = 0
        while index < queue.count {
            let current = queue[index]
            index += 1
            for next in dependenciesByCard[current] ?? [] {
                let resolved = canonical(next)
                let key = cardDependencyKey(resolved)
                if targets.contains(key) { return true }
                if visited.insert(key).inserted { queue.append(resolved) }
            }
        }
        return false
    }

    /// Canonical keys of every card (including self) that would create a dependency cycle if added as a dependency of this card.
    /// Computed once in O(V + E) via reverse BFS instead of running `wouldCycle` per candidate card.
    public func cyclicCandidateKeys() -> Set<String> {
        var reverse: [String: [String]] = [:]
        reverse.reserveCapacity(dependenciesByCard.count)
        for (source, deps) in dependenciesByCard {
            let sourceKey = cardDependencyKey(canonicalIDs[source] ?? canonical(source))
            for dep in deps {
                let depKey = cardDependencyKey(canonicalIDs[dep] ?? canonical(dep))
                reverse[depKey, default: []].append(sourceKey)
            }
        }
        let targets = selfTargetKeys
        var cyclic = targets
        var queue = Array(targets)
        var index = 0
        while index < queue.count {
            let current = queue[index]
            index += 1
            for dependent in reverse[current] ?? [] where cyclic.insert(dependent).inserted {
                queue.append(dependent)
            }
        }
        return cyclic
    }
}

/// Collects every valid non-self dependency reference from the draft's dependencies, pending input,
/// and optionally a fresh card description, deduplicated by `cardDependencyKey`.
public func cardDependencyTraversalSeeds(
    draft: CardRelationsDraft,
    freshDesc: String? = nil,
    context: CardDependencyContext
) -> [String] {
    var raw: [String] = draft.dependencies
    let pending = draft.dependencyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    if !pending.isEmpty {
        raw.append(pending)
    }
    if let freshDesc {
        raw.append(contentsOf: cardDependencies(freshDesc))
    }
    var out: [String] = []
    var seen: Set<String> = []
    for item in raw {
        let norm = normalizeCardDependency(item, context: context)
        guard isValidCardDependencyID(norm), !context.isSelf(norm) else { continue }
        let key = cardDependencyKey(norm)
        if seen.insert(key).inserted { out.append(key) }
    }
    return out
}

/// Walks the transitive dependency graph starting from `seeds`.
/// Open cards in `lists` are traversed in memory without network fetches (indexed by both `id` and `shortLink`);
/// non-open cards without a cached `desc` are fetched via `fetch`, with `maxFetches` bounding only network fetches.
public func resolveTransitiveCardDependencies(
    seeds: [String],
    lists: [TrelloList],
    cached: [String: ResolvedCardInfo] = [:],
    maxFetches: Int = 64,
    fetch: (String) async -> ResolvedCardInfo?
) async -> [ResolvedCardInfo] {
    struct OpenNode {
        let idKey: String
        let shortKey: String
        let dependencies: [String]
    }
    var openByKey: [String: OpenNode] = [:]
    for list in lists {
        for card in list.cards {
            let idKey = cardDependencyKey(card.id)
            let shortKey = cardDependencyKey(card.shortLink)
            let node = OpenNode(idKey: idKey, shortKey: shortKey, dependencies: cardDependencies(card.desc))
            if !idKey.isEmpty { openByKey[idKey] = node }
            if !shortKey.isEmpty { openByKey[shortKey] = node }
        }
    }

    var queue = seeds.map(cardDependencyKey)
    var visited: Set<String> = []
    var collected: [ResolvedCardInfo] = []
    var collectedKeys: Set<String> = []
    var fetchCount = 0
    var index = 0

    while index < queue.count {
        let key = queue[index]
        index += 1
        guard !key.isEmpty, visited.insert(key).inserted else { continue }

        if let open = openByKey[key] {
            if !open.idKey.isEmpty { visited.insert(open.idKey) }
            if !open.shortKey.isEmpty { visited.insert(open.shortKey) }
            for dep in open.dependencies {
                let depKey = cardDependencyKey(dep)
                if !depKey.isEmpty && !visited.contains(depKey) {
                    queue.append(depKey)
                }
            }
            continue
        }

        let resolved: ResolvedCardInfo?
        if let hit = cached[key], hit.desc != nil {
            resolved = hit
        } else {
            guard fetchCount < maxFetches else { continue }
            fetchCount += 1
            resolved = await fetch(key)
        }
        guard let info = resolved else { continue }

        let idKey = cardDependencyKey(info.id)
        let shortKey = cardDependencyKey(info.shortLink)
        if !idKey.isEmpty { visited.insert(idKey) }
        if !shortKey.isEmpty { visited.insert(shortKey) }
        let dedupeKey = idKey.isEmpty ? shortKey : idKey
        if !dedupeKey.isEmpty && collectedKeys.insert(dedupeKey).inserted {
            collected.append(info)
        }

        for dep in info.dependencies {
            let depKey = cardDependencyKey(dep)
            if !depKey.isEmpty && !visited.contains(depKey) {
                queue.append(depKey)
            }
        }
    }
    return collected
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
/// Pass `allowUnknown: true` when validating a dependency that already existed on the card (e.g. an archived card)
/// or when the caller is about to verify an unknown reference through CherryAgent.
public func cardDependencyProblem(
    _ raw: String,
    existing: [String] = [],
    context: CardDependencyContext,
    allowUnknown: Bool = false
) -> String? {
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
    let key = cardDependencyKey(normalized)
    if existing.contains(where: { cardDependencyKey(context.canonical($0)) == key }) {
        return coreText("%@ is already listed as a dependency.", table: cardRelationsTable, normalized)
    }
    if !allowUnknown && !context.isKnown(normalized) {
        return coreText("Card %@ was not found on the board.", table: cardRelationsTable, normalized)
    }
    if context.wouldCycle(adding: normalized) {
        return coreText("Adding %@ would create a dependency cycle.", table: cardRelationsTable, normalized)
    }
    return nil
}

/// Rewrites the `Repo:` / `Repos:` and `Depends on:` lines of a card description while leaving the rest of the card
/// (including per-repository `Path:`/`Spec:` metadata after `·`, per-line LF/CRLF endings, and any appended `<project-rules>` block) untouched.
public func updatingCardRelations(
    in desc: String,
    repos: [String],
    dependencies: [String],
    reposChanged: Bool = true,
    dependenciesChanged: Bool = true
) -> String {
    guard reposChanged || dependenciesChanged else { return desc }
    let (body, rulesSuffix) = splitProjectRulesBlock(desc)
    var lines = splitLinesPreservingStructure(body)
    let defaultEnding = lines.first(where: { !$0.ending.isEmpty })?.ending ?? "\n"

    if reposChanged {
        lines = rewriteRepoLines(in: lines, repos: repos, isStageCard: stageLine(body) != nil, defaultEnding: defaultEnding)
    }
    if dependenciesChanged {
        lines = rewriteDependsOnLines(in: lines, dependencies: dependencies, defaultEnding: defaultEnding)
    }

    let rebuiltBody = lines.map { $0.text + $0.ending }.joined()
    return rebuiltBody + rulesSuffix
}

private struct PreservedLine {
    var text: String
    var ending: String
}

private func splitProjectRulesBlock(_ desc: String) -> (body: String, suffix: String) {
    guard desc.contains("<project-rules ") else { return (desc, "") }
    let matches = desc.matches(of: #/(?:\r\n|\r|\n){2}## Project rules(?:\r\n|\r|\n){2}<project-rules /#)
    for match in matches.reversed() where desc.range(of: "</project-rules>", range: match.range.upperBound..<desc.endIndex) != nil {
        return (String(desc[..<match.range.lowerBound]), String(desc[match.range.lowerBound...]))
    }
    return (desc, "")
}

/// Splits text on `\r\n`, `\r`, or `\n` at the Unicode scalar level while keeping each line's exact original line ending.
private func splitLinesPreservingStructure(_ text: String) -> [PreservedLine] {
    guard !text.isEmpty else { return [] }
    var out: [PreservedLine] = []
    let scalars = text.unicodeScalars
    var start = scalars.startIndex
    var index = start
    while index < scalars.endIndex {
        let scalar = scalars[index]
        if scalar == "\r" {
            let lineText = String(scalars[start..<index])
            let next = scalars.index(after: index)
            if next < scalars.endIndex && scalars[next] == "\n" {
                out.append(PreservedLine(text: lineText, ending: "\r\n"))
                index = scalars.index(after: next)
            } else {
                out.append(PreservedLine(text: lineText, ending: "\r"))
                index = next
            }
            start = index
        } else if scalar == "\n" {
            out.append(PreservedLine(text: String(scalars[start..<index]), ending: "\n"))
            index = scalars.index(after: index)
            start = index
        } else {
            index = scalars.index(after: index)
        }
    }
    if start < scalars.endIndex {
        out.append(PreservedLine(text: String(scalars[start..<scalars.endIndex]), ending: ""))
    }
    return out
}

private struct CodeFence: Equatable {
    let marker: Character
    let length: Int
}

/// CommonMark fenced code block opener: 0-3 leading spaces, 3+ backticks (with no backticks in info string) or 3+ tildes.
private func openingCodeFence(in line: Substring) -> CodeFence? {
    var idx = line.startIndex
    var spaces = 0
    while idx < line.endIndex && line[idx] == " " && spaces < 3 {
        spaces += 1
        idx = line.index(after: idx)
    }
    guard idx < line.endIndex else { return nil }
    let marker = line[idx]
    guard marker == "`" || marker == "~" else { return nil }
    var count = 0
    while idx < line.endIndex && line[idx] == marker {
        count += 1
        idx = line.index(after: idx)
    }
    guard count >= 3 else { return nil }
    if marker == "`" && line[idx...].contains("`") { return nil }
    return CodeFence(marker: marker, length: count)
}

/// CommonMark fenced code block closer: 0-3 leading spaces, same fence char with length >= opening length, trailing spaces/tabs only.
private func isClosingCodeFence(_ line: Substring, for fence: CodeFence) -> Bool {
    var idx = line.startIndex
    var spaces = 0
    while idx < line.endIndex && line[idx] == " " && spaces < 3 {
        spaces += 1
        idx = line.index(after: idx)
    }
    var count = 0
    while idx < line.endIndex && line[idx] == fence.marker {
        count += 1
        idx = line.index(after: idx)
    }
    guard count >= fence.length else { return false }
    return line[idx...].allSatisfy { $0 == " " || $0 == "\t" }
}

private func isSectionHeading(_ line: Substring) -> Bool {
    line.firstMatch(of: /^##\s/) != nil
}

/// The card header before the first markdown `## ` section heading (skipping CommonMark fenced code blocks).
/// Streams line-by-line and stops at the first section heading so large card bodies are never scanned or split.
public func cardMetadataHeader(_ body: String) -> String {
    guard !body.isEmpty else { return "" }
    var out: [Substring] = []
    var activeFence: CodeFence?
    let scalars = body.unicodeScalars
    var start = scalars.startIndex
    var index = start

    func processLine(_ line: Substring) -> Bool {
        if let fence = activeFence {
            if isClosingCodeFence(line, for: fence) {
                activeFence = nil
            }
            return true
        }
        if let opened = openingCodeFence(in: line) {
            activeFence = opened
            return true
        }
        if isSectionHeading(line) { return false }
        out.append(line)
        return true
    }

    while index < scalars.endIndex {
        let scalar = scalars[index]
        if scalar == "\r" {
            let line = Substring(scalars[start..<index])
            if !processLine(line) { return out.joined(separator: "\n") }
            let next = scalars.index(after: index)
            index = (next < scalars.endIndex && scalars[next] == "\n") ? scalars.index(after: next) : next
            start = index
        } else if scalar == "\n" {
            let line = Substring(scalars[start..<index])
            if !processLine(line) { return out.joined(separator: "\n") }
            index = scalars.index(after: index)
            start = index
        } else {
            index = scalars.index(after: index)
        }
    }
    if start < scalars.endIndex {
        _ = processLine(Substring(scalars[start..<scalars.endIndex]))
    }
    return out.joined(separator: "\n")
}

/// Line indices in the header area (before the first `## ` heading and outside CommonMark fenced code blocks).
private func headerLineIndices(in lines: [PreservedLine]) -> [Int] {
    var indices: [Int] = []
    var activeFence: CodeFence?
    for (i, line) in lines.enumerated() {
        let slice = line.text[...]
        if let fence = activeFence {
            if isClosingCodeFence(slice, for: fence) {
                activeFence = nil
            }
            continue
        }
        if let opened = openingCodeFence(in: slice) {
            activeFence = opened
            continue
        }
        if isSectionHeading(slice) { break }
        indices.append(i)
    }
    return indices
}

private func rewriteRepoLines(
    in source: [PreservedLine],
    repos: [String],
    isStageCard: Bool,
    defaultEnding: String
) -> [PreservedLine] {
    var lines = source
    let headerIndices = headerLineIndices(in: lines)
    let repoIndices = headerIndices.filter { lines[$0].text.firstMatch(of: /^Repo:/) != nil }
    let reposIndices = headerIndices.filter { lines[$0].text.firstMatch(of: /^Repos:/) != nil }
    let allIndices = Set(repoIndices + reposIndices)

    // Preserve every distinct ` · Path: ... · Spec: ...` metadata pair per repository, including multiple lines for the same repo.
    var suffixesByRepo: [String: [String]] = [:]
    var orderedSuffixes: [String] = []
    for idx in repoIndices {
        guard let value = lines[idx].text.firstMatch(of: /^Repo:(.*)$/)?.output.1,
              let dot = value.firstIndex(of: "·") else { continue }
        let rest = value[dot...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !rest.isEmpty else { continue }
        let formattedSuffix = " " + rest
        if !orderedSuffixes.contains(formattedSuffix) { orderedSuffixes.append(formattedSuffix) }
        let head = value[..<dot]
        for part in head.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let repo = part.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard isValidCardRepo(repo) else { continue }
            let key = repo.lowercased()
            if !(suffixesByRepo[key] ?? []).contains(formattedSuffix) {
                suffixesByRepo[key, default: []].append(formattedSuffix)
            }
        }
    }
    let singleLineFallbackSuffix = repoIndices.count == 1 ? (orderedSuffixes.first ?? "") : ""

    let replacementTexts: [String]
    if repos.isEmpty {
        replacementTexts = orderedSuffixes.compactMap { suffix in
            let stripped = suffix.trimmingCharacters(in: CharacterSet(charactersIn: " \t·"))
            return stripped.isEmpty ? nil : stripped
        }
    } else if repos.count == 1 {
        let primary = repos[0]
        let primarySuffixes = suffixesByRepo[primary.lowercased()] ?? []
        var out: [String] = []
        if !primarySuffixes.isEmpty {
            for suffix in primarySuffixes {
                out.append("Repo: \(primary)\(suffix)")
            }
        } else {
            out.append("Repo: \(primary)\(singleLineFallbackSuffix)")
        }
        if isStageCard { out.append("Repos: \(primary)") }
        replacementTexts = out
    } else {
        var out: [String] = []
        let primary = repos[0]
        let primarySuffixes = suffixesByRepo[primary.lowercased()] ?? []
        if !primarySuffixes.isEmpty {
            for suffix in primarySuffixes {
                out.append("Repo: \(primary)\(suffix)")
            }
        } else {
            out.append("Repo: \(primary)\(singleLineFallbackSuffix)")
        }
        for repo in repos.dropFirst() {
            for suffix in suffixesByRepo[repo.lowercased()] ?? [] {
                out.append("Repo: \(repo)\(suffix)")
            }
        }
        out.append("Repos: \(repos.joined(separator: ", "))")
        replacementTexts = out
    }

    if let insertAt = allIndices.min() {
        let sortedRemoved = allIndices.sorted()
        let firstNonEmptyEnding = sortedRemoved.lazy.map { lines[$0].ending }.first(where: { !$0.isEmpty }) ?? defaultEnding
        let lastRemovedEnding = sortedRemoved.last.map { lines[$0].ending } ?? firstNonEmptyEnding
        lines = lines.enumerated().compactMap { allIndices.contains($0.offset) ? nil : $0.element }
        let clamped = min(insertAt, lines.count)
        let isAtEnd = clamped == lines.count
        let replacement = replacementTexts.enumerated().map { offset, lineText in
            let isLast = offset == replacementTexts.count - 1
            let ending = (isAtEnd && isLast) ? lastRemovedEnding : firstNonEmptyEnding
            return PreservedLine(text: lineText, ending: ending)
        }
        lines.insert(contentsOf: replacement, at: clamped)
        if replacement.isEmpty, clamped == 0 {
            while lines.first?.text == "" && lines.count > 1 { lines.removeFirst() }
        }
        return lines
    }

    guard !replacementTexts.isEmpty else { return lines }
    return insertHeaderLines(replacementTexts, into: lines, beforeDependsOn: true, defaultEnding: defaultEnding)
}

private func rewriteDependsOnLines(
    in source: [PreservedLine],
    dependencies: [String],
    defaultEnding: String
) -> [PreservedLine] {
    var lines = source
    let formatted: String
    if dependencies.isEmpty {
        formatted = "Depends on: none"
    } else {
        let entries = dependencies.enumerated().map { "D\($0.offset + 1) \($0.element)" }.joined(separator: ", ")
        formatted = "Depends on: \(entries)"
    }
    let indices = headerLineIndices(in: lines).filter { lines[$0].text.firstMatch(of: /^Depends on:/) != nil }
    if let first = indices.first {
        let lastRemovedWasTerminalWithoutNewline = indices.last == lines.count - 1 && lines[indices.last!].ending.isEmpty
        lines[first].text = formatted
        for i in indices.dropFirst().reversed() { lines.remove(at: i) }
        if lastRemovedWasTerminalWithoutNewline && first == lines.count - 1 {
            lines[first].ending = ""
        }
        return lines
    }
    return insertHeaderLines([formatted], into: lines, beforeDependsOn: false, defaultEnding: defaultEnding)
}

private func insertHeaderLines(
    _ insertedTexts: [String],
    into source: [PreservedLine],
    beforeDependsOn: Bool,
    defaultEnding: String
) -> [PreservedLine] {
    var lines = source
    guard !insertedTexts.isEmpty else { return lines }
    if lines.isEmpty {
        return insertedTexts.enumerated().map { offset, text in
            PreservedLine(text: text, ending: offset == insertedTexts.count - 1 ? "" : defaultEnding)
        }
    }

    func insertBlock(_ texts: [String], at index: Int, preferredEnding: String) {
        let blockEnding = preferredEnding.isEmpty ? defaultEnding : preferredEnding
        if index < lines.count {
            let block = texts.map { PreservedLine(text: $0, ending: blockEnding) }
            lines.insert(contentsOf: block, at: index)
        } else {
            let tailEnding = lines.last?.ending ?? ""
            if let lastIdx = lines.indices.last, lines[lastIdx].ending.isEmpty {
                lines[lastIdx].ending = blockEnding
            }
            let block = texts.enumerated().map { offset, text in
                PreservedLine(text: text, ending: offset == texts.count - 1 ? tailEnding : blockEnding)
            }
            lines.append(contentsOf: block)
        }
    }

    let headerIndices = headerLineIndices(in: lines)
    if beforeDependsOn, let depIndex = headerIndices.first(where: { lines[$0].text.firstMatch(of: /^Depends on:/) != nil }) {
        insertBlock(insertedTexts, at: depIndex, preferredEnding: lines[depIndex].ending)
        return lines
    }
    if !beforeDependsOn, let repoIndex = headerIndices.last(where: { lines[$0].text.firstMatch(of: /^Repos?:/) != nil }) {
        insertBlock(insertedTexts, at: repoIndex + 1, preferredEnding: lines[repoIndex].ending)
        return lines
    }
    if let headerEnd = headerIndices.last(where: { lines[$0].text.firstMatch(of: /^(?:Topic|Type|Stage|Executor|Base|Branch|Single PR):/) != nil }) {
        insertBlock(insertedTexts, at: headerEnd + 1, preferredEnding: lines[headerEnd].ending)
        return lines
    }
    if lines[0].text.hasPrefix("#") {
        insertBlock(insertedTexts + [""], at: 0, preferredEnding: lines[0].ending)
    } else {
        insertBlock(insertedTexts, at: 0, preferredEnding: lines[0].ending)
    }
    return lines
}

/// Validates a full set of repositories and dependencies for a card before saving.
/// Untouched relations (`reposChanged == false` or `dependenciesChanged == false`) are preserved without blocking unrelated edits.
public func validateCardRelations(
    repos: [String],
    dependencies: [String],
    list: ListKind,
    currentDesc: String,
    reposChanged: Bool = true,
    dependenciesChanged: Bool = true,
    preservedDependencies: Set<String> = [],
    servedRepos: Set<String>? = nil,
    context: CardDependencyContext
) -> String? {
    var seenRepos: [String] = []
    if reposChanged {
        if repos.isEmpty && cardRelationsListRequiresRepo(list) {
            return coreText("Cards in %@ need at least one repository.", table: cardRelationsTable, list.title)
        }
        for repo in repos {
            if let problem = cardRepoProblem(repo, existing: seenRepos) { return problem }
            seenRepos.append(normalizeCardRepo(repo))
        }
        if (list == .toDo || list == .ready), let served = servedRepos, let primary = seenRepos.first, !served.contains(primary) {
            return coreText("%@ is not configured for the dispatcher, so cards in %@ cannot use it as the primary repository.", table: cardRelationsTable, primary, list.title)
        }
    } else {
        seenRepos = repos
    }

    var seenDeps: [String] = []
    if dependenciesChanged {
        let preservedKeys = Set(preservedDependencies.map { cardDependencyKey(context.canonical($0)) })
        for dep in dependencies {
            let key = cardDependencyKey(context.canonical(dep))
            let allowUnknown = preservedKeys.contains(key)
            if let problem = cardDependencyProblem(dep, existing: seenDeps, context: context, allowUnknown: allowUnknown) { return problem }
            seenDeps.append(normalizeCardDependency(dep, context: context))
        }
    } else {
        seenDeps = dependencies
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

/// Validation, conflict, or persistence error while editing a card's repositories and dependencies.
public enum CardRelationsError: Error, Equatable, Sendable {
    case validation(String)
    case conflict(String)
    case save(String)

    public var message: String {
        switch self {
        case .validation(let text), .conflict(let text), .save(let text): text
        }
    }
}

/// Result of 3-way reconciling a user's pending draft against the latest card description on the board.
public struct ReconciledCardRelations: Equatable, Sendable {
    public var repos: [String]
    public var dependencies: [String]
    public var reposChanged: Bool
    public var dependenciesChanged: Bool
    public var preservedDependencies: Set<String>
}

private enum ListMergeOutcome {
    case merged([String], changed: Bool)
    case conflict
}

private func mergeRelationList(
    original: [String],
    local: [String],
    remote: [String],
    preservePrimaryOrder: Bool,
    key: (String) -> String
) -> ListMergeOutcome {
    let origKeys = original.map(key)
    let localKeys = local.map(key)
    let remoteKeys = remote.map(key)

    if localKeys == origKeys {
        return .merged(remote, changed: false)
    }
    if remoteKeys == origKeys {
        return .merged(local, changed: true)
    }

    let origSet = Set(origKeys)
    let localSet = Set(localKeys)
    let remoteSet = Set(remoteKeys)

    let userAddedKeys = Set(localKeys.filter { !origSet.contains($0) })
    let userRemovedKeys = Set(origKeys.filter { !localSet.contains($0) })
    let remoteAddedKeys = Set(remoteKeys.filter { !origSet.contains($0) })
    let remoteRemovedKeys = Set(origKeys.filter { !remoteSet.contains($0) })

    // Pure reorder on either side while the other side also edited conflicts.
    if (userAddedKeys.isEmpty && userRemovedKeys.isEmpty) || (remoteAddedKeys.isEmpty && remoteRemovedKeys.isEmpty) {
        return .conflict
    }

    // Overlapping modifications on the same element conflict.
    if !userRemovedKeys.isDisjoint(with: remoteRemovedKeys)
        || !userRemovedKeys.isDisjoint(with: remoteAddedKeys)
        || !userAddedKeys.isDisjoint(with: remoteAddedKeys)
        || !userAddedKeys.isDisjoint(with: remoteRemovedKeys) {
        return .conflict
    }

    // For repositories, concurrent conflicting changes to the primary repository (including removing a newly promoted primary) conflict.
    if preservePrimaryOrder {
        let origPrimary = origKeys.first
        let localPrimary = localKeys.first
        let remotePrimary = remoteKeys.first
        if localPrimary != origPrimary && remotePrimary != origPrimary && localPrimary != remotePrimary {
            return .conflict
        }
        if let remotePrimary, remotePrimary != origPrimary, userRemovedKeys.contains(remotePrimary) {
            return .conflict
        }
        if let localPrimary, localPrimary != origPrimary, remoteRemovedKeys.contains(localPrimary) {
            return .conflict
        }
    }

    var merged: [String] = []
    var seen: Set<String> = []
    for item in remote {
        let k = key(item)
        guard !userRemovedKeys.contains(k), seen.insert(k).inserted else { continue }
        merged.append(item)
    }
    for item in local where userAddedKeys.contains(key(item)) {
        let k = key(item)
        if seen.insert(k).inserted { merged.append(item) }
    }

    // If the user explicitly changed the primary repo while the remote kept the original primary, preserve the user's primary.
    if preservePrimaryOrder, localKeys.first != origKeys.first, remoteKeys.first == origKeys.first,
       let desiredPrimary = localKeys.first,
       let idx = merged.firstIndex(where: { key($0) == desiredPrimary }), idx > 0 {
        let chosen = merged.remove(at: idx)
        merged.insert(chosen, at: 0)
    }

    // Never silently promote a third repository to primary when both sides still had an explicit primary repository.
    if preservePrimaryOrder, let localPrimary = localKeys.first, let remotePrimary = remoteKeys.first,
       let mergedPrimary = merged.first.map(key),
       mergedPrimary != localPrimary && mergedPrimary != remotePrimary {
        return .conflict
    }

    // Both sides kept at least one item, yet combining disjoint removals emptied the list: treat as a conflict.
    if merged.isEmpty && !local.isEmpty && !remote.isEmpty {
        return .conflict
    }
    return .merged(merged, changed: merged.map(key) != remoteKeys)
}

/// 3-way reconciles a pending `CardRelationsDraft` against the freshly fetched card description.
/// Independent edits (e.g. local added repo A while remote added repo B, or remote edited another field) merge cleanly;
/// conflicting edits return `.conflict` so the caller can keep the pending draft intact for the user.
public func reconcileCardRelations(
    draft: CardRelationsDraft,
    freshDesc: String,
    context: CardDependencyContext
) -> Result<ReconciledCardRelations, CardRelationsError> {
    let freshRepos = cardRepos(freshDesc)
    let freshDeps = cardDependencies(freshDesc)

    let repoMerge = mergeRelationList(
        original: draft.originalRepos,
        local: draft.repos,
        remote: freshRepos,
        preservePrimaryOrder: true,
        key: { $0.lowercased() }
    )
    let mergedRepos: [String]
    let reposChanged: Bool
    switch repoMerge {
    case .merged(let items, let changed):
        mergedRepos = items
        reposChanged = changed
    case .conflict:
        return .failure(.conflict(coreText("This card's repositories changed on the board while you were editing. Your pending changes were kept — review and try again.", table: cardRelationsTable)))
    }

    let depKey: (String) -> String = { cardDependencyKey(context.canonical($0)) }
    let depMerge = mergeRelationList(
        original: draft.originalDependencies,
        local: draft.dependencies,
        remote: freshDeps,
        preservePrimaryOrder: false,
        key: depKey
    )
    let mergedDeps: [String]
    let depsChanged: Bool
    switch depMerge {
    case .merged(let items, let changed):
        mergedDeps = items
        depsChanged = changed
    case .conflict:
        return .failure(.conflict(coreText("This card's dependencies changed on the board while you were editing. Your pending changes were kept — review and try again.", table: cardRelationsTable)))
    }

    let preserved = Set((draft.originalDependencies + freshDeps).map(depKey))
    return .success(ReconciledCardRelations(
        repos: mergedRepos,
        dependencies: mergedDeps,
        reposChanged: reposChanged,
        dependenciesChanged: depsChanged,
        preservedDependencies: preserved
    ))
}

/// Editable draft state for one card's repositories and dependencies.
/// Keeps every pending edit intact across validation, conflict, and save failures until saved or cancelled.
public struct CardRelationsDraft: Equatable, Sendable {
    public var originalRepos: [String]
    public var originalDependencies: [String]
    public var repos: [String]
    public var dependencies: [String]
    public var repoInput: String = ""
    public var dependencyInput: String = ""
    public var repoError: String?
    public var dependencyError: String?
    public var validationError: String?
    public var saveError: String?
    public var saving: Bool = false

    public init(repos: [String], dependencies: [String]) {
        self.originalRepos = repos
        self.originalDependencies = dependencies
        self.repos = repos
        self.dependencies = dependencies
    }

    public init(desc: String) {
        self.init(repos: cardRepos(desc), dependencies: cardDependencies(desc))
    }

    public var reposChanged: Bool { repos != originalRepos }
    public var dependenciesChanged: Bool { dependencies != originalDependencies }
    public var hasChanges: Bool { reposChanged || dependenciesChanged }
    public var hasPendingInputs: Bool {
        !repoInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !dependencyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    public var canAttemptSave: Bool { !saving && (hasChanges || hasPendingInputs) }

    /// Dependency references that need CherryAgent lookup because they are newly added (or typed) and absent from open lists.
    public func unresolvedDependenciesNeedingLookup(context: CardDependencyContext) -> [String] {
        var candidates: [String] = []
        let origKeys = Set(originalDependencies.map { cardDependencyKey(context.canonical($0)) })
        for dep in dependencies {
            let norm = normalizeCardDependency(dep, context: context)
            let key = cardDependencyKey(norm)
            if !origKeys.contains(key), isValidCardDependencyID(norm), !context.isKnown(norm), !context.isSelf(norm) {
                candidates.append(norm)
            }
        }
        let pending = dependencyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pending.isEmpty {
            let norm = normalizeCardDependency(pending, context: context)
            if isValidCardDependencyID(norm), !context.isKnown(norm), !context.isSelf(norm) {
                candidates.append(norm)
            }
        }
        var out: [String] = []
        var seen: Set<String> = []
        for item in candidates where seen.insert(cardDependencyKey(item)).inserted {
            out.append(item)
        }
        return out
    }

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
        let key = cardDependencyKey(dep)
        dependencies.removeAll { cardDependencyKey($0) == key }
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
    public func liveValidationProblem(
        desc: String,
        list: ListKind,
        context: CardDependencyContext,
        servedRepos: Set<String>? = nil
    ) -> String? {
        guard hasChanges else { return nil }
        let preserved = Set(originalDependencies.map { cardDependencyKey(context.canonical($0)) })
        return validateCardRelations(
            repos: repos,
            dependencies: dependencies,
            list: list,
            currentDesc: desc,
            reposChanged: reposChanged,
            dependenciesChanged: dependenciesChanged,
            preservedDependencies: preserved,
            servedRepos: servedRepos,
            context: context
        )
    }

    /// Validates all pending edits (and optionally 3-way reconciles against `desc` when `reconcile == true`)
    /// and returns the updated description ready to persist, or records the error while keeping every pending edit intact.
    public mutating func prepareSave(
        desc: String,
        list: ListKind,
        context: CardDependencyContext,
        servedRepos: Set<String>? = nil,
        reconcile: Bool = false
    ) -> Result<String, CardRelationsError> {
        saveError = nil
        validationError = nil
        guard commitPendingInputs(context: context) else {
            let msg = repoError ?? dependencyError ?? coreText("Fix the highlighted errors before saving.", table: cardRelationsTable)
            return .failure(.validation(msg))
        }

        let targetRepos: [String]
        let targetDeps: [String]
        let targetReposChanged: Bool
        let targetDepsChanged: Bool
        let preservedDeps: Set<String>

        if reconcile {
            switch reconcileCardRelations(draft: self, freshDesc: desc, context: context) {
            case .success(let merged):
                targetRepos = merged.repos
                targetDeps = merged.dependencies
                targetReposChanged = merged.reposChanged
                targetDepsChanged = merged.dependenciesChanged
                preservedDeps = merged.preservedDependencies
            case .failure(let error):
                saveError = error.message
                return .failure(error)
            }
        } else {
            targetRepos = repos
            targetDeps = dependencies
            targetReposChanged = reposChanged
            targetDepsChanged = dependenciesChanged
            preservedDeps = Set((originalDependencies + cardDependencies(desc)).map { cardDependencyKey(context.canonical($0)) })
        }

        if let problem = validateCardRelations(
            repos: targetRepos,
            dependencies: targetDeps,
            list: list,
            currentDesc: desc,
            reposChanged: targetReposChanged,
            dependenciesChanged: targetDepsChanged,
            preservedDependencies: preservedDeps,
            servedRepos: servedRepos,
            context: context
        ) {
            validationError = problem
            return .failure(.validation(problem))
        }
        let updated = updatingCardRelations(
            in: desc,
            repos: targetRepos,
            dependencies: targetDeps,
            reposChanged: targetReposChanged,
            dependenciesChanged: targetDepsChanged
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
    let cyclic = context.cyclicCandidateKeys()
    var seen = Set(current.map { cardDependencyKey(context.canonical($0)) })
    var projectOut: [CardDependencyOption] = []
    var otherOut: [CardDependencyOption] = []

    func appendCandidate(id: String, shortLink: String, title: String, cardProject: String, list: ListKind) {
        guard list != .discarded else { return }
        let ref = context.canonical(id)
        let candidate = isValidCardDependencyID(ref) ? ref : context.canonical(shortLink)
        guard isValidCardDependencyID(candidate) else { return }
        let candidateKey = cardDependencyKey(candidate)
        guard !cyclic.contains(candidateKey), seen.insert(candidateKey).inserted else { return }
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

/// Shares card metadata and dependency context between renders of the card panel.
public struct CardRelationsBoardIndex: Equatable, Sendable {
    private let dependencyContext: CardDependencyContext
    private let titlesByKey: [String: String]
    private let taskIDsByKey: [String: String]
    public let descriptionsByCardID: [String: String]
    public let shortLinksByCardID: [String: String]
    public let boardRepos: Set<String>
    public let taskReposSet: Set<String>
    public let cardReposByProject: [String: Set<String>]

    public init(
        lists: [TrelloList],
        tasks: [TaskItem] = [],
        dispatcher: DispatcherData? = nil,
        resolvedCards: [ResolvedCardInfo] = []
    ) {
        dependencyContext = CardDependencyContext(
            cardID: "",
            lists: lists,
            dispatcher: dispatcher,
            resolvedCards: resolvedCards
        )

        var titles: [String: String] = [:]
        var descs: [String: String] = [:]
        var shortLinks: [String: String] = [:]

        func recordTitle(_ title: String, id: String, shortLink: String) {
            let idKey = cardDependencyKey(id)
            if !idKey.isEmpty && titles[idKey] == nil { titles[idKey] = title }
            let shortKey = cardDependencyKey(shortLink)
            if !shortKey.isEmpty && titles[shortKey] == nil { titles[shortKey] = title }
        }

        var taskIDs: [String: String] = [:]
        var allBoardRepos: Set<String> = []
        var taskRepoValues: Set<String> = []
        var projectCardRepos: [String: Set<String>] = [:]

        for list in lists {
            for card in list.cards {
                if descs[card.id] == nil { descs[card.id] = card.desc }
                if shortLinks[card.id] == nil { shortLinks[card.id] = card.shortLink }
                recordTitle(parseTitle(card.name).title, id: card.id, shortLink: card.shortLink)
            }
        }
        for task in tasks {
            recordTitle(task.title, id: task.id, shortLink: task.shortLink)
            let idKey = cardDependencyKey(task.id)
            if !idKey.isEmpty && taskIDs[idKey] == nil { taskIDs[idKey] = task.id }
            let shortKey = cardDependencyKey(task.shortLink)
            if !shortKey.isEmpty && taskIDs[shortKey] == nil { taskIDs[shortKey] = task.id }
            for repo in task.cardRepos { allBoardRepos.insert(repo) }
            if let repo = task.repo {
                allBoardRepos.insert(repo)
                taskRepoValues.insert(repo)
                projectCardRepos[task.project, default: []].insert(repo)
            }
            if let cardRepo = task.cardRepo { allBoardRepos.insert(cardRepo) }
        }

        for info in resolvedCards {
            recordTitle(info.title, id: info.id, shortLink: info.shortLink)
        }

        self.titlesByKey = titles
        self.taskIDsByKey = taskIDs
        self.descriptionsByCardID = descs
        self.shortLinksByCardID = shortLinks
        self.boardRepos = allBoardRepos
        self.taskReposSet = taskRepoValues
        self.cardReposByProject = projectCardRepos
    }

    public func context(for cardID: String, shortLink: String = "") -> CardDependencyContext {
        var context = dependencyContext
        context.cardID = cardID
        context.cardShortLink = shortLink
        return context
    }

    public func isKnown(_ raw: String) -> Bool {
        dependencyContext.isKnown(raw)
    }

    public func title(for ref: String) -> String? {
        titlesByKey[cardDependencyKey(dependencyContext.resolve(ref) ?? ref)]
    }

    public func taskID(for ref: String) -> String? {
        guard let resolved = dependencyContext.resolve(ref) else { return nil }
        return taskIDsByKey[cardDependencyKey(resolved)]
    }
}
