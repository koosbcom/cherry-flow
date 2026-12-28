import Foundation

// The Operator's contract between the dispatcher and the app. `kits/native-agents/README.md` holds the same contract
// with the examples the tests read.
//
// Rule: `project-rules.json` → `rules[project].operator === true` (see `ProjectRules.operator`). Off, every question
// reaches the owner as before.
//
// a) Runs file: `~/Library/Application Support/Cherry Flow/operator/runs.jsonl`, one JSON object per line:
//    `v` (1), `id`, `card`, `project`, `repo`, `at` (ISO 8601), `endedAt` (ISO 8601), `question`,
//    `outcome` (`answered` | `escalated` | `timedOut` | `failed`), `category`, `reason`, `evidence` [string], `answer`,
//    `recommendation`, `options` [string], `split`, `thread`. Only the dispatcher writes it, always by appending.
//    Readers skip any line they can't read (a half-written last line, an unknown `outcome` or `v`).
//
// b) Agent output, one of two closed forms:
//        DECISION: <answer>
//        EVIDENCE:
//        - <file:line, command output, PR or doc quoted>     (one or more)
//    or
//        ESCALATE: <question for the owner>
//        CATEGORY: <one of the owner's categories>
//        RECOMMENDATION: <what the Operator would do>
//        OPTIONS:
//        - <option>                                          (one or more)
//        SPLIT: <proposal to split the card>                 (optional)
//
// c) Card comment for an answer:
//        Operator answer: <answer>
//        Evidence:
//        - <evidence>                                        (one or more)
//
// d) Ask to the owner:
//        Operator escalated: <question>
//        Why it is yours: <category>
//        Evidence:
//        - <evidence>
//        Recommendation: <text>
//        Options:
//        1. <option>                                         (one or more, numbered)
//        Split: <proposal>                                   (optional)
//
// e) The owner's categories (`OperatorCategory`): product, cost, security, data, review-findings (an answer with
//    `drop F<n>` is always only a recommendation), unsure. In doubt, escalate.
//
// f) Quiet window: while the Operator works, the card state keeps `s.operator.until`, an absolute ISO 8601 time
//    60 minutes after the run started (`operatorQuietUntil(start:)`).

/// What one Operator run ended with.
public enum OperatorOutcome: String, Codable, Sendable, CaseIterable {
    case answered, escalated, timedOut, failed
}

/// Why a question is the owner's, never the Operator's.
public enum OperatorCategory: String, Codable, Sendable, CaseIterable {
    case product, cost, security, data
    case reviewFindings = "review-findings"
    case unsure
}

/// How long a question stays quiet while the Operator works on it.
public let operatorQuietWindow: TimeInterval = 60 * 60

/// The `s.operator.until` the dispatcher stores: an absolute time, so a restart never extends the window.
public func operatorQuietUntil(start: Date) -> Date { start.addingTimeInterval(operatorQuietWindow) }

/// The runs file, written only by the dispatcher.
public func operatorRunsURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/operator/runs.jsonl")
}

/// One line of `runs.jsonl`.
public struct OperatorRun: Codable, Equatable, Sendable {
    /// The only line version this reader knows.
    public static let version = 1

    public var v: Int
    public var id: String
    public var card: String
    public var project: String
    public var repo: String?
    public var at: Date
    public var endedAt: Date?
    public var question: String
    public var outcome: OperatorOutcome
    /// Raw text: a category this build doesn't know still shows.
    public var category: String?
    public var reason: String?
    public var evidence: [String]
    public var answer: String?
    public var recommendation: String?
    public var options: [String]
    public var split: String?
    public var thread: String?

    public init(v: Int = OperatorRun.version, id: String, card: String, project: String, repo: String? = nil, at: Date,
                endedAt: Date? = nil, question: String, outcome: OperatorOutcome, category: String? = nil,
                reason: String? = nil, evidence: [String] = [], answer: String? = nil, recommendation: String? = nil,
                options: [String] = [], split: String? = nil, thread: String? = nil) {
        self.v = v
        self.id = id
        self.card = card
        self.project = project
        self.repo = repo
        self.at = at
        self.endedAt = endedAt
        self.question = question
        self.outcome = outcome
        self.category = category
        self.reason = reason
        self.evidence = evidence
        self.answer = answer
        self.recommendation = recommendation
        self.options = options
        self.split = split
        self.thread = thread
    }

    private enum CodingKeys: String, CodingKey {
        case v, id, card, project, repo, at, endedAt, question, outcome, category, reason, evidence, answer
        case recommendation, options, split, thread
    }

    // Written by hand: dates are ISO 8601 text whatever the decoder's strategy, and missing lists or optional keys
    // read as empty, so the dispatcher may leave out what a run doesn't have.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        id = try c.decode(String.self, forKey: .id)
        card = try c.decode(String.self, forKey: .card)
        project = try c.decode(String.self, forKey: .project)
        repo = try c.decodeIfPresent(String.self, forKey: .repo)
        at = try Self.date(c, .at)
        endedAt = try c.decodeIfPresent(String.self, forKey: .endedAt) == nil ? nil : try Self.date(c, .endedAt)
        question = try c.decode(String.self, forKey: .question)
        outcome = try c.decode(OperatorOutcome.self, forKey: .outcome)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        evidence = try c.decodeIfPresent([String].self, forKey: .evidence) ?? []
        answer = try c.decodeIfPresent(String.self, forKey: .answer)
        recommendation = try c.decodeIfPresent(String.self, forKey: .recommendation)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        split = try c.decodeIfPresent(String.self, forKey: .split)
        thread = try c.decodeIfPresent(String.self, forKey: .thread)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(id, forKey: .id)
        try c.encode(card, forKey: .card)
        try c.encode(project, forKey: .project)
        try c.encodeIfPresent(repo, forKey: .repo)
        try c.encode(operatorISO(at), forKey: .at)
        try c.encodeIfPresent(endedAt.map(operatorISO), forKey: .endedAt)
        try c.encode(question, forKey: .question)
        try c.encode(outcome, forKey: .outcome)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encode(evidence, forKey: .evidence)
        try c.encodeIfPresent(answer, forKey: .answer)
        try c.encodeIfPresent(recommendation, forKey: .recommendation)
        try c.encode(options, forKey: .options)
        try c.encodeIfPresent(split, forKey: .split)
        try c.encodeIfPresent(thread, forKey: .thread)
    }

    private static func date(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Date {
        let text = try c.decode(String.self, forKey: key)
        guard let date = operatorDate(text) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "not an ISO 8601 date: \(text)")
        }
        return date
    }
}

/// An ISO 8601 time with or without fractions of a second, as JavaScript's `toISOString()` writes it.
public func operatorDate(_ text: String) -> Date? {
    let plain = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: text) ?? plain.date(from: text)
}

/// `date` as ISO 8601 with milliseconds, the form the dispatcher writes.
public func operatorISO(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: date)
}

/// Every readable line of `runs.jsonl`, in file order. A line that is not one run of version 1 (half written, broken,
/// an unknown outcome) is skipped and never stops the others.
public func parseOperatorRuns(_ data: Data) -> [OperatorRun] {
    let decoder = JSONDecoder()
    // Split on bytes, so a line of invalid UTF-8 costs only that line.
    return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
        guard let run = try? decoder.decode(OperatorRun.self, from: Data(line)), run.v == OperatorRun.version else { return nil }
        return run
    }
}

/// An `Operator answer:` comment read back.
public struct OperatorAnswer: Equatable, Sendable {
    public var answer: String
    public var evidence: [String]

    public init(answer: String, evidence: [String]) {
        self.answer = answer
        self.evidence = evidence
    }
}

/// An `Operator escalated:` ask read back.
public struct OperatorEscalation: Equatable, Sendable {
    public var question: String
    /// The `Why it is yours:` text as written; `kind` is nil for a category this build doesn't know.
    public var category: String
    public var evidence: [String]
    public var recommendation: String
    public var options: [String]
    public var split: String?

    public var kind: OperatorCategory? { OperatorCategory(rawValue: category) }

    public init(question: String, category: String, evidence: [String], recommendation: String, options: [String],
                split: String? = nil) {
        self.question = question
        self.category = category
        self.evidence = evidence
        self.recommendation = recommendation
        self.options = options
        self.split = split
    }
}

/// The answer and its evidence, or nil when the comment has no `Operator answer:` line with text or no `- ` line under
/// `Evidence:`: an answer without evidence is not the Operator's.
public func parseOperatorAnswer(_ comment: String) -> OperatorAnswer? {
    let lines = operatorLines(comment)
    guard let start = lines.firstIndex(where: { $0.hasPrefix("Operator answer:") }),
          let answer = operatorValue(lines[start], "Operator answer:") else { return nil }
    let rest = Array(lines[(start + 1)...])
    let evidence = operatorList(rest, after: "Evidence:", bullet: dashItem)
    guard !evidence.isEmpty else { return nil }
    return OperatorAnswer(answer: answer, evidence: evidence)
}

/// The ask, or nil when it lacks the question, the recommendation or at least one numbered option. Strict on purpose:
/// the app shows one button per option and never guesses them.
public func parseOperatorEscalation(_ ask: String) -> OperatorEscalation? {
    let lines = operatorLines(ask)
    guard let start = lines.firstIndex(where: { $0.hasPrefix("Operator escalated:") }),
          let question = operatorValue(lines[start], "Operator escalated:") else { return nil }
    let rest = Array(lines[(start + 1)...])
    guard let recommendation = rest.lazy.compactMap({ operatorValue($0, "Recommendation:") }).first else { return nil }
    let options = operatorList(rest, after: "Options:", bullet: numberedItem)
    guard !options.isEmpty else { return nil }
    return OperatorEscalation(
        question: question,
        category: rest.lazy.compactMap { operatorValue($0, "Why it is yours:") }.first ?? "",
        evidence: operatorList(rest, after: "Evidence:", bullet: dashItem),
        recommendation: recommendation,
        options: options,
        split: rest.lazy.compactMap { operatorValue($0, "Split:") }.first
    )
}

private func operatorLines(_ text: String) -> [String] {
    text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
}

/// The trimmed text after `label`, or nil when the line doesn't start with it or the text is empty.
private func operatorValue(_ line: String, _ label: String) -> String? {
    guard line.hasPrefix(label) else { return nil }
    let value = line.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
    return value.isEmpty ? nil : value
}

/// The items right under the `header` line, up to the first line that is not an item (blank lines between items are
/// allowed).
private func operatorList(_ lines: [String], after header: String, bullet: (String) -> String?) -> [String] {
    guard let start = lines.firstIndex(of: header) else { return [] }
    var out: [String] = []
    for line in lines[(start + 1)...] {
        if line.isEmpty { continue }
        guard let item = bullet(line) else { break }
        out.append(item)
    }
    return out
}

private func dashItem(_ line: String) -> String? {
    guard line.hasPrefix("- ") else { return nil }
    let item = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
    return item.isEmpty ? nil : item
}

/// `1. text` → `text`.
private func numberedItem(_ line: String) -> String? {
    let digits = line.prefix { $0.isASCII && $0.isNumber }
    guard !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") else { return nil }
    let item = line.dropFirst(digits.count + 2).trimmingCharacters(in: .whitespaces)
    return item.isEmpty ? nil : item
}
