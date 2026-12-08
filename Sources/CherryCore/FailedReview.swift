import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One numbered point of a failed review.
public struct Finding: Equatable, Identifiable, Sendable {
    public var id: Int { number }
    public var number: Int
    /// Exactly as the reviewer wrote it, without the number.
    public var text: String
    /// Criteria and tests it names, such as `AC3`, `R10.n` or `T57`.
    public var marks: [String]
    public var file: String?
    public init(number: Int, text: String, marks: [String], file: String?) { self.number = number; self.text = text; self.marks = marks; self.file = file }

    /// Reviewers label a finding at its start. Further down, an id is only mentioned.
    fileprivate init(number: Int, text: String) {
        let start = String(plain(text).prefix(120))
        var marks: [String] = []
        for m in start.matches(of: /\b(?:AC\d+|R\d+\.[a-z]|T\d{2,3}|[A-Z]{2,5}-\d+\.[a-z])\b/) where !marks.contains(String(m.output)) { marks.append(String(m.output)) }
        let file = start.firstMatch(of: /[\w.\/\-]*\w\.[A-Za-z][A-Za-z0-9]{1,5}\b/).map { String($0.output.split(separator: "/").last ?? "") }
        self.init(number: number, text: text, marks: marks, file: file)
    }

    /// For the screen, without link targets and Markdown marks.
    public var shown: String { plain(text) }

    /// Enough to recognize it, in one line.
    var name: String {
        let line = plain(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let short = line.count > 90 ? line.prefix(90) + "…" : line[...]
        let missing = marks.filter { !short.contains($0) }
        return "\(number) (\(missing.isEmpty ? "" : missing.joined(separator: ", ") + ": ")\(short))"
    }
}

public func parseFindings(_ review: String) -> [Finding] {
    var blocks: [[String]] = [], before: [String] = []
    for line in review.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) {
        if line.contains(/^[\s#*_]*follow[ \-]?ups?\b/.ignoresCase()) { break }
        // Lists inside a finding start again at 1, so only the next number opens a new one.
        if let m = line.firstMatch(of: /^\s{0,3}(\d{1,3})[.)]\s+(.*)$/), Int(m.1) == blocks.count + 1 { blocks.append([String(m.2)]) }
        else if blocks.isEmpty { before.append(line) } else { blocks[blocks.count - 1].append(line) }
    }
    func text(_ lines: [String]) -> String { lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
    if blocks.isEmpty { return text(before).isEmpty ? [] : [Finding(number: 1, text: text(before))] }
    return blocks.enumerated().map { Finding(number: $0.offset + 1, text: text($0.element)) }
}

public struct FailedReview: Equatable, Sendable {
    public var findings: [Finding]
    /// How many reviews this task has failed, as far as the comments show.
    public var failures: Int
    /// What also came up before, by finding number.
    public var again: [Int: String]
    /// Why no reply can be made from it, or nil.
    public var problem: String?
    /// What to do with the findings that are not fixed here.
    public enum Rest: Hashable, Sendable { case leaveOut, newTask }

    /// The builder never saw this review and cannot read the card, so the reply carries the findings.
    /// The next reviewer sees only the start, so what was decided comes first.
    public func reply(fixing: Set<Int>, rest: Rest) -> String? {
        guard problem == nil, let start = decision(fixing, rest) else { return nil }
        let fix = findings.filter { fixing.contains($0.number) }
        var parts = [start]
        if rest == .newTask, fix.count < findings.count { parts.append("Before your RESULT line, add a block that starts with a line CARD NOTE: and describes each moved finding as a new task: a title, what is wrong, and how to tell that it is done.") }
        parts.append("If a finding is wrong, change nothing for it and say why. Stay inside the card's scope, never unlock locked tests, run the card's Verify commands again, and push to the same branch.")
        parts.append("Findings to fix:\n" + fix.map { "\($0.number). \($0.text)" }.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
    }

    public func notes(fixing: Set<Int>, rest: Rest) -> [String] {
        guard fixing.count < findings.count, let start = decision(fixing, rest), start.utf16.count > 700 else { return [] }
        return ["The next reviewer only sees the first 700 characters, so it will not know everything you left out."]
    }

    private func decision(_ fixing: Set<Int>, _ rest: Rest) -> String? {
        let fix = findings.filter { fixing.contains($0.number) }, left = findings.filter { !fixing.contains($0.number) }
        if fix.isEmpty { return nil }
        let numbers = fix.map { "\($0.number)" }.joined(separator: ", ")
        if left.isEmpty { return "Work one more round on the same pull request. Fix every finding of the last review. They are below, complete." }
        return "Work one more round on the same pull request. Of the last review, fix only \(fix.count == 1 ? "finding" : "findings") \(numbers), below. "
            + (rest == .newTask ? "I move to a new task: " : "I take out of this task: ") + left.map(\.name).joined(separator: "; ")
            + ". Do not work on that here, and do not fail a review because of it."
    }
}

/// Only the dispatcher's own way of starting a comment counts. An ask the decider escalated belongs to a review already counted when the decider started.
private func reportsFailure(_ comment: String) -> Bool {
    let line = comment.prefix { $0 != "\n" }
    return line.hasPrefix("Dispatcher | Verifier: FAIL (send-back ") || line.hasPrefix("Dispatcher | Decider started on: Verifier failed it ")
        || (line.hasPrefix("Dispatcher | Sergio ask: Verifier failed it ") && line.contains(" times, after a decider round."))
}

/// The dispatcher cuts the findings in its ask at 1,500 UTF-16 units. The margin is for spaces trimmed at the cut.
private let askLimit = 1460

/// `full` is the reviewer's complete text from T3, if it could be read.
public func failedReview(ask: TrelloComment, comments: [TrelloComment], full: String?) -> FailedReview? {
    guard classify(ask: ask.text, pr: nil).kind == .reviewFailed else { return nil }
    let shown = ask.text.range(of: "Latest findings:").map { ask.text[$0.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    var text = shown, problem: String?
    // Without the findings in the ask there is nothing to compare with, and the thread in the state is the review that failed.
    if let full = full?.trimmingCharacters(in: .whitespacesAndNewlines), full.hasPrefix(shown) { text = full }
    else if shown.isEmpty { problem = "The findings are not on the card, and the reviewer's thread in T3 could not be read." }
    else if shown.utf16.count >= askLimit { problem = "The findings are cut on the card, and the complete review could not be read in T3. The last one may miss its end." }

    let findings = parseFindings(text)
    if findings.isEmpty, problem == nil { problem = "The review has no findings to choose from." }
    let failures = comments.filter { reportsFailure($0.text) }
    // Each earlier review counts once, however often it names something.
    let earlier = failures.filter { $0.at < ask.at }.map { parseFindings(String($0.text.drop { $0 != "\n" })) }
    var again: [Int: String] = [:]
    func say(_ what: String, _ n: Int) -> String { "\(what) also came up in \(n) earlier \(n == 1 ? "review" : "reviews")" }
    for f in findings {
        let marks = f.marks.map { m in (m, earlier.filter { $0.contains { $0.marks.contains(m) } }.count) }.filter { $0.1 > 0 }
        if let most = marks.max(by: { ($0.1, $0.0.count) < ($1.1, $1.0.count) }) { again[f.number] = say(most.0, most.1) }
        else if let file = f.file {
            let n = earlier.filter { $0.contains { $0.file == file } }.count
            if n > 0 { again[f.number] = say(file, n) }
        }
    }
    return FailedReview(findings: findings, failures: max(1, failures.count), again: again, problem: problem)
}

public func t3ThreadRequest(base: URL, token: String, thread: String) -> URLRequest {
    var plain = CharacterSet.alphanumerics
    plain.insert(charactersIn: "-_.~")
    var r = t3ShellRequest(base: base, token: token)
    r.url = URL(string: "\(base.absoluteString)/api/orchestration/threads/\(thread.addingPercentEncoding(withAllowedCharacters: plain) ?? "")")
    return r
}

/// The findings of a finished review, or nil if the thread does not end with exactly one failed verdict.
/// Reads messages and verdicts the way `t3ctl` and the dispatcher do.
public func decodeFailedVerdict(_ data: Data) -> String? {
    struct Snapshot: Decodable {
        struct P: Decodable { var turnItems: [Item] }
        struct Item: Decodable { var role, kind, type, text: String? ; enum CodingKeys: CodingKey { case role, kind, type, text }
            init(from decoder: Decoder) throws { // other items may use these names for something else
                let c = try decoder.container(keyedBy: CodingKeys.self)
                role = try? c.decode(String.self, forKey: .role); kind = try? c.decode(String.self, forKey: .kind); type = try? c.decode(String.self, forKey: .type); text = try? c.decode(String.self, forKey: .text)
            }
        }
        var projection: P
    }
    guard let items = try? JSONDecoder().decode(Snapshot.self, from: data).projection.turnItems else { return nil }
    let messages = items.compactMap { i -> (user: Bool, text: String)? in
        guard let who = (i.role ?? i.kind ?? i.type)?.lowercased(), let text = i.text, !text.allSatisfy(\.isWhitespace), who.contains(/user|assistant|message/) else { return nil }
        return (who.contains("user"), text)
    }
    guard let last = messages.last, !last.user else { return nil }
    let verdicts = last.text.matches(of: /(?m)^\s*\**VERDICT:\**\s*(PASS|FAIL)\b/.ignoresCase())
    guard verdicts.count == 1, verdicts[0].output.1.uppercased() == "FAIL" else { return nil }
    return last.text[verdicts[0].range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
}
