import Foundation

public enum DecisionKind: Equatable, Sendable { case merge, retryStart, retryAgent, checkAgain, access, reviewFailed, question, other }

public struct DecisionOption: Equatable, Sendable {
    /// `copyAndOpen` is a reply with exactly this text. It got its name when the app could not send yet, and locked tests use it.
    /// `openCredentials` opens the credentials sheet of a project (CF-308): a card waits in To Do for a name it has not saved.
    /// `openChat` opens the project's Chat with `draft` in the composer and sends nothing (CF-643): only the Chat's Apply
    /// makes or splits cards.
    public enum Action: Equatable, Sendable {
        case copyAndOpen(String), openPR(URL), openCard, openCredentials(project: String), openChat(project: String, draft: String)
    }
    /// What the screen shows, in the app's language.
    public var label: String
    public var detail: String
    public var action: Action
    /// The label in English. The helper's brief names choices by it, so a brief written in one language still matches in another.
    public var key: String

    public init(label: String, detail: String, action: Action, key: String? = nil) {
        self.label = label; self.detail = detail; self.action = action; self.key = key ?? label
    }

    /// Its label and detail are shown, so they follow the app's language.
    static var openCard: DecisionOption { keyed { DecisionOption(label: coreText("Open the card", table: "Decisions"), detail: coreText("Read everything on Trello.", table: "Decisions"), action: .openCard) } }
}

/// An option built twice: as shown, and in English for its `key`.
func keyed(_ make: () -> DecisionOption) -> DecisionOption {
    var o = make()
    o.key = inEnglish(make).label
    return o
}

public struct Decision: Equatable, Sendable {
    public var kind: DecisionKind
    public var question: String
    public var reason: String
    public var recommended: DecisionOption?
    public var alternatives: [DecisionOption]
    public var lowRisk: Bool
    public var card: TaskItem?
    public var frees = 0
    public var askedAt: Date?
    /// The comment this decision was made from, to check that it is still the open question.
    public var ask: TrelloComment?
    public var answer = Answerable.no("")
    /// Stands in for an approval whose PR conflicts (`conflictHelpDecision`).
    public var conflictHelp = false
    /// CF-643: made from an `Operator escalated:` ask. Nothing of the Operator's goes to the paired iPad.
    public var fromOperator = false
    /// CF-607: an `approve single PR` ask with its note and deliverable found; it is approved on the deliverable.
    public var singlePR: SinglePRApprovalAsk?

    public init(kind: DecisionKind, question: String = "", reason: String = "", recommended: DecisionOption? = nil, alternatives: [DecisionOption] = [], lowRisk: Bool = false, frees: Int = 0, askedAt: Date? = nil) {
        self.kind = kind; self.question = plain(question); self.reason = plain(reason); self.recommended = recommended; self.alternatives = alternatives; self.lowRisk = lowRisk; self.frees = frees; self.askedAt = askedAt
    }
}

private let askPrefix = "Dispatcher | Sergio ask:"
private let closingLine = "Reply with a comment on this card; I pass it on and resume."

/// The newest ask on a card, without the dispatcher's signature and closing line.
public func latestAsk(_ comments: [TrelloComment]) -> TrelloComment? {
    guard let c = comments.filter({ $0.text.hasPrefix(askPrefix) }).max(by: { $0.at < $1.at }) else { return nil }
    let text = c.text.dropFirst(askPrefix.count).split(separator: "\n", omittingEmptySubsequences: false).filter { $0 != closingLine }.joined(separator: "\n")
    return TrelloComment(at: c.at, text: text.trimmingCharacters(in: .whitespacesAndNewlines), id: c.id) // CF-287: the id conditions a send-back
}

/// Turns the dispatcher's free text into a question with options.
///
/// The kind comes only from how the dispatcher itself starts the ask. What follows can quote an agent,
/// and a quote must never make a decision look low-risk. Each option says only what the dispatcher really does with that reply.
/// `project` is the card's, for an option that opens that project's Chat.
public func classify(ask: String, pr: URL?, project: String = "") -> Decision {
    // Questions, labels and details are shown in the app's language; each option keeps its English label as its key.
    var d = classified(ask: ask, pr: pr, project: project)
    let english = inEnglish { classified(ask: ask, pr: pr, project: project) }
    if let key = english.recommended?.key { d.recommended?.key = key }
    for i in d.alternatives.indices where i < english.alternatives.count { d.alternatives[i].key = english.alternatives[i].key }
    return d
}

private func classified(ask: String, pr: URL?, project: String) -> Decision {
    // The reply texts are read by the dispatcher and stay English.
    // Set by the dispatcher in front of a block when it gives up.
    var start = ask[...]
    if let m = start.prefixMatch(of: /Stopped after \d+ blocks\.\s+/) { start = start[m.range.upperBound...] }
    let block = start.prefixMatch(of: /Builder is blocked \(([a-z-]+)\):\s*/).map { String($0.1) }
    func starts(_ prefixes: String...) -> Bool { prefixes.contains { start.hasPrefix($0) } }
    let openPR = pr.map { DecisionOption(label: coreText("Look at the pull request", table: "Decisions"), detail: coreText("Opens it on GitHub.", table: "Decisions"), action: .openPR($0)) }
    let others = [openPR, .openCard].compactMap { $0 }
    func reply(_ label: String, _ detail: String, _ text: String) -> DecisionOption { DecisionOption(label: label, detail: detail, action: .copyAndOpen(text)) }

    // CF-643: the Operator's closed block, only when the dispatcher starts the ask with it. A block it can't read goes on below.
    if starts("Operator escalated:"), let e = parseOperatorEscalation(String(start)) {
        return operatorDecision(e, project: project, others: others)
    }
    if ask.contains(/(?m)^Decider escalated:/) || starts("the decider escalated", "Builder asks:", "Verifier asks:") {
        return Decision(kind: .question, question: firstLine(start), reason: rest(start), recommended: marked(ask).map { reply(plain($0), coreText("Recommended by the agent that looked into it.", table: "Decisions"), $0) }, alternatives: others)
    }
    if starts("approve to ship") {
        let open = pr.map { DecisionOption(label: coreText("Review and merge on GitHub", table: "Decisions"), detail: coreText("The card moves to Done by itself when you merge.", table: "Decisions"), action: .openPR($0)) }
        return Decision(kind: .merge, question: coreText("This is ready to merge", table: "Decisions"), reason: String(start.dropFirst("approve to ship.".count)).trimmingCharacters(in: .whitespacesAndNewlines), recommended: open, alternatives: [.openCard])
    }
    if starts("Could not start the builder", "The dispatcher stopped while starting") {
        return Decision(kind: .retryStart, question: coreText("The builder did not start. Try again?", table: "Decisions"), reason: String(start), recommended: reply(coreText("Start it again", table: "Decisions"), coreText("First check T3 for a leftover thread of this card.", table: "Decisions"), "retry"), alternatives: [.openCard], lowRisk: true)
    }
    if starts("Verifier run failed", "Verifier gave ", "Dispatcher error ", "No progress in ") || ["agent-error", "no-result", "env"].contains(block) {
        return Decision(kind: .retryAgent, question: block == nil ? coreText("A step failed. Try again?", table: "Decisions") : coreText("The builder failed. Try again?", table: "Decisions"), reason: String(start), recommended: reply(coreText("Try again", table: "Decisions"), coreText("Resumes from where it stopped.", table: "Decisions"), "Retry from where you stopped."), alternatives: others, lowRisk: true)
    }
    if starts("Still waiting after ") {
        return Decision(kind: .checkAgain, question: coreText("Keep waiting for the other pull request?", table: "Decisions"), reason: String(start), recommended: reply(coreText("Keep waiting", table: "Decisions"), coreText("It resumes by itself when the other one is done.", table: "Decisions"), "go on waiting"), alternatives: others, lowRisk: true)
    }
    if starts("No green required CI") || block == "ci-flaky" {
        return Decision(kind: .checkAgain, question: coreText("The checks did not turn green. Look again?", table: "Decisions"), reason: String(start), recommended: reply(coreText("Check again", table: "Decisions"), coreText("Goes back to the checks. If the repo has none, it will ask again.", table: "Decisions"), "Retry the checks."), alternatives: others, lowRisk: true)
    }
    if starts("these cards wait in To Do for access") {
        return Decision(kind: .access, question: coreText("Some tasks need access this Mac does not have", table: "Decisions"), reason: String(start), recommended: DecisionOption(label: coreText("Open the list", table: "Decisions"), detail: coreText("Add what is missing. The dispatcher checks by itself.", table: "Decisions"), action: .openCard), alternatives: [.openCard])
    }
    if block == "access" {
        return Decision(kind: .access, question: coreText("The builder needs access", table: "Decisions"), reason: String(start), recommended: reply(coreText("I added it, check again", table: "Decisions"), coreText("The builder continues.", table: "Decisions"), "The access is there now. Check again and continue."), alternatives: others)
    }
    // Step 7: on repos with a ledger the ask starts with the round's progress, such as "Round 3: F1–F2 fixed, F3 new (drift)."
    if start.hasPrefix("Round "), start.contains("Verifier failed it") || start.contains("the reviewer raised new ones") || start.contains("The builder disputes ") {
        var ids = ledgerFindings(String(start)).map { "F\($0.number)" }
        // Asks from before 7b name the disputed ids inline only: "The builder disputes F1, F2 and pushed nothing".
        if ids.isEmpty, let m = start.firstMatch(of: /The builder disputes ((?:F\d+(?:, )?)+)/) { ids = m.1.matches(of: /F\d+/).map { String($0.output) } }
        let dispute = start.contains("The builder disputes ")
        let drift = start.contains("the reviewer raised new ones") || dispute
        let follow = ids.isEmpty ? nil : reply(ids.count == 1 ? coreText("Move it to follow-ups", table: "Decisions") : coreText("Move them to follow-ups", table: "Decisions"), coreText("Drops %@. Nothing is left open, so the reviewed commit counts as passed.", table: "Decisions", ids.joined(separator: ", ")), "drop \(ids.joined(separator: ", ")): they become follow-up tasks, and no review may fail because of them.")
        return Decision(kind: .reviewFailed, question: dispute ? coreText("The builder says these findings are wrong. Move them to follow-ups?", table: "Decisions") : drift ? coreText("The reviewer keeps finding new things. Move them to follow-ups?", table: "Decisions") : coreText("It keeps failing review. What should change?", table: "Decisions"),
                        reason: String(start), recommended: drift ? follow : nil, alternatives: (drift ? [] : [follow].compactMap { $0 }) + others)
    }
    if starts("Verifier failed it") {
        return Decision(kind: .reviewFailed, question: coreText("It keeps failing review. What should change?", table: "Decisions"), reason: String(start), alternatives: others)
    }
    return Decision(kind: block == nil ? .other : .question, question: firstLine(start), reason: rest(start), alternatives: others)
}

/// One button per option, each a reply with the option's exact text; `Split:` opens the project's Chat with it, unsent.
private func operatorDecision(_ e: OperatorEscalation, project: String, others: [DecisionOption]) -> Decision {
    let reason = (["Why it is yours: " + e.category, "Evidence:"] + e.evidence.map { "- " + $0 }).joined(separator: "\n")
    let recommended = DecisionOption(label: plain(e.recommendation), detail: coreText("Recommended by the Operator.", table: "Decisions"), action: .copyAndOpen(e.recommendation))
    let options = e.options.map { DecisionOption(label: plain($0), detail: "", action: .copyAndOpen($0)) }
    let split = e.split.map { DecisionOption(label: coreText("Split into cards in Chat", table: "Decisions"), detail: $0, action: .openChat(project: project, draft: $0)) }
    var d = Decision(kind: .question, question: e.question, reason: reason, recommended: recommended, alternatives: options + [split].compactMap { $0 } + others)
    d.fromOperator = true
    return d
}

private func firstLine(_ s: Substring) -> String { s.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "" }
private func rest(_ s: Substring) -> String {
    let parts = s.split(separator: "\n", maxSplits: 1)
    return parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
}

/// The dispatcher cuts a decider's text at 800 UTF-16 units, and the end may hold the condition.
/// The margin is for spaces and line breaks at the cut, which get trimmed on the way here.
private let deciderLimit = 760

/// `**Recommendation:** round per line` -> `round per line`, otherwise exactly as the agent wrote it, because it is pasted as the reply.
///
/// It runs to the next blank line. When a decider looked into it, only its recommendation counts.
/// Two different ones, a text that may have been cut, or any other doubt give none.
private func marked(_ ask: String) -> String? {
    if ask.hasPrefix("the decider escalated") { return nil } // several questions, each with a shortened reason
    var lines = ask.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    let label = "Decider escalated:"
    if let decider = lines.firstIndex(where: { $0.hasPrefix(label) }) {
        lines.removeFirst(decider)
        if lines.joined(separator: "\n").dropFirst(label.count + 1).utf16.count >= deciderLimit { return nil }
    }
    func blank(_ i: Int) -> Bool { lines[i].allSatisfy(\.isWhitespace) }
    var found: Set<String> = []
    for i in lines.indices {
        // It must open a line, sentence or bracket. "Not recommended:" does not.
        guard !blank(i), let m = lines[i].firstMatch(of: markedLine) else { continue }
        let line = lines[i], opening = line[m.range].prefix { ".;:)(!?\u{2013}\u{2014}".contains($0) }
        let before = line[..<m.range.lowerBound] + opening
        let context = before.allSatisfy(\.isWhitespace) && i > 0 ? lines[i - 1] : String(before)
        if unmarked(context).contains(/(?:\bnot|\bnever|\bno longer|n['’]t)$/) { continue }

        let open = String(m.1)
        var text = String(m.3)
        if !open.isEmpty, m.2.isEmpty { // bold that began before the word ends somewhere in the reply
            if text.hasPrefix(open) { text.removeFirst(open.count) }
            else if text.hasSuffix(open) { text.removeLast(open.count) }
            else if open == "**", let end = text.range(of: open), text.range(of: open, range: end.upperBound..<text.endIndex) == nil { text.removeSubrange(end) }
        }
        if opening.first == "(" { // drop the bracket that closes the one before the label
            var depth = 0
            if let end = text.indices.first(where: { i in if text[i] == "(" { depth += 1 } else if text[i] == ")" { depth -= 1 }; return depth < 0 }) { text.remove(at: end) }
        }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.firstMatch(of: markedLine) != nil { return nil }

        var next = i + 1
        if text.isEmpty { while next < lines.count, blank(next) { next += 1 } }
        var paragraph = text.isEmpty ? [] : [text]
        while next < lines.count, !blank(next), lines[next].firstMatch(of: markedLine) == nil { paragraph.append(lines[next]); next += 1 }
        if text.isEmpty, paragraph.count == 1 { paragraph[0].replace(/^\s*[-*]\s+/, with: "") }
        let whole = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if whole.isEmpty || unmarked(whole).contains(/^(?:-+$|(?:n\/a|none|no recommendation|tbd|(?:not|never) recommended)(?:$|[\s.,;:]))/) { continue }
        found.insert(whole)
    }
    return found.count == 1 ? found.first : nil
}

/// For comparing words, without Markdown marks.
private func unmarked(_ s: String) -> String { String(s.filter { !"*_`".contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

private var markedLine: Regex<(Substring, Substring, Substring, Substring)> { /(?:^|[.;:)(!?\u{2013}\u{2014}])[\s\-*#>]*?([*_]{0,2})(?:my |I |we )?recommend(?:ation|ed)?([*_]{0,2}):(.*)/.ignoresCase() }

/// What unblocks the most work first, then what has waited longest.
public func orderDecisions(_ items: [Decision]) -> [Decision] {
    items.enumerated().sorted { a, b in
        if a.element.frees != b.element.frees { return a.element.frees > b.element.frees }
        let x = a.element.askedAt ?? .distantFuture, y = b.element.askedAt ?? .distantFuture
        return x == y ? a.offset < b.offset : x < y
    }.map(\.element)
}
