import Foundation

// Chat card-change proposals: parsing the agent's structured reply, checking every field against the board,
// recording a snapshot of each target card, detecting staleness, and formatting one fix request.

public let chatReplyStart = "=== CHAT REPLY ==="
public let chatReplyEnd = "=== END ==="

/// The card changes the chat agent may propose. Nothing is written until the user presses Apply.
public enum ChatChangeKind: String, Codable, CaseIterable, Equatable, Sendable {
    case editTitle
    case editText
    case comment
    case move
    case create
    case answerDecision
    case changeModel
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
    public var model: String?
    public var list: ListKind?
    public var title: String?
    public var why: String

    public init(
        id: String,
        kind: ChatChangeKind,
        card: String? = nil,
        before: String? = nil,
        after: String? = nil,
        model: String? = nil,
        list: ListKind? = nil,
        title: String? = nil,
        why: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.card = card
        self.before = before
        self.after = after
        self.model = model
        self.list = list
        self.title = title
        self.why = why
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, card, before, after, model, list, title, why
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(ChatChangeKind.self, forKey: .kind)
        card = try c.decodeIfPresent(String.self, forKey: .card)
        before = try c.decodeIfPresent(String.self, forKey: .before)
        after = try c.decodeIfPresent(String.self, forKey: .after)
        model = try c.decodeIfPresent(String.self, forKey: .model)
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
        try c.encodeIfPresent(model, forKey: .model)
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
    public var builderModel: ChatBuilderModel?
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
        openAsk: TrelloComment? = nil,
        builderModel: ChatBuilderModel? = nil
    ) {
        self.card = card
        self.shortLink = (shortLink?.isEmpty == false && shortLink != card) ? shortLink : nil
        self.title = title
        self.desc = desc
        self.list = list
        self.openAskAt = openAskAt
        self.openAsk = openAsk
        self.builderModel = builderModel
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
        case card, shortLink, title, desc, list, openAskAt, openAsk, builderModel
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
        builderModel = try c.decodeIfPresent(ChatBuilderModel.self, forKey: .builderModel)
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
        try c.encodeIfPresent(builderModel, forKey: .builderModel)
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

/// True when `parseChatReply` reported a shape error while parsing `proposals`, so an empty
/// `proposals` list may reflect a dropped malformed proposal rather than an intentional withdrawal.
func replyHasProposalShapeProblem(_ reply: ChatReply) -> Bool {
    reply.problems.contains { problem in
        problem.hasPrefix("\"proposals\"") || problem.hasPrefix("proposal ")
    }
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
    let allowedKeys: Set<String> = ["id", "kind", "card", "before", "after", "model", "list", "title", "why"]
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
        let model = optionalString("model")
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
            model: model,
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
public func validate(
    _ proposal: ChatProposal,
    project: String,
    cards: [CardSnapshot],
    decisions: [Decision] = [],
    modelChoices: Set<String> = []
) -> Result<CheckedProposal, ChatRefusal> {
    func refuse(_ reason: String) -> Result<CheckedProposal, ChatRefusal> {
        .failure(ChatRefusal(proposalID: proposal.id, kind: proposal.kind, card: proposal.card, reason: reason))
    }

    let knownCards = knownCardIDs(cards: cards, decisions: decisions)
    let cardExists: (String) -> Bool = { knownCards.contains($0) }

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
        guard let proposed = proposal.after else {
            return refuse("An editText proposal needs new text in \"after\".")
        }
        let newText = keepingProjectRulesBlock(proposed, from: target.desc)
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
        guard chatMovableLists.contains(destination) || (target.list == .ready && destination == .building) else {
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
        let desc = proposal.after ?? ""
        guard let destination = proposal.list else {
            let metadataIssues = chatCreateMetadataIssues(desc: desc, cardExists: cardExists)
            if metadataIssues.isEmpty {
                return refuse("A create proposal needs a destination list (To Do or Backlog).")
            }
            return refuse(
                "A create proposal needs a destination list (To Do or Backlog). A new card also needs "
                    + metadataIssues.joined(separator: "; ")
                    + "."
            )
        }
        guard destination == .toDo || destination == .backlog else {
            return refuse("Chat can create cards in To Do or Backlog only, not \(destination.rawValue).")
        }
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
            cardExists: cardExists
        )
        if let titleError {
            if let metadataError {
                return refuse("\(titleError) \(metadataError)")
            }
            return refuse(titleError)
        }
        if desc.utf16.count > maxCardTextLength {
            if let metadataError {
                return refuse("Card text takes at most 16,384 characters. \(metadataError)")
            }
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

    case .changeModel:
        switch targetCard() {
        case .failure(let refusal): return .failure(refusal)
        case .success(let (target, snapshot)):
            guard let current = target.builderModel else {
                return refuse(coreText("This card has no builder model available to change.", table: "Shell"))
            }
            guard proposal.before == current.selection else {
                return refuse(coreText("The builder model changed since the card was read.", table: "Shell"))
            }
            guard let model = proposal.model, modelChoices.contains(model) else {
                return refuse(coreText("Choose a builder model from Settings.", table: "Shell"))
            }
            guard model != current.selection else {
                return refuse(coreText("The builder already uses that model.", table: "Shell"))
            }
            guard !proposal.why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return refuse(coreText("Give a reason to change the builder model.", table: "Shell"))
            }
            var checked = proposal
            checked.card = target.card
            return .success(CheckedProposal(proposal: checked, snapshot: snapshot))
        }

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

private func knownCardIDs(
    cards: [CardSnapshot],
    decisions: [Decision]
) -> Set<String> {
    var knownCards: Set<String> = []
    for c in cards {
        knownCards.insert(c.card)
        if let link = c.shortLink, !link.isEmpty {
            knownCards.insert(link)
        }
    }
    for d in decisions {
        if let task = d.card {
            knownCards.insert(task.id)
            if !task.shortLink.isEmpty {
                knownCards.insert(task.shortLink)
            }
        }
    }
    return knownCards
}

/// True when a `create` proposal targeting Backlog, To Do, or an omitted list lacks valid `Repo:` or `Depends on:`
/// metadata, regardless of whether another field (such as `title` or `list`) also failed validation.
func createLacksRequiredMetadata(
    _ proposal: ChatProposal,
    cards: [CardSnapshot],
    decisions: [Decision] = []
) -> Bool {
    guard proposal.kind == .create,
          proposal.list == nil || proposal.list == .backlog || proposal.list == .toDo else {
        return false
    }
    let knownCards = knownCardIDs(cards: cards, decisions: decisions)
    let desc = proposal.after ?? ""
    return !chatCreateMetadataIssues(desc: desc, cardExists: { knownCards.contains($0) }).isEmpty
}

/// The repository and dependencies identified on a `create` proposal for review before Apply.
public struct ChatCreateMetadata: Equatable, Sendable {
    public enum Dependencies: Equatable, Sendable {
        case none
        case cards([String])
        case missing
    }

    public var repo: String?
    public var dependencies: Dependencies

    public init(repo: String?, dependencies: Dependencies) {
        self.repo = repo
        self.dependencies = dependencies
    }
}

/// Extracts the identified repository and dependencies from a `create` proposal so the UI can surface them
/// clearly before Apply. Returns nil for non-create proposals or when neither field is validly identified.
public func chatCreateMetadata(for proposal: ChatProposal) -> ChatCreateMetadata? {
    guard proposal.kind == .create else { return nil }
    return chatCreateMetadata(from: proposal.after ?? "")
}

/// Extracts the identified repository and dependencies from a `create` card description.
/// Returns nil when neither `Repo:` nor `Depends on:` is validly identified.
public func chatCreateMetadata(from desc: String) -> ChatCreateMetadata? {
    let repo: String?
    if case .valid(let slug) = chatCreateRepo(in: desc) {
        repo = slug
    } else {
        repo = nil
    }

    let dependencies: ChatCreateMetadata.Dependencies
    switch parseChatCreateDependencies(in: desc, cardExists: { _ in true }) {
    case .none:
        dependencies = .none
    case .cards:
        dependencies = .cards(cardDependencies(desc))
    case .invalid:
        dependencies = .missing
    }

    guard repo != nil || dependencies != .missing else { return nil }
    return ChatCreateMetadata(repo: repo, dependencies: dependencies)
}

private enum ChatCreateRepoResult: Equatable {
    case valid(String)
    case invalid(String)
}

private enum ChatCreateDependenciesResult: Equatable {
    case none
    case cards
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
    guard owner != ".", owner != "..", name != ".", name != "..",
          owner.contains(where: { $0.isLetter || $0.isNumber }),
          name.contains(where: { $0.isLetter || $0.isNumber }),
          "\(owner)/\(name)".lowercased() != "owner/repo" else {
        return .invalid("a Repo: line in owner/repo format")
    }
    return .valid("\(owner)/\(name)")
}

private func parseChatCreateDependencies(
    in desc: String,
    cardExists: (String) -> Bool
) -> ChatCreateDependenciesResult {
    let header = cardMetadataHeader(withoutProjectRulesBlock(desc))
    let lines = header.matches(of: /(?m)^Depends on:([^\r\n]*)/)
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
            }
            remaining = remaining[match.range.upperBound...]
        }
    }
    guard problems.isEmpty else { return .invalid(problems) }
    return .cards
}

private func chatCreateMetadataIssues(
    desc: String,
    cardExists: (String) -> Bool
) -> [String] {
    var missing: [String] = []

    if case .invalid(let problem) = chatCreateRepo(in: desc) {
        missing.append(problem)
    }

    if case .invalid(let problems) = parseChatCreateDependencies(in: desc, cardExists: cardExists) {
        missing.append(contentsOf: problems)
    }

    return missing
}

private func chatCreateProblems(
    destination: ListKind,
    desc: String,
    cardExists: (String) -> Bool
) -> String? {
    var missing = chatCreateMetadataIssues(desc: desc, cardExists: cardExists)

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
    if checked.proposal.kind == .changeModel, saved.builderModel != current?.builderModel {
        return coreText("The builder model changed since the card was read.", table: "Shell")
    }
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
        ? "\nUse the conversation and project context (project repositories, active cards, vault, and code) to fill in `Repo:` and `Depends on:` only when you can identify them with confidence. If either is still insufficient or ambiguous, do not guess: drop the create proposal and ask the user for clarification instead."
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
