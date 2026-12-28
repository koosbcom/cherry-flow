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
//    `recommendation`, `options` [string], `split`, `thread`, and the optional `board` (the canonical id of the card's
//    board, its `idBoard`; `v` stays 1). Only the dispatcher writes it, always by appending.
//    Readers skip any line they can't read (a half-written last line, an unknown `outcome` or `v`).
//
// b) Agent output, one of two closed forms:
//        DECISION: <answer>
//        EVIDENCE:
//        - <file:line, command output, PR or doc quoted>     (one or more)
//    or
//        ESCALATE: <question for the owner>
//        CATEGORY: <one of the owner's categories>
//        EVIDENCE:
//        - <file:line, command output, PR or doc quoted>     (one or more)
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
    /// The canonical id of the board the card was on (its `idBoard`). Nil on lines written before the key existed;
    /// 'Change this' stays off for those, since a card number alone names a card only on its own board.
    public var board: String?

    public init(v: Int = OperatorRun.version, id: String, card: String, project: String, repo: String? = nil,
                board: String? = nil, at: Date,
                endedAt: Date? = nil, question: String, outcome: OperatorOutcome, category: String? = nil,
                reason: String? = nil, evidence: [String] = [], answer: String? = nil, recommendation: String? = nil,
                options: [String] = [], split: String? = nil, thread: String? = nil) {
        self.v = v
        self.id = id
        self.card = card
        self.project = project
        self.repo = repo
        self.board = board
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
        case recommendation, options, split, thread, board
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
        board = try c.decodeIfPresent(String.self, forKey: .board)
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
        try c.encodeIfPresent(board, forKey: .board)
    }

    private static func date(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Date {
        let text = try c.decode(String.self, forKey: key)
        guard let date = operatorDate(text) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "not an ISO 8601 date: \(text)")
        }
        return date
    }
}

/// An ISO 8601 time, `YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)`, as JavaScript's `toISOString()` writes it, or nil.
/// Strict on purpose: the whole text must match, and an impossible date (February 30th, hour 24) is never moved to a
/// real one, as `ISO8601DateFormatter` would do.
public func operatorDate(_ text: String) -> Date? {
    let c = Array(text.utf8)
    func number(_ from: Int, _ count: Int) -> Int? {
        guard from + count <= c.count else { return nil }
        var n = 0
        for b in c[from..<(from + count)] {
            guard b >= 0x30, b <= 0x39 else { return nil }
            n = n * 10 + Int(b - 0x30)
        }
        return n
    }
    func at(_ i: Int, _ ch: Character) -> Bool { i < c.count && c[i] == ch.asciiValue }
    guard let year = number(0, 4), at(4, "-"), let month = number(5, 2), at(7, "-"), let day = number(8, 2), at(10, "T"),
          let hour = number(11, 2), at(13, ":"), let minute = number(14, 2), at(16, ":"), let second = number(17, 2)
    else { return nil }
    var i = 19
    var fraction = 0.0
    if at(i, ".") {
        var scale = 0.1
        i += 1
        let start = i
        while let digit = number(i, 1) { fraction += Double(digit) * scale; scale /= 10; i += 1 }
        guard i > start else { return nil }
    }
    var offset = 0
    if at(i, "Z") {
        i += 1
    } else if at(i, "+") || at(i, "-") {
        let sign = at(i, "-") ? -1 : 1
        guard let oh = number(i + 1, 2), at(i + 3, ":"), let om = number(i + 4, 2), oh < 24, om < 60 else { return nil }
        offset = sign * (oh * 3600 + om * 60)
        i += 6
    } else {
        return nil
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard i == c.count, (1...12).contains(month), day >= 1, day <= days[month - 1], hour < 24, minute < 60, second < 60,
          let utc = TimeZone(identifier: "UTC") else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    guard let base = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute,
                                                        second: second)) else { return nil }
    return base.addingTimeInterval(fraction - Double(offset))
}

/// `date` as ISO 8601 with milliseconds, the form the dispatcher writes.
public func operatorISO(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: date)
}

/// Every readable line of `runs.jsonl`, in file order. A line that is not one strict JSON object holding one run of
/// version 1 (half written, a trailing comma, an unknown outcome, an impossible date) is skipped and never stops the others.
public func parseOperatorRuns(_ data: Data) -> [OperatorRun] {
    let decoder = JSONDecoder()
    // Split on bytes, so a line of invalid UTF-8 costs only that line.
    return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
        let line = Data(line)
        // Foundation's parser takes a trailing comma; the contract is one RFC 8259 object per line.
        guard operatorStrictJSON(line),
              let run = try? decoder.decode(OperatorRun.self, from: line), run.v == OperatorRun.version else { return nil }
        return run
    }
}

/// True when `data` is exactly one JSON object per RFC 8259 (surrounding whitespace allowed): no trailing commas, no
/// leading zeros, no bad escapes, nothing after it, and valid UTF-8 throughout (Foundation's decoder lets a bad byte
/// through in a field it doesn't read).
public func operatorStrictJSON(_ data: Data) -> Bool {
    guard String(validating: data, as: UTF8.self) != nil else { return false }
    var reader = StrictJSONReader(bytes: Array(data))
    reader.skipSpace()
    guard reader.peek == UInt8(ascii: "{"), reader.value(depth: 0) else { return false }
    reader.skipSpace()
    return reader.index == reader.bytes.count
}

private struct StrictJSONReader {
    let bytes: [UInt8]
    var index = 0
    /// The most objects and arrays nested in one another: Foundation's JSON decoder reads 512 and refuses 513, so a
    /// line is never kept or dropped here for a depth the decoder judges otherwise.
    static let maxDepth = 512

    init(bytes: [UInt8]) { self.bytes = bytes }

    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func skipSpace() {
        while let b = peek, b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { index += 1 }
    }

    mutating func eat(_ b: UInt8) -> Bool {
        guard peek == b else { return false }
        index += 1
        return true
    }

    mutating func value(depth: Int) -> Bool {
        guard let b = peek else { return false }
        switch b {
        // `depth` containers are open around this value; it may open one more up to the limit.
        case UInt8(ascii: "{"): return depth < Self.maxDepth && object(depth: depth)
        case UInt8(ascii: "["): return depth < Self.maxDepth && array(depth: depth)
        case UInt8(ascii: "\""): return string()
        case UInt8(ascii: "t"): return literal("true")
        case UInt8(ascii: "f"): return literal("false")
        case UInt8(ascii: "n"): return literal("null")
        default: return number()
        }
    }

    mutating func object(depth: Int) -> Bool {
        index += 1
        skipSpace()
        if eat(UInt8(ascii: "}")) { return true }
        while true {
            skipSpace()
            guard string() else { return false }
            skipSpace()
            guard eat(UInt8(ascii: ":")) else { return false }
            skipSpace()
            guard value(depth: depth + 1) else { return false }
            skipSpace()
            if eat(UInt8(ascii: "}")) { return true }
            guard eat(UInt8(ascii: ",")) else { return false }
        }
    }

    mutating func array(depth: Int) -> Bool {
        index += 1
        skipSpace()
        if eat(UInt8(ascii: "]")) { return true }
        while true {
            skipSpace()
            guard value(depth: depth + 1) else { return false }
            skipSpace()
            if eat(UInt8(ascii: "]")) { return true }
            guard eat(UInt8(ascii: ",")) else { return false }
        }
    }

    mutating func string() -> Bool {
        guard eat(UInt8(ascii: "\"")) else { return false }
        while let b = peek {
            index += 1
            switch b {
            case UInt8(ascii: "\""): return true
            case UInt8(ascii: "\\"):
                guard let e = peek else { return false }
                index += 1
                if e == UInt8(ascii: "u") {
                    for _ in 0..<4 {
                        guard let h = peek, (h >= 0x30 && h <= 0x39) || (h | 0x20 >= 0x61 && h | 0x20 <= 0x66) else { return false }
                        index += 1
                    }
                } else if !"\"\\/bfnrt".utf8.contains(e) {
                    return false
                }
            case 0..<0x20: return false
            default: continue
            }
        }
        return false
    }

    mutating func literal(_ word: String) -> Bool {
        for b in word.utf8 { guard eat(b) else { return false } }
        return true
    }

    mutating func digits() -> Int {
        let start = index
        while let b = peek, b >= 0x30, b <= 0x39 { index += 1 }
        return index - start
    }

    mutating func number() -> Bool {
        _ = eat(UInt8(ascii: "-"))
        if eat(UInt8(ascii: "0")) {
            if let b = peek, b >= 0x30, b <= 0x39 { return false }
        } else if digits() == 0 {
            return false
        }
        if eat(UInt8(ascii: ".")), digits() == 0 { return false }
        if eat(UInt8(ascii: "e")) || eat(UInt8(ascii: "E")) {
            if !eat(UInt8(ascii: "+")) { _ = eat(UInt8(ascii: "-")) }
            if digits() == 0 { return false }
        }
        return true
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

/// The first answer and its evidence, or nil when the comment has no `Operator answer:` line with text or no `- ` line
/// under `Evidence:` in that same answer: an answer without evidence is not the Operator's.
public func parseOperatorAnswer(_ comment: String) -> OperatorAnswer? {
    guard let (head, rest) = operatorBlock(comment, "Operator answer:") else { return nil }
    let answer = head
    let evidence = operatorList(rest, after: "Evidence:", bullet: dashItem)
    guard !evidence.isEmpty else { return nil }
    return OperatorAnswer(answer: answer, evidence: evidence)
}

/// The first ask, or nil when that ask lacks the question, `Why it is yours:`, a `- ` line under `Evidence:`, the
/// recommendation or at least one numbered option. Every field comes from the same ask, never from a later one. Strict
/// on purpose: the app shows one button per option and never guesses them.
public func parseOperatorEscalation(_ ask: String) -> OperatorEscalation? {
    guard let (question, rest) = operatorBlock(ask, "Operator escalated:"),
          let category = rest.lazy.compactMap({ operatorValue($0, "Why it is yours:") }).first,
          let recommendation = rest.lazy.compactMap({ operatorValue($0, "Recommendation:") }).first else { return nil }
    let evidence = operatorList(rest, after: "Evidence:", bullet: dashItem)
    let options = operatorList(rest, after: "Options:", bullet: numberedItem)
    guard !evidence.isEmpty, !options.isEmpty else { return nil }
    return OperatorEscalation(
        question: question,
        category: category,
        evidence: evidence,
        recommendation: recommendation,
        options: options,
        split: rest.lazy.compactMap { operatorValue($0, "Split:") }.first
    )
}

/// The text after the first `label` line and the lines of that block: up to the next `Operator answer:` or
/// `Operator escalated:` line, so one block never borrows another's fields. Nil without the line or its text.
private func operatorBlock(_ text: String, _ label: String) -> (String, [String])? {
    let lines = operatorLines(text)
    guard let start = lines.firstIndex(where: { $0.hasPrefix(label) }),
          let head = operatorValue(lines[start], label) else { return nil }
    let after = lines[(start + 1)...]
    let end = after.firstIndex { $0.hasPrefix("Operator answer:") || $0.hasPrefix("Operator escalated:") } ?? lines.endIndex
    return (head, Array(lines[(start + 1)..<end]))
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
