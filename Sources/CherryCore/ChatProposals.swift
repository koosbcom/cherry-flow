import Foundation

// Chat card-change proposals: parsing the agent's structured reply, checking every field against the board,
// recording a snapshot of each target card, detecting staleness, and formatting one fix request.

public let chatReplyStart = "=== CHAT REPLY ==="
public let chatReplyEnd = "=== END ==="

/// The six card changes the chat agent may propose. Nothing is written until the user presses Apply.
public enum ChatChangeKind: String, Codable, CaseIterable, Equatable, Sendable {
    case editTitle
    case editText
    case comment
    case move
    case create
    case answerDecision
}

/// Lists the chat agent may move a card between. Cards in Building, Verifying, Needs you or Done stay put.
public let chatMovableLists: Set<ListKind> = [.backlog, .toDo, .ready, .discarded]

/// One card change proposed by the chat agent, before or after validation.
public struct ChatProposal: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var kind: ChatChangeKind
    public var card: String?
    public var before: String?
    public var after: String?
    public var list: ListKind?
    public var title: String?
    public var why: String

    public init(
        id: String,
        kind: ChatChangeKind,
        card: String? = nil,
        before: String? = nil,
        after: String? = nil,
        list: ListKind? = nil,
        title: String? = nil,
        why: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.card = card
        self.before = before
        self.after = after
        self.list = list
        self.title = title
        self.why = why
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, card, before, after, list, title, why
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(ChatChangeKind.self, forKey: .kind)
        card = try c.decodeIfPresent(String.self, forKey: .card)
        before = try c.decodeIfPresent(String.self, forKey: .before)
        after = try c.decodeIfPresent(String.self, forKey: .after)
        if let listName = try c.decodeIfPresent(String.self, forKey: .list) {
            guard let parsed = ListKind(listName: listName) else {
                throw DecodingError.dataCorruptedError(forKey: .list, in: c, debugDescription: "Unknown list \(listName).")
            }
            list = parsed
        } else {
            list = nil
        }
        title = try c.decodeIfPresent(String.self, forKey: .title)
        why = try c.decodeIfPresent(String.self, forKey: .why) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(card, forKey: .card)
        try c.encodeIfPresent(before, forKey: .before)
        try c.encodeIfPresent(after, forKey: .after)
        try c.encodeIfPresent(list?.rawValue, forKey: .list)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encode(why, forKey: .why)
    }
}

/// What a target card looked like when a proposal was checked, so Apply can detect changes since then.
public struct CardSnapshot: Codable, Equatable, Sendable {
    public var card: String
    /// Supported Trello short link (or alias) when it differs from `card`, e.g. imported cards.
    public var shortLink: String?
    public var title: String
    public var desc: String
    public var list: ListKind
    /// Time of the card's open ask (`AnswerWindow.askAt`), when it has an unanswered decision open.
    public var openAskAt: Date?
    /// The card's open ask comment (`Decision.ask`), when it has an unanswered decision open.
    public var openAsk: TrelloComment?

    public init(
        card: String,
        shortLink: String? = nil,
        title: String,
        desc: String,
        list: ListKind,
        openAskAt: Date? = nil,
        openAsk: TrelloComment? = nil
    ) {
        self.card = card
        self.shortLink = (shortLink?.isEmpty == false && shortLink != card) ? shortLink : nil
        self.title = title
        self.desc = desc
        self.list = list
        self.openAskAt = openAskAt
        self.openAsk = openAsk
    }

    /// The open ask time for a decision (`AnswerWindow.askAt`), or nil when the decision is not open to an answer.
    public static func openAskAt(for decision: Decision?) -> Date? {
        guard let decision, case .yes(let window) = decision.answer else { return nil }
        return window.askAt
    }

    /// The open ask comment for a decision (`Decision.ask`), or nil when the decision is not open to an answer.
    public static func openAsk(for decision: Decision?) -> TrelloComment? {
        guard let decision, case .yes = decision.answer else { return nil }
        return decision.ask
    }

    /// Captures a card from the board using its current open decision state.
    public init(card: TrelloCard, list: ListKind, decision: Decision?) {
        self.init(
            card: card.id,
            shortLink: card.shortLink,
            title: card.name,
            desc: card.desc,
            list: list,
            openAskAt: Self.openAskAt(for: decision),
            openAsk: Self.openAsk(for: decision)
        )
    }

    /// Captures a card from the board by finding its current decision in `decisions`.
    public init(card: TrelloCard, list: ListKind, decisions: [Decision] = []) {
        let ids = Set([card.id, card.shortLink].filter { !$0.isEmpty })
        let matching = decisions.first { d in
            guard let task = d.card else { return false }
            return ids.contains(task.id) || (!task.shortLink.isEmpty && ids.contains(task.shortLink))
        }
        self.init(card: card, list: list, decision: matching)
    }

    private enum CodingKeys: String, CodingKey {
        case card, shortLink, title, desc, list, openAskAt, openAsk
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        card = try c.decode(String.self, forKey: .card)
        let rawShortLink = try c.decodeIfPresent(String.self, forKey: .shortLink)
        shortLink = (rawShortLink?.isEmpty == false && rawShortLink != card) ? rawShortLink : nil
        title = try c.decode(String.self, forKey: .title)
        desc = try c.decode(String.self, forKey: .desc)
        let listName = try c.decode(String.self, forKey: .list)
        guard let parsed = ListKind(listName: listName) else {
            throw DecodingError.dataCorruptedError(forKey: .list, in: c, debugDescription: "Unknown list \(listName).")
        }
        list = parsed
        openAskAt = try c.decodeIfPresent(Date.self, forKey: .openAskAt)
        openAsk = try c.decodeIfPresent(TrelloComment.self, forKey: .openAsk)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(card, forKey: .card)
        try c.encodeIfPresent(shortLink, forKey: .shortLink)
        try c.encode(title, forKey: .title)
        try c.encode(desc, forKey: .desc)
        try c.encode(list.rawValue, forKey: .list)
        try c.encodeIfPresent(openAskAt, forKey: .openAskAt)
        try c.encodeIfPresent(openAsk, forKey: .openAsk)
    }
}

/// The parsed chat reply: plain-text answer and/or explain blocks, structured proposals, and any shape problems.
public struct ChatReply: Equatable, Sendable {
    public var answer: String?
    public var blocks: [ExplainBlock]?
    public var proposals: [ChatProposal]
    public var problems: [String]

    public init(
        answer: String? = nil,
        blocks: [ExplainBlock]? = nil,
        proposals: [ChatProposal] = [],
        problems: [String] = []
    ) {
        self.answer = answer
        self.blocks = blocks
        self.proposals = proposals
        self.problems = problems
    }
}

/// A proposal that passed board validation, with the card snapshot captured at check time.
public struct CheckedProposal: Codable, Equatable, Identifiable, Sendable {
    public var id: String { proposal.id }
    public var proposal: ChatProposal
    /// What the target card looked like when checked. Nil for `create`.
    public var snapshot: CardSnapshot?
    /// True when the agent's `before` differed from the card and was replaced by the current value.
    public var refreshed: Bool

    public init(proposal: ChatProposal, snapshot: CardSnapshot?, refreshed: Bool = false) {
        self.proposal = proposal
        self.snapshot = snapshot
        self.refreshed = refreshed
    }
}

/// Why one proposal was refused during validation against the board.
public struct ChatRefusal: Error, Codable, Equatable, Sendable {
    public var proposalID: String
    public var kind: ChatChangeKind
    public var card: String?
    public var reason: String

    public init(proposalID: String, kind: ChatChangeKind, card: String? = nil, reason: String) {
        self.proposalID = proposalID
        self.kind = kind
        self.card = card
        self.reason = reason
    }
}

// MARK: - Parsing chat replies

/// Reads one JSON object between `=== CHAT REPLY ===` and `=== END ===` into an answer (text or explain blocks),
/// proposals, and any shape problems.
/// `credentials` are the names the project's cards declare on `Needs access:`; a command must read them through the wrapper.
public func parseChatReply(_ reply: String, credentials: Set<String> = []) -> ChatReply {
    let body: String
    do {
        body = try chatReplyJSON(reply)
    } catch {
        let message = (error as? ReplyProblem)?.message ?? "the reply markers could not be read"
        return ChatReply(problems: [message])
    }

    guard let value = try? JSONSerialization.jsonObject(with: Data(body.utf8)) else {
        return ChatReply(problems: [
            "the text between the markers is not valid JSON\(jsonPlace(body)). Check quotes, commas and brackets, and escape line breaks inside strings as \\n."
        ])
    }
    guard let object = value as? [String: Any] else {
        return ChatReply(problems: ["the reply must be one JSON object, in braces, not a list or a single value."])
    }

    var problems: [String] = []
    let allowedTopKeys: Set<String> = ["answer", "blocks", "proposals"]
    let extraKeys = object.keys.filter { !allowedTopKeys.contains($0) }.sorted()
    if !extraKeys.isEmpty {
        problems.append("unknown field(s): \(extraKeys.map { "\"\($0)\"" }.joined(separator: ", ")); use only \"answer\", \"blocks\" and \"proposals\"")
    }

    var answer: String?
    var reportedAnswerOrBlocksProblem = false
    if let rawAnswer = object["answer"], !(rawAnswer is NSNull) {
        if let text = rawAnswer as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                problems.append("\"answer\" is empty")
                reportedAnswerOrBlocksProblem = true
            } else {
                answer = trimmed
            }
        } else {
            problems.append("\"answer\" must be a string")
            reportedAnswerOrBlocksProblem = true
        }
    }

    var blocks: [ExplainBlock]?
    if let rawBlocks = object["blocks"], !(rawBlocks is NSNull) {
        let parsed = explainBlocks(from: rawBlocks, credentials: credentials)
        if !parsed.problems.isEmpty {
            problems += parsed.problems
            reportedAnswerOrBlocksProblem = true
        }
        if !parsed.blocks.isEmpty {
            blocks = parsed.blocks
        }
    }

    if answer == nil && blocks == nil && !reportedAnswerOrBlocksProblem {
        problems.append("the reply needs \"answer\" (text) or \"blocks\" (a list of explain blocks)")
    }

    var proposals: [ChatProposal] = []
    if let rawProposals = object["proposals"], !(rawProposals is NSNull) {
        guard let list = rawProposals as? [Any] else {
            problems.append("\"proposals\" must be a list of proposal objects")
            return ChatReply(answer: answer, blocks: blocks, proposals: [], problems: problems)
        }
        let parsed = parseProposals(list)
        proposals = parsed.proposals
        problems += parsed.problems
    }

    return ChatReply(answer: answer, blocks: blocks, proposals: proposals, problems: problems)
}

private func chatReplyJSON(_ text: String) throws -> String {
    var body = try chatReplyBody(text)
    if body.hasPrefix("```") {
        body = body.drop { $0 != "\n" }.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if body.hasSuffix("```") {
        body = String(body.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return body
}

private func chatReplyBody(_ text: String) throws -> String {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
    let trimmedLines = rawLines.map { $0.trimmingCharacters(in: .whitespaces) }
    let starts = trimmedLines.indices.filter { trimmedLines[$0] == chatReplyStart }
    guard !starts.isEmpty else {
        throw ReplyProblem("there is no `\(chatReplyStart)` line. End the reply with one JSON object between a line `\(chatReplyStart)` and a line `\(chatReplyEnd)`.")
    }
    for start in starts.reversed() {
        if let end = trimmedLines[(start + 1)...].firstIndex(of: chatReplyEnd) {
            return rawLines[(start + 1)..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    throw ReplyProblem("there is a `\(chatReplyStart)` line but no `\(chatReplyEnd)` line after it. Close the JSON object with a line `\(chatReplyEnd)`.")
}

private func parseProposals(_ array: [Any]) -> (proposals: [ChatProposal], problems: [String]) {
    let allowedKeys: Set<String> = ["id", "kind", "card", "before", "after", "list", "title", "why"]
    let allowedKinds = ChatChangeKind.allCases.map(\.rawValue).joined(separator: ", ")
    var proposals: [ChatProposal] = []
    var problems: [String] = []
    var seenIDs: Set<String> = []

    for (index, item) in array.enumerated() {
        let label = "proposal \(index + 1)"
        guard let o = item as? [String: Any] else {
            problems.append("\(label) must be a JSON object")
            continue
        }

        let extra = o.keys.filter { !allowedKeys.contains($0) }.sorted()
        if !extra.isEmpty {
            problems.append("\(label): unknown field(s) \(extra.map { "\"\($0)\"" }.joined(separator: ", "))")
        }

        guard let kindRaw = o["kind"] as? String, let kind = ChatChangeKind(rawValue: kindRaw) else {
            problems.append("\(label): \"kind\" must be one of \(allowedKinds)")
            continue
        }

        var malformed = false
        func optionalString(_ key: String) -> String? {
            guard let raw = o[key], !(raw is NSNull) else { return nil }
            guard let s = raw as? String else {
                problems.append("\(label): \"\(key)\" must be a string")
                malformed = true
                return nil
            }
            return s
        }

        let rawID = optionalString("id")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (rawID?.isEmpty == false) ? rawID! : "p\(index + 1)"
        let cardRaw = optionalString("card")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let card = (cardRaw?.isEmpty == false) ? cardRaw : nil
        let before = optionalString("before")
        let after = optionalString("after")
        let title = optionalString("title")
        let why = optionalString("why")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let listRaw = optionalString("list")?.trimmingCharacters(in: .whitespacesAndNewlines)

        var list: ListKind?
        if let listRaw, !listRaw.isEmpty {
            guard let parsed = ListKind(listName: listRaw) else {
                problems.append("\(label): \"list\" \"\(listRaw)\" is not a known list")
                malformed = true
                continue
            }
            list = parsed
        }

        if kind == .move {
            let afterTrimmed = after?.trimmingCharacters(in: .whitespacesAndNewlines)
            if list == nil, let afterTrimmed, !afterTrimmed.isEmpty {
                guard let parsed = ListKind(listName: afterTrimmed) else {
                    problems.append("\(label): \"after\" \"\(afterTrimmed)\" is not a known list")
                    malformed = true
                    continue
                }
                list = parsed
            } else if let list, let afterTrimmed, !afterTrimmed.isEmpty {
                if ListKind(listName: afterTrimmed) != list {
                    problems.append("\(label): \"list\" (\"\(list.rawValue)\") and \"after\" (\"\(afterTrimmed)\") do not match")
                    malformed = true
                }
            }
        }

        if malformed { continue }

        if !seenIDs.insert(id).inserted {
            problems.append("\(label): duplicate \"id\" \"\(id)\"")
            continue
        }

        proposals.append(ChatProposal(
            id: id,
            kind: kind,
            card: card,
            before: before,
            after: after,
            list: list,
            title: title,
            why: why
        ))
    }

    return (proposals, problems)
}

// MARK: - Validating proposals against the board

private let maxCardTextLength = 16_384

/// Checks every field of one proposal against the current project, cards and open decisions.
/// Replaces a stale `before` with the card's current value and marks `refreshed`.
/// Conversation-grounded repository and dependency facts established by the user for chat `create` proposals.
public struct ChatCreateContext: Equatable, Sendable {
    /// Repositories (`owner/repo`, lowercased) explicitly informed or confirmed in the conversation.
    public var establishedRepos: Set<String>
    /// True only when the user explicitly confirmed there are no dependencies.
    public var confirmedNoDependencies: Bool
    /// Card IDs (canonical `CF-` ids and `shortLink` aliases) informed or confirmed as dependencies.
    public var establishedDependencies: Set<String>

    public init(
        establishedRepos: Set<String> = [],
        confirmedNoDependencies: Bool = false,
        establishedDependencies: Set<String> = []
    ) {
        self.establishedRepos = Set(establishedRepos.map { $0.lowercased() })
        self.confirmedNoDependencies = confirmedNoDependencies
        self.establishedDependencies = establishedDependencies
    }

    /// Derives established repositories and dependencies chronologically from completed turns and the current question.
    public static func from(
        turns: [ChatTurn],
        question: String,
        screenContext: ChatScreenContext,
        knownRepos: Set<String> = [],
        cards: [CardSnapshot] = [],
        cardRepos: [String: String] = [:]
    ) -> ChatCreateContext {
        var aliasesByID: [String: Set<String>] = [:]
        var knownShortLinks: Set<String> = []
        var repoByCardID: [String: String] = [:]

        for card in cards {
            var group: Set<String> = [card.card]
            if let link = card.shortLink, !link.isEmpty {
                group.insert(link)
                knownShortLinks.insert(link)
            }
            for id in group {
                aliasesByID[id, default: []].formUnion(group)
            }
            if let repo = cardRepos[card.card] ?? repoLine(card.desc) {
                for id in group {
                    repoByCardID[id] = repo.lowercased()
                }
            }
        }
        for (cardID, repo) in cardRepos where repoByCardID[cardID] == nil {
            repoByCardID[cardID] = repo.lowercased()
        }

        var uniqueKnownRepos: Set<String> = []
        for repo in knownRepos {
            let trimmed = repo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty { uniqueKnownRepos.insert(trimmed) }
        }
        for repo in repoByCardID.values {
            uniqueKnownRepos.insert(repo)
        }

        var shortNameToRepos: [String: [String]] = [:]
        for repo in uniqueKnownRepos.sorted() {
            let parts = repo.split(separator: "/", maxSplits: 1)
            if parts.count == 2 {
                shortNameToRepos[String(parts[1]), default: []].append(repo)
            }
        }

        var establishedRepos: Set<String> = []
        var confirmedNoDependencies = false
        var establishedDependencies: Set<String> = []
        var lastEstablishedRepo: String?
        var hasProcessedTurn = false

        func resetForNextCard() {
            establishedRepos.removeAll()
            confirmedNoDependencies = false
            establishedDependencies.removeAll()
        }

        func recordRepo(_ repo: String) {
            let lower = repo.lowercased()
            establishedRepos.insert(lower)
            lastEstablishedRepo = lower
        }

        func addDependency(_ id: String) {
            establishedDependencies.insert(id)
            if let aliases = aliasesByID[id] {
                establishedDependencies.formUnion(aliases)
            }
        }

        func removeDependency(_ id: String) {
            establishedDependencies.remove(id)
            if let aliases = aliasesByID[id] {
                establishedDependencies.subtract(aliases)
            }
        }

        func processUserMessage(_ text: String, context: ChatScreenContext, priorAssistant: String?) {
            let userFolded = foldForGrounding(text)
            let priorFolded = priorAssistant.map(foldForGrounding) ?? ""
            let priorIsQuestion = (priorAssistant?.contains("?") ?? false) || hasAskCue(priorFolded)
            let priorAskedRepo = hasRepoCue(priorFolded) && priorIsQuestion
            let priorAskedDeps = priorFolded.contains("depend") && priorIsQuestion
            let priorAskedCreateInfo = priorAskedRepo || priorAskedDeps

            if hasProcessedTurn {
                if startsExplicitAnotherCardRequest(userFolded)
                    || (hasCreateCardIntent(userFolded) && !priorAskedCreateInfo) {
                    resetForNextCard()
                }
            }
            hasProcessedTurn = true

            var matchedRepoTokens: [String] = []
            let explicitRepos = extractExplicitRepos(in: text, knownRepos: uniqueKnownRepos)
            for repo in explicitRepos {
                recordRepo(repo)
                matchedRepoTokens.append(repo)
            }

            if hasRepoCue(userFolded) || priorAskedRepo {
                for (shortName, repos) in shortNameToRepos where repos.count == 1 {
                    if containsToken(shortName, in: userFolded) {
                        recordRepo(repos[0])
                        matchedRepoTokens.append(shortName)
                    }
                }
            }

            if referencesSameRepo(userFolded) {
                if let screenCard = context.card, let screenRepo = repoByCardID[screenCard] {
                    recordRepo(screenRepo)
                } else if let lastEstablishedRepo {
                    recordRepo(lastEstablishedRepo)
                }
            }

            if isAffirmativeReply(userFolded), priorAskedRepo, let prior = priorAssistant {
                for repo in extractExplicitRepos(in: prior, knownRepos: uniqueKnownRepos) {
                    recordRepo(repo)
                }
            }

            let allUserCards = extractCardRefs(in: text, knownShortLinks: knownShortLinks)
            let clauses = splitIntoDependencyClauses(text)
            let messageDeferredDeps = isDeferredDependencyText(userFolded)
            let messageShortCardList = !allUserCards.isEmpty
                && isShortCardListReply(text, cards: allUserCards, matchedRepoTokens: matchedRepoTokens)

            var excludedInMessage: Set<String> = []
            var addedCardsInMessage = false
            var explicitNoDepsInMessage = false
            var pendingDepHeader = false

            for clause in clauses {
                let clauseFolded = foldForGrounding(clause)
                let clauseCards = extractCardRefs(in: clause, knownShortLinks: knownShortLinks)
                let negated = isNegatedDependencyClause(clauseFolded, hasCards: !clauseCards.isEmpty)

                if negated && !clauseCards.isEmpty {
                    for id in clauseCards {
                        removeDependency(id)
                        excludedInMessage.insert(id)
                        if let aliases = aliasesByID[id] {
                            excludedInMessage.formUnion(aliases)
                        }
                    }
                    pendingDepHeader = false
                    continue
                }

                let isExplicitNoDeps = !isDeferredDependencyText(clauseFolded)
                    && (clauseCards.isEmpty
                        ? explicitlyConfirmsNoDependencies(clauseFolded)
                        : explicitlyConfirmsNoDependenciesGlobally(clauseFolded))
                if isExplicitNoDeps {
                    explicitNoDepsInMessage = true
                    pendingDepHeader = false
                    continue
                }

                if clauseCards.isEmpty {
                    if !negated,
                       hasDependencyCue(clauseFolded),
                       referencesScreenCard(clauseFolded),
                       let screenCard = context.card,
                       !screenCard.isEmpty {
                        addDependency(screenCard)
                        addedCardsInMessage = true
                        pendingDepHeader = false
                    } else {
                        pendingDepHeader = introducesDependencyList(clauseFolded)
                    }
                    continue
                }

                let clauseHasPositiveDepCue = hasDependencyCue(clauseFolded) || pendingDepHeader
                if clauseHasPositiveDepCue || priorAskedDeps || messageShortCardList {
                    for id in clauseCards where !excludedInMessage.contains(id) {
                        addDependency(id)
                        addedCardsInMessage = true
                    }
                }
            }

            let residualNoDeps = !messageDeferredDeps
                && priorAskedDeps
                && allUserCards.isEmpty
                && isResidualNegativeReply(text, matchedRepoTokens: matchedRepoTokens)
            let affirmedNoDeps = !messageDeferredDeps
                && priorAssistant != nil
                && assistantProposedNoDependencies(priorFolded)
                && isAffirmativeReply(userFolded)
                && allUserCards.isEmpty

            if explicitNoDepsInMessage || residualNoDeps || affirmedNoDeps {
                confirmedNoDependencies = true
                if !addedCardsInMessage {
                    establishedDependencies.removeAll()
                }
            }

            if addedCardsInMessage && !explicitNoDepsInMessage {
                confirmedNoDependencies = false
            }

            if !addedCardsInMessage && excludedInMessage.isEmpty && allUserCards.isEmpty,
               isAffirmativeReply(userFolded), priorAskedDeps, let prior = priorAssistant {
                let priorCards = extractCardRefs(in: prior, knownShortLinks: knownShortLinks)
                if !priorCards.isEmpty {
                    for id in priorCards {
                        addDependency(id)
                    }
                    confirmedNoDependencies = false
                }
            }
        }

        var priorAssistant: String?
        for turn in turns where !turn.pending {
            processUserMessage(turn.question, context: turn.context, priorAssistant: priorAssistant)

            let completedCreate = turn.proposals.contains { item in
                guard item.proposal.kind == .create else { return false }
                if case .refused = item.state { return false }
                return true
            }
            if completedCreate {
                resetForNextCard()
                priorAssistant = nil
                continue
            }

            var parts: [String] = []
            if let answer = turn.answer, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(answer)
            }
            if let blocks = turn.blocks {
                parts.append(contentsOf: blocks.flatMap(\.texts))
            }
            priorAssistant = parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        processUserMessage(question, context: screenContext, priorAssistant: priorAssistant)

        return ChatCreateContext(
            establishedRepos: establishedRepos,
            confirmedNoDependencies: confirmedNoDependencies,
            establishedDependencies: establishedDependencies
        )
    }
}

/// Checks every field of one proposal against the current project, cards and open decisions.
/// Replaces a stale `before` with the card's current value and marks `refreshed`.
public func validate(
    _ proposal: ChatProposal,
    project: String,
    cards: [CardSnapshot],
    decisions: [Decision] = [],
    createContext: ChatCreateContext? = nil
) -> Result<CheckedProposal, ChatRefusal> {
    func refuse(_ reason: String) -> Result<CheckedProposal, ChatRefusal> {
        .failure(ChatRefusal(proposalID: proposal.id, kind: proposal.kind, card: proposal.card, reason: reason))
    }

    let (knownCards, canonicalByAlias) = cardLookupMaps(cards: cards, decisions: decisions)
    let cardExists: (String) -> Bool = { knownCards.contains($0) }
    let canonicalID: (String) -> String = { canonicalByAlias[$0] ?? $0 }

    func matches(_ decision: Decision, target: CardSnapshot) -> Bool {
        guard let task = decision.card else { return false }
        let targetIDs = Set([target.card] + (target.shortLink.map { [$0] } ?? []))
        return targetIDs.contains(task.id) || (!task.shortLink.isEmpty && targetIDs.contains(task.shortLink))
    }

    func targetCard() -> Result<(CardSnapshot, CardSnapshot), ChatRefusal> {
        guard let cardID = proposal.card?.trimmingCharacters(in: .whitespacesAndNewlines), !cardID.isEmpty else {
            return .failure(ChatRefusal(proposalID: proposal.id, kind: proposal.kind, card: proposal.card, reason: "A \(proposal.kind.rawValue) proposal needs a card."))
        }
        guard let target = cards.first(where: { $0.card == cardID || $0.shortLink == cardID }) else {
            return .failure(ChatRefusal(proposalID: proposal.id, kind: proposal.kind, card: cardID, reason: "Card \(cardID) was not found on the board."))
        }
        let cardProject = parseTitle(target.title).project
        guard sameName(cardProject, project) else {
            return .failure(ChatRefusal(proposalID: proposal.id, kind: proposal.kind, card: target.card, reason: "Card \(target.card) belongs to \(cardProject), not \(project)."))
        }
        var snapshot = target
        let matchingDecision = decisions.first(where: { matches($0, target: target) })
        snapshot.openAskAt = CardSnapshot.openAskAt(for: matchingDecision)
        snapshot.openAsk = CardSnapshot.openAsk(for: matchingDecision)
        return .success((target, snapshot))
    }

    switch proposal.kind {
    case .editTitle:
        let target: CardSnapshot
        let snapshot: CardSnapshot
        switch targetCard() {
        case .success(let pair): (target, snapshot) = pair
        case .failure(let refusal): return .failure(refusal)
        }
        if let rawAfter = proposal.after, rawAfter.contains(where: \.isNewline) {
            return refuse("A card title must be a single line.")
        }
        if let rawTitleField = proposal.title, rawTitleField.contains(where: \.isNewline) {
            return refuse("A card title must be a single line.")
        }
        if let rawAfter = proposal.after, let rawTitleField = proposal.title {
            if rawAfter.trimmingCharacters(in: .whitespaces) != rawTitleField.trimmingCharacters(in: .whitespaces) {
                return refuse("An editTitle proposal has conflicting \"after\" and \"title\" values.")
            }
        }
        guard let rawTitle = proposal.after ?? proposal.title else {
            return refuse("An editTitle proposal needs a new title.")
        }
        let newTitle = rawTitle.trimmingCharacters(in: .whitespaces)
        if let existingPrefix = titleProjectPrefix(target.title) {
            guard hasProjectPrefix(newTitle, project: existingPrefix) else {
                return refuse("Title must keep the [\(existingPrefix)] prefix followed by the card title.")
            }
        } else if newTitle.isEmpty {
            return refuse("A card title cannot be empty.")
        }
        guard sameName(parseTitle(newTitle).project, project) else {
            return refuse("Title must stay in project \(project).")
        }
        var checked = proposal
        checked.card = target.card
        checked.after = newTitle
        checked.title = nil
        let refreshed = proposal.before != nil && proposal.before != target.title
        checked.before = target.title
        return .success(CheckedProposal(proposal: checked, snapshot: snapshot, refreshed: refreshed))

    case .editText:
        let target: CardSnapshot
        let snapshot: CardSnapshot
        switch targetCard() {
        case .success(let pair): (target, snapshot) = pair
        case .failure(let refusal): return .failure(refusal)
        }
        guard let newText = proposal.after else {
            return refuse("An editText proposal needs new text in \"after\".")
        }
        // The rules block CherryAgent appended doesn't count, as in `toDoProblems`.
        if withoutProjectRulesBlock(newText).utf16.count > maxCardTextLength {
            return refuse("Card text takes at most 16,384 characters.")
        }
        if target.list == .toDo || target.list == .ready,
           let problem = toDoProblems(title: target.title, desc: newText, cardExists: cardExists) {
            return refuse(problem)
        }
        var checked = proposal
        checked.card = target.card
        checked.after = newText
        let refreshed = proposal.before != nil && proposal.before != target.desc
        checked.before = target.desc
        return .success(CheckedProposal(proposal: checked, snapshot: snapshot, refreshed: refreshed))

    case .comment:
        let target: CardSnapshot
        let snapshot: CardSnapshot
        switch targetCard() {
        case .success(let pair): (target, snapshot) = pair
        case .failure(let refusal): return .failure(refusal)
        }
        guard let rawComment = proposal.after else {
            return refuse("A comment proposal needs text in \"after\".")
        }
        let trimmed = rawComment.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return refuse("A comment cannot be empty.")
        }
        if trimmed.utf16.count > maxCardTextLength {
            return refuse("A comment takes at most 16,384 characters.")
        }
        var checked = proposal
        checked.card = target.card
        checked.after = trimmed
        return .success(CheckedProposal(proposal: checked, snapshot: snapshot, refreshed: false))

    case .move:
        let target: CardSnapshot
        let snapshot: CardSnapshot
        switch targetCard() {
        case .success(let pair): (target, snapshot) = pair
        case .failure(let refusal): return .failure(refusal)
        }
        if let list = proposal.list,
           let afterRaw = proposal.after?.trimmingCharacters(in: .whitespacesAndNewlines),
           !afterRaw.isEmpty,
           ListKind(listName: afterRaw) != list {
            return refuse("A move proposal has conflicting \"list\" (\"\(list.rawValue)\") and \"after\" (\"\(afterRaw)\") values.")
        }
        guard let destination = proposal.list ?? proposal.after.flatMap(ListKind.init(listName:)) else {
            return refuse("A move proposal needs a destination list.")
        }
        guard chatMovableLists.contains(target.list) else {
            return refuse("Card \(target.card) is in \(target.list.rawValue) and cannot be moved by chat; only cards in Backlog, To Do, Ready or Discarded may be moved.")
        }
        guard chatMovableLists.contains(destination) else {
            return refuse("Chat cannot move a card into \(destination.rawValue); allowed lists are Backlog, To Do, Ready and Discarded.")
        }
        guard destination != target.list else {
            return refuse("Card \(target.card) is already in \(target.list.rawValue).")
        }
        if destination == .toDo,
           let problem = toDoProblems(title: target.title, desc: target.desc, cardExists: cardExists) {
            return refuse(problem)
        }
        var checked = proposal
        checked.card = target.card
        checked.list = destination
        checked.after = destination.rawValue
        let refreshed = proposal.before != nil && proposal.before != target.list.rawValue
        checked.before = target.list.rawValue
        return .success(CheckedProposal(proposal: checked, snapshot: snapshot, refreshed: refreshed))

    case .create:
        guard let destination = proposal.list else {
            return refuse("A create proposal needs a destination list (To Do or Backlog).")
        }
        guard destination == .toDo || destination == .backlog else {
            return refuse("Chat can create cards in To Do or Backlog only, not \(destination.rawValue).")
        }
        let desc = proposal.after ?? ""
        var titleError: String?
        let newTitle: String
        if let rawTitle = proposal.title {
            if rawTitle.contains(where: \.isNewline) {
                titleError = "A card title must be a single line."
                newTitle = rawTitle
            } else {
                let trimmed = rawTitle.trimmingCharacters(in: .whitespaces)
                if !hasProjectPrefix(trimmed, project: project) {
                    titleError = "A new card title must start with [\(project)] followed by what the card does."
                }
                newTitle = trimmed
            }
        } else {
            titleError = "A new card needs a title."
            newTitle = ""
        }
        let metadataError = chatCreateProblems(
            destination: destination,
            desc: desc,
            cardExists: cardExists,
            canonicalID: canonicalID,
            createContext: createContext
        )
        if let titleError {
            if let metadataError {
                return refuse("\(titleError) \(metadataError)")
            }
            return refuse(titleError)
        }
        if desc.utf16.count > maxCardTextLength {
            return refuse("Card text takes at most 16,384 characters.")
        }
        if let metadataError {
            return refuse(metadataError)
        }
        var checked = proposal
        checked.card = nil
        checked.list = destination
        checked.title = newTitle
        checked.after = desc
        return .success(CheckedProposal(proposal: checked, snapshot: nil, refreshed: false))

    case .answerDecision:
        let target: CardSnapshot
        var snapshot: CardSnapshot
        switch targetCard() {
        case .success(let pair): (target, snapshot) = pair
        case .failure(let refusal): return .failure(refusal)
        }
        guard let decision = decisions.first(where: { matches($0, target: target) }) else {
            return refuse("Card \(target.card) has no open decision to answer.")
        }
        let window: AnswerWindow
        switch decision.answer {
        case .yes(let w): window = w
        case .no(let why): return refuse(why.isEmpty ? "This decision cannot be answered right now." : why)
        }
        guard let answerText = proposal.after else {
            return refuse("An answerDecision proposal needs an answer in \"after\".")
        }
        if let problem = answerProblem(answerText, window) {
            return refuse(problem)
        }
        let question = decision.question.isEmpty ? (decision.ask?.text ?? "") : decision.question
        guard !question.isEmpty else {
            return refuse("This decision has no recorded question.")
        }
        snapshot.openAskAt = CardSnapshot.openAskAt(for: decision)
        snapshot.openAsk = CardSnapshot.openAsk(for: decision)
        var checked = proposal
        checked.card = target.card
        let refreshed = proposal.before != nil && proposal.before != question
        checked.before = question
        return .success(CheckedProposal(proposal: checked, snapshot: snapshot, refreshed: refreshed))
    }
}

private func titleProjectPrefix(_ title: String) -> String? {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.firstMatch(of: /^\[([^\]\n]+)\]/).map { String($0.1).trimmingCharacters(in: .whitespaces) }
}

private func cardLookupMaps(
    cards: [CardSnapshot],
    decisions: [Decision]
) -> (knownCards: Set<String>, canonicalByAlias: [String: String]) {
    var knownCards: Set<String> = []
    var canonicalByAlias: [String: String] = [:]
    for c in cards {
        knownCards.insert(c.card)
        canonicalByAlias[c.card] = c.card
        if let link = c.shortLink, !link.isEmpty {
            knownCards.insert(link)
            canonicalByAlias[link] = c.card
        }
    }
    for d in decisions {
        if let task = d.card {
            knownCards.insert(task.id)
            if canonicalByAlias[task.id] == nil { canonicalByAlias[task.id] = task.id }
            if !task.shortLink.isEmpty {
                knownCards.insert(task.shortLink)
                if canonicalByAlias[task.shortLink] == nil { canonicalByAlias[task.shortLink] = task.id }
            }
        }
    }
    return (knownCards, canonicalByAlias)
}

/// True when a Backlog/To Do `create` proposal lacks valid or conversation-established `Repo:` or `Depends on:` metadata,
/// regardless of whether another field (such as the title) also failed validation.
func createLacksEstablishedMetadata(
    _ proposal: ChatProposal,
    cards: [CardSnapshot],
    decisions: [Decision] = [],
    createContext: ChatCreateContext
) -> Bool {
    guard proposal.kind == .create,
          let destination = proposal.list,
          destination == .backlog || destination == .toDo else {
        return false
    }
    let (knownCards, canonicalByAlias) = cardLookupMaps(cards: cards, decisions: decisions)
    let cardExists: (String) -> Bool = { knownCards.contains($0) }
    let canonicalID: (String) -> String = { canonicalByAlias[$0] ?? $0 }
    let desc = proposal.after ?? ""
    return !chatCreateMetadataIssues(
        desc: desc,
        cardExists: cardExists,
        canonicalID: canonicalID,
        createContext: createContext
    ).isEmpty
}

private enum ChatCreateRepoResult: Equatable {
    case valid(String)
    case invalid(String)
}

private enum ChatCreateDependenciesResult: Equatable {
    case none
    case cards([String])
    case invalid([String])
}

private func chatCreateRepo(in desc: String) -> ChatCreateRepoResult {
    let lines = desc.matches(of: /(?m)^Repo:([^\r\n]*)/)
    guard !lines.isEmpty else {
        return .invalid("a Repo: line in owner/repo format")
    }
    guard lines.count == 1 else {
        return .invalid("a single Repo: line in owner/repo format")
    }
    let trimmed = String(lines[0].output.1).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    guard let match = trimmed.wholeMatch(of: /([\w.-]+)\/([\w.-]+)(?:$|[ \t]*·.*)/) else {
        return .invalid("a Repo: line in owner/repo format")
    }
    let owner = String(match.output.1)
    let name = String(match.output.2)
    guard owner != ".", owner != "..", name != ".", name != ".." else {
        return .invalid("a Repo: line in owner/repo format")
    }
    return .valid("\(owner)/\(name)")
}

private func parseChatCreateDependencies(
    in desc: String,
    cardExists: (String) -> Bool
) -> ChatCreateDependenciesResult {
    let lines = desc.matches(of: /(?m)^Depends on:([^\r\n]*)/)
    guard !lines.isEmpty else {
        return .invalid(["a Depends on: line (naming real cards such as D1 CF-12, or Depends on: none)"])
    }
    guard lines.count == 1 else {
        return .invalid(["a single Depends on: line"])
    }
    let raw = String(lines[0].output.1).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    guard !raw.isEmpty else {
        return .invalid(["a Depends on: line naming real cards (such as D1 CF-12) or Depends on: none"])
    }
    if raw.wholeMatch(of: /none/.ignoresCase()) != nil {
        return .none
    }

    let segments = raw.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == ";" })
    var ids: [String] = []
    var problems: [String] = []
    let entryRegex = /^([A-Z]\d+[a-z]?)[ \t]+(CF-\d+|[A-Za-z0-9]{8})(?:[ \t]+(?i:merged|done))?(?:[ \t]+|$)/

    for segment in segments {
        let trimmed = segment.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !trimmed.isEmpty else {
            problems.append("a Depends on: line naming every dependency as D<n> CF-<id> or Depends on: none alone (invalid entry: empty entry)")
            continue
        }
        var remaining = trimmed[...]
        while !remaining.isEmpty {
            guard let match = remaining.prefixMatch(of: entryRegex) else {
                problems.append("a Depends on: line naming every dependency as D<n> CF-<id> or Depends on: none alone (invalid entry: \(remaining))")
                break
            }
            let cardID = String(match.output.2)
            if !cardExists(cardID) {
                problems.append("a Depends on: line naming real cards (\(cardID) is not one)")
            } else {
                ids.append(cardID)
            }
            remaining = remaining[match.range.upperBound...]
        }
    }
    guard problems.isEmpty else { return .invalid(problems) }
    guard !ids.isEmpty else {
        return .invalid(["a Depends on: line naming real cards (such as D1 CF-12) or Depends on: none"])
    }
    return .cards(ids)
}

private func chatCreateMetadataIssues(
    desc: String,
    cardExists: (String) -> Bool,
    canonicalID: (String) -> String,
    createContext: ChatCreateContext?
) -> [String] {
    var missing: [String] = []

    switch chatCreateRepo(in: desc) {
    case .valid(let repo):
        if let ctx = createContext, !ctx.establishedRepos.contains(repo.lowercased()) {
            missing.append("a Repo: line naming a repository established in the conversation (\(repo) was not informed or confirmed)")
        }
    case .invalid(let problem):
        missing.append(problem)
    }

    let establishedCanonical: Set<String> = createContext.map { Set($0.establishedDependencies.map(canonicalID)) } ?? []

    switch parseChatCreateDependencies(in: desc, cardExists: cardExists) {
    case .none:
        if let ctx = createContext {
            if !establishedCanonical.isEmpty {
                let expected = establishedCanonical.sorted().joined(separator: ", ")
                missing.append("a Depends on: line naming the dependencies established in the conversation (missing: \(expected))")
            } else if !ctx.confirmedNoDependencies {
                missing.append("a Depends on: line confirmed in the conversation (do not assume Depends on: none until the user confirms there are no dependencies)")
            }
        }
    case .cards(let ids):
        if createContext != nil {
            let proposedCanonical = Set(ids.map(canonicalID))
            let extra = proposedCanonical.subtracting(establishedCanonical).sorted()
            if !extra.isEmpty {
                let list = extra.joined(separator: ", ")
                missing.append("a Depends on: line naming dependencies established in the conversation (\(list) was not informed or confirmed)")
            }
            let omitted = establishedCanonical.subtracting(proposedCanonical).sorted()
            if !omitted.isEmpty {
                let list = omitted.joined(separator: ", ")
                missing.append("a Depends on: line including every dependency informed in the conversation (missing: \(list))")
            }
        }
    case .invalid(let problems):
        missing.append(contentsOf: problems)
    }

    return missing
}

private func chatCreateProblems(
    destination: ListKind,
    desc: String,
    cardExists: (String) -> Bool,
    canonicalID: (String) -> String,
    createContext: ChatCreateContext?
) -> String? {
    var missing = chatCreateMetadataIssues(
        desc: desc,
        cardExists: cardExists,
        canonicalID: canonicalID,
        createContext: createContext
    )

    if destination == .toDo, desc.firstMatch(of: /(?m)^## Acceptance criteria\s*$/) == nil {
        missing.append("an ## Acceptance criteria section")
    }

    if destination == .toDo, desc.utf16.count > 8_000 {
        missing.append("a description of at most 8,000 characters")
    }

    guard !missing.isEmpty else { return nil }
    let target = destination == .toDo ? "A task in To Do" : "A new card in Backlog"
    return "\(target) needs " + missing.joined(separator: "; ") + "."
}

private func foldForGrounding(_ text: String) -> String {
    text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
}

private func extractExplicitRepos(in text: String, knownRepos: Set<String> = []) -> [String] {
    var found: [String] = []
    for match in text.matches(of: /https?:\/\/(?:www\.)?github\.com\/([\w.-]+)\/([\w.-]+)/.ignoresCase()) {
        let owner = String(match.output.1)
        var name = String(match.output.2)
        if name.lowercased().hasSuffix(".git") {
            name = String(name.dropLast(4))
        }
        guard isValidRepoSlug(owner: owner, name: name, requireLetterInEither: false) else { continue }
        found.append("\(owner)/\(name)".lowercased())
    }

    for match in text.matches(of: /(?m)^Repo:[ \t]*([\w.-]+)\/([\w.-]+)/.ignoresCase()) {
        let owner = String(match.output.1)
        let name = String(match.output.2)
        guard isValidRepoSlug(owner: owner, name: name, requireLetterInEither: false) else { continue }
        let full = "\(owner)/\(name)".lowercased()
        if full != "owner/repo" { found.append(full) }
    }

    let withoutURLs = text.replacing(/https?:\/\/\S+/.ignoresCase(), with: " ")
    for match in withoutURLs.matches(of: /([\w.-]+)\/([\w.-]+)/) {
        if match.range.lowerBound > withoutURLs.startIndex {
            let before = withoutURLs[withoutURLs.index(before: match.range.lowerBound)]
            if before == "/" || before.isLetter || before.isNumber || before == "_" || before == "." {
                continue
            }
        }
        if match.range.upperBound < withoutURLs.endIndex {
            let after = withoutURLs[match.range.upperBound]
            if after == "/" || after.isLetter || after.isNumber || after == "_" {
                continue
            }
        }
        let owner = String(match.output.1)
        var name = String(match.output.2)
        while let last = name.last, last == "." {
            name.removeLast()
        }
        let candidate = "\(owner)/\(name)".lowercased()
        if candidate == "owner/repo" { continue }
        let allowPureNumeric = knownRepos.contains(candidate)
        guard isValidRepoSlug(owner: owner, name: name, requireLetterInEither: !allowPureNumeric) else { continue }
        found.append(candidate)
    }
    return found
}

private func isValidRepoSlug(owner: String, name: String, requireLetterInEither: Bool = true) -> Bool {
    guard !owner.isEmpty, !name.isEmpty,
          owner != ".", owner != "..",
          name != ".", name != "..",
          owner.contains(where: { $0.isLetter || $0.isNumber }),
          name.contains(where: { $0.isLetter || $0.isNumber }) else {
        return false
    }
    if requireLetterInEither {
        return owner.contains(where: \.isLetter) || name.contains(where: \.isLetter)
    }
    return true
}

private func containsToken(_ token: String, in text: String) -> Bool {
    guard !token.isEmpty else { return false }
    var searchStart = text.startIndex
    while let range = text.range(of: token, range: searchStart..<text.endIndex) {
        let leftOK = range.lowerBound == text.startIndex || !isRepoTokenChar(text[text.index(before: range.lowerBound)])
        let rightOK = range.upperBound == text.endIndex || !isRepoTokenChar(text[range.upperBound])
        if leftOK && rightOK { return true }
        searchStart = range.upperBound
    }
    return false
}

private func isRepoTokenChar(_ c: Character) -> Bool {
    c.isLetter || c.isNumber || c == "_" || c == "-" || c == "/"
}

private func hasAskCue(_ folded: String) -> Bool {
    folded.firstMatch(of: /\b(?:qual|quais|informe|confirme|diga|preciso|falta|faltam|which|what|provide|confirm|tell|missing|need|ask)\b/) != nil
}

private func hasRepoCue(_ folded: String) -> Bool {
    folded.firstMatch(of: /\b(?:repo|repos|repositorio|repositorios|repository|repositories)\b/) != nil
}

private func hasDependencyCue(_ folded: String) -> Bool {
    folded.firstMatch(of: /\b(?:depend\w*|bloque\w*|block\w*|espera\w*|wait\w*|depois|apos|after|antes|before|prerequisit\w*|prereq\w*|d\d+[a-z]?)\b/) != nil
}

private func hasCreateCardIntent(_ folded: String) -> Bool {
    folded.firstMatch(of: /\b(?:cria\w*|criar|create|creating|adiciona\w*|add|abre|abrir|open|faz\w*|make)\s+(?:um\s+|uma\s+|outro\s+|outra\s+|mais\s+um\s+|novo\s+|nova\s+|segundo\s+|terceiro\s+|a\s+|an\s+|another\s+|new\s+|second\s+|one\s+more\s+)?(?:novo\s+|nova\s+|outro\s+|segundo\s+|new\s+|another\s+|second\s+)?(?:backlog\s+|to\s+do\s+)?(?:card|cartao|tarefa|task)\b/) != nil
}

private func startsExplicitAnotherCardRequest(_ folded: String) -> Bool {
    folded.firstMatch(of: /\b(?:outro|outra|segundo|segunda|terceiro|mais\s+um|mais\s+uma|another|second|third|one\s+more)\s+(?:novo\s+|nova\s+|new\s+|backlog\s+|to\s+do\s+)?(?:card|cartao|tarefa|task)\b/) != nil
}

private func referencesSameRepo(_ folded: String) -> Bool {
    folded.firstMatch(of: /\b(?:mesmo\s+repo\w*|same\s+repo\w*|repo\w*\s+d(?:esse|este)\s+card|this\s+card'?s\s+repo\w*|nesse\s+repo\w*|neste\s+repo\w*|this\s+repo\w*)\b/) != nil
}

private func referencesScreenCard(_ folded: String) -> Bool {
    folded.firstMatch(of: /\b(?:desse|deste|selecionado|atual|this|selected|current)\b/) != nil
}

private func splitIntoDependencyClauses(_ text: String) -> [String] {
    var clauses: [String] = []
    let sentences = text.split(whereSeparator: { $0 == "." || $0 == "!" || $0 == "?" || $0 == ";" || $0.isNewline })
    let splitter = /(?:,[ \t]+(?=(?:n[aã]o|not|sem|without|don'?t|doesn'?t|do\s+not|does\s+not|never|nunca|mas|por[eé]m|but|however|exceto|except|menos|tirando)\b)|\b(?:and|e)[ \t]+(?=(?:move|mover|mova|edit|editar|edite|comment|comentar|comente|answer|responder|responda|discard|descartar|descarte)\b)|\b(?:mas|por[eé]m|but|however|exceto|except|menos|tirando)\b)/.ignoresCase()

    for sentence in sentences {
        let s = String(sentence)
        var cursor = s.startIndex
        for match in s.matches(of: splitter) {
            let chunk = String(s[cursor..<match.range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { clauses.append(chunk) }
            // Keep contrast words like "exceto"/"except"/"não" at the start of the next clause when needed.
            let token = foldForGrounding(String(s[match.range])).trimmingCharacters(in: .whitespacesAndNewlines)
            if token == "exceto" || token == "except" || token == "menos" || token == "tirando" {
                cursor = match.range.lowerBound
            } else {
                cursor = match.range.upperBound
            }
        }
        let tail = String(s[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { clauses.append(tail) }
    }
    return clauses
}

private func isNegatedDependencyClause(_ folded: String, hasCards: Bool) -> Bool {
    let patterns: [Regex<Substring>] = [
        /\bnao\s+(?:depend\w*|precis\w*|bloque\w*|esper\w*|aguard\w*)\b/,
        /\bsem\s+(?:depender|dependencia\w*)\b/,
        /\b(?:doesn'?t|does\s+not|don'?t|do\s+not|should\s+not|shouldn'?t|must\s+not|mustn'?t|not|never|nunca)\s+(?:depend\w*|wait\w*|block\w*)\b/,
        /\bnao\s+(?:e|eh|sera|vai\s+ser|inclui\w*|coloc\w*|adicion\w*)\s+(?:uma\s+)?dependencia\b/,
        /\bindependente?\s+(?:do|da|de|of|from)\b/,
        /\b(?:exceto|except|menos|tirando|exclu\w*|remov\w*|retir\w*|drop)\b/,
    ]
    if patterns.contains(where: { folded.firstMatch(of: $0) != nil }) {
        return true
    }
    if hasCards {
        let directCardNegation: [Regex<Substring>] = [
            /^(?:nao|not|sem|without|nem)\b/,
            /\b(?:nao|not|sem|without)\s+(?:o|a|os|as|do|da|dos|das|de|on|the|card)?\s*(?:cf-\d+|[a-z0-9]{8})\b/,
        ]
        if directCardNegation.contains(where: { folded.firstMatch(of: $0) != nil }) {
            return true
        }
    }
    return false
}

private func isDeferredDependencyText(_ folded: String) -> Bool {
    let patterns: [Regex<Substring>] = [
        /\bainda\s+(?:vou|irei|preciso|vamos|nao\s+sei|nao\s+defini|nao\s+tenho)\b/,
        /\b(?:vou|irei|depois)\s+(?:informar|dizer|passar|definir|confirmar|ver)\b/,
        /\b(?:informo|passo|confirmo|defino)\s+(?:depois|mais\s+tarde|ja)\b/,
        /\b(?:a\s+definir|a\s+confirmar|tbd|to\s+be\s+determined|to\s+be\s+confirmed)\b/,
        /\b(?:will|i'?ll|going\s+to)\s+(?:inform|share|provide|tell|confirm|decide|add)\b/,
        /\b(?:still\s+deciding|not\s+sure\s+yet|haven'?t\s+decided)\b/,
    ]
    return patterns.contains { folded.firstMatch(of: $0) != nil }
}

private func extractCardRefs(in text: String, knownShortLinks: Set<String>) -> [String] {
    var refs: [String] = []
    for match in text.matches(of: /\b(CF-\d+)\b/.ignoresCase()) {
        refs.append(String(match.output.1).uppercased())
    }
    for link in knownShortLinks where containsExactWord(link, in: text) {
        refs.append(link)
    }
    return refs
}

private func containsExactWord(_ word: String, in text: String) -> Bool {
    guard !word.isEmpty else { return false }
    var searchStart = text.startIndex
    while let range = text.range(of: word, range: searchStart..<text.endIndex) {
        let leftOK = range.lowerBound == text.startIndex || !isWordChar(text[text.index(before: range.lowerBound)])
        let rightOK = range.upperBound == text.endIndex || !isWordChar(text[range.upperBound])
        if leftOK && rightOK { return true }
        searchStart = range.upperBound
    }
    return false
}

private func isWordChar(_ c: Character) -> Bool {
    c.isLetter || c.isNumber || c == "_"
}

private func isAffirmativeReply(_ folded: String) -> Bool {
    let trimmed = folded.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?;:")))
    guard !trimmed.isEmpty else { return false }
    if trimmed.firstMatch(of: /\b(?:nao|no|not|mas|but)\b/) != nil { return false }
    return trimmed.wholeMatch(of: /(?:sim|yes|yeah|yep|ok|okay|pode|pode sim|pode ser|confirmo|confirmado|correto|isso|isso mesmo|exato|certo|beleza|fechado|perfeito|claro|sure|confirmed|correct|agreed|go ahead|yes please)(?:[\s.,!?;:]+.*)?/) != nil
}

private func isStandaloneNegative(_ folded: String) -> Bool {
    let trimmed = folded.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?;:")))
    return trimmed.wholeMatch(of: /(?:nao|nao tem|nao ha|nao existe|nao existem|nao depende|nenhum|nenhuma|nada|sem|zero|0|no|none|nothing|nope|nah|no dependencies|not any)/) != nil
}

private func isResidualNegativeReply(_ text: String, matchedRepoTokens: [String]) -> Bool {
    var working = foldForGrounding(text)
    working = working.replacing(/https?:\/\/\S+/, with: " ")
    for token in matchedRepoTokens {
        working = working.replacingOccurrences(of: foldForGrounding(token), with: " ")
    }
    working = working.replacing(/\b(?:repo|repositorio|repository|dependencias?|dependencies|e|and)\b/, with: " ")
    let cleaned = working
        .replacing(/[^a-z0-9\s]+/, with: " ")
        .split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
    return isStandaloneNegative(cleaned)
}

private func isShortCardListReply(_ text: String, cards: [String], matchedRepoTokens: [String]) -> Bool {
    var working = foldForGrounding(text)
    working = working.replacing(/https?:\/\/\S+/, with: " ")
    for token in matchedRepoTokens {
        working = working.replacingOccurrences(of: foldForGrounding(token), with: " ")
    }
    for card in cards {
        working = working.replacingOccurrences(of: foldForGrounding(card), with: " ")
    }
    working = working.replacing(/\b(?:repo|repositorio|repository|card|cards|e|and|o|a|os|as|do|da|dos|das|no|na|em|in|on|the|so|apenas|only)\b/, with: " ")
    let cleaned = working
        .replacing(/[^a-z0-9\s]+/, with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty
}

private func introducesDependencyList(_ folded: String) -> Bool {
    let trimmed = folded.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.firstMatch(of: /(?:depends?\s+on|dependencies|dependencias?|depende\s+de)[ \t]*:?$/) != nil
}

private func explicitlyConfirmsNoDependenciesGlobally(_ folded: String) -> Bool {
    let patterns: [Regex<Substring>] = [
        /\bdepends?\s+on\s*[:=]?\s*(?:none|nothing|no\s+cards?|nenhum\w*|nada)\b/,
        /\b(?:dependencies|dependencias?)\s*[:=]\s*(?:none|no|nothing|nenhum\w*|nao|nada|zero|0)\b/,
        /\b(?:no|without|zero|0)\s+(?:card\s+|other\s+|existing\s+)?dependenc(?:y|ies)\b/,
        /\bno\s+blockers?\b/,
        /\b(?:sem|nenhum\w*|zero|0)\s+(?:nenhum\w*\s+)?(?:outr\w*\s+)?dependencias?\b/,
        /\bnao\s+(?:tem|possui|ha|existe|existem)\s+(?:nenhum\w*\s+)?dependencias?\b/,
        /\bindependente?\s+(?:de|of)\s+(?:outros?\s+|other\s+)?cards?\b/,
        /\bdependencias?\s+(?:nenhuma|nenhum|nao|zero|0|none)\b/,
    ]
    return patterns.contains { folded.firstMatch(of: $0) != nil }
}

private func explicitlyConfirmsNoDependencies(_ folded: String) -> Bool {
    let patterns: [Regex<Substring>] = [
        /\bdepends?\s+on\s*[:=]?\s*(?:none|nothing|no\s+cards?|nenhum\w*|nada)\b/,
        /\b(?:dependencies|dependencias?)\s*[:=]\s*(?:none|no|nothing|nenhum\w*|nao|nada|zero|0)\b/,
        /\b(?:no|without|zero|0)\s+(?:card\s+|other\s+|existing\s+)?dependenc(?:y|ies)\b/,
        /\b(?:doesn'?t|does\s+not|don'?t|do\s+not)\s+depend(?:\s+on\s+(?:anything|nothing|any\s+card|other\s+cards?|none))?(?:[\s.,!?;:]*$)/,
        /\bnot\s+dependent(?:\s+on\s+(?:anything|any\s+card|other\s+cards?))?(?:[\s.,!?;:]*$)/,
        /\bno\s+blockers?\b/,
        /\b(?:sem|nenhum\w*|zero|0)\s+(?:nenhum\w*\s+)?(?:outr\w*\s+)?dependencias?\b/,
        /\bnao\s+(?:tem|possui|ha|existe|existem)\s+(?:nenhum\w*\s+)?dependencias?\b/,
        /\bnao\s+depende(?:\s+de\s+(?:nada|nenhum\w*(?:\s+card)?|outros?\s+cards?))?(?:[\s.,!?;:]*$)/,
        /\bsem\s+depender(?:\s+de\s+(?:nada|nenhum\w*(?:\s+card)?|outros?\s+cards?))?(?:[\s.,!?;:]*$)/,
        /\bindependente?\s+(?:de|of)\s+(?:outros?\s+|other\s+)?cards?\b/,
        /\bdependencias?\s+(?:nenhuma|nenhum|nao|zero|0|none)\b/,
    ]
    return patterns.contains { folded.firstMatch(of: $0) != nil }
}

private func assistantProposedNoDependencies(_ folded: String) -> Bool {
    let hasOpenQuestion = folded.firstMatch(of: /\b(?:quais|qual\s+card|which\s+card|which\s+depend|what\s+depend|de\s+qual|de\s+quais)\b/) != nil
    if hasOpenQuestion { return false }
    let proposalPatterns: [Regex<Substring>] = [
        /\bdepends?\s+on\s*:\s*none\b/,
        /\bsem\s+dependencias?\b/,
        /\bnao\s+(?:ha|tem|possui|existe|existem)\s+dependencias?\b/,
        /\bno\s+dependencies\b/,
        /\bwithout\s+dependencies\b/,
        /\bnao\s+depende\b/,
    ]
    return proposalPatterns.contains { folded.firstMatch(of: $0) != nil }
}

private func hasProjectPrefix(_ title: String, project: String) -> Bool {
    guard let match = title.wholeMatch(of: /\[([^\]\n]+)\][ \t]+\S.*/) else { return false }
    return sameName(String(match.1), project)
}

// MARK: - Staleness

/// Why a saved card snapshot no longer matches the board, or nil when nothing changed.
public func staleness(_ saved: CardSnapshot, current: CardSnapshot?) -> String? {
    guard let current else {
        return "Card \(saved.card) is no longer on the board."
    }
    guard current.card == saved.card else {
        return "Card \(saved.card) does not match \(current.card)."
    }
    var changes: [String] = []
    if current.title != saved.title {
        changes.append("its title changed")
    }
    if current.desc != saved.desc {
        changes.append("its text changed")
    }
    if current.list != saved.list {
        changes.append("it moved from \(saved.list.rawValue) to \(current.list.rawValue)")
    }
    let savedHasAsk = saved.openAskAt != nil || saved.openAsk != nil
    let currentHasAsk = current.openAskAt != nil || current.openAsk != nil
    if current.openAskAt != saved.openAskAt || current.openAsk != saved.openAsk {
        switch (savedHasAsk, currentHasAsk) {
        case (true, false): changes.append("its open question was cleared")
        case (false, true): changes.append("it now has a new open question")
        default: changes.append("its open question changed")
        }
    }
    guard !changes.isEmpty else { return nil }
    return "Card \(saved.card) changed since this proposal was made: \(changes.joined(separator: "; "))."
}

/// Why a checked proposal has gone stale against the current card, or nil.
/// A `create` proposal has no target card, so it does not go stale on its own.
public func staleness(_ checked: CheckedProposal, current: CardSnapshot?) -> String? {
    guard let saved = checked.snapshot else { return nil }
    return staleness(saved, current: current)
}

// MARK: - Fix request

/// One message naming both shape problems and each refused proposal with its reason,
/// so the chat agent can send corrected proposals once.
public func chatFixRequest(problems: [String], refusals: [ChatRefusal]) -> String {
    var sections: [String] = []
    if !problems.isEmpty {
        let lines = problems.map { "- " + singleLine($0) }.joined(separator: "\n")
        sections.append("Shape problems:\n\(lines)")
    }
    if !refusals.isEmpty {
        let lines = refusals.map { r -> String in
            let target = r.card.map { " on \($0)" } ?? ""
            return "- proposal \(r.proposalID) (\(r.kind.rawValue)\(target)): \(singleLine(r.reason))"
        }.joined(separator: "\n")
        sections.append("Refused proposals:\n\(lines)")
    }
    let details = sections.isEmpty ? "" : "\n\n" + sections.joined(separator: "\n\n")
    let missingCreateMetadata = refusals.contains { r in
        r.kind == .create && (r.reason.contains("Repo:") || r.reason.contains("Depends on:"))
    }
    let missingInfoNote = missingCreateMetadata
        ? "\nIf the repository or dependencies were not provided or confirmed by the user, do not guess or assume `Depends on: none`: drop the create proposal and ask the user for the missing information instead."
        : ""
    return """
    \(fixMarker)
    You only propose changes, so change nothing yourself.
    Your last reply had problems that need fixing:\(details)\(missingInfoNote)

    Send the same reply again with these fixed, as one JSON object between a line `\(chatReplyStart)` and a line `\(chatReplyEnd)`, in the same shape as before. Keep everything else as it was.
    """
}

private func singleLine(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).joined(separator: " ")
}
