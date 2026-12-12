import Foundation

/// One finding in the dispatcher's ledger. Only repos with `converge` on keep one (step 7, 2026-12-10).
public struct LedgerFinding: Equatable, Sendable, Decodable {
    public var id: String
    public var text: String
    /// open, disputed, fixed, withdrawn or dropped.
    public var status: String
    public var round: Int?
    public var file: String?
    public init(id: String, text: String, status: String, round: Int? = nil, file: String? = nil) { self.id = id; self.text = text; self.status = status; self.round = round; self.file = file }
    public var isOpen: Bool { status == "open" || status == "disputed" }
}

/// How a task's reviews went, so a reviewer that keeps finding new things on code it already saw can be told apart
/// from code that keeps breaking.
public struct ReviewLoop: Equatable, Sendable {
    public var reviews: Int
    /// The most reviews one commit got.
    public var sameCommit: Int
    /// Review asks that reached Sergio.
    public var asks: Int
    /// Whether a finding came back in a later review. Nil when fewer than two failed reviews can be read.
    public var repeated: Bool?
    public var ledger: [LedgerFinding]

    /// Three reviews or more is a loop worth showing.
    public var looping: Bool { reviews >= 3 }
    /// The reviewer finds new things each round instead of the same thing staying broken.
    public var drifting: Bool { sameCommit >= 2 || repeated == false }

    /// "6 reviews, 3 on the same commit, no finding came back, 2 asks to you."
    public var summary: String {
        var parts = [reviews == 1 ? coreText("1 review", table: "Decisions") : coreText("%lld reviews", table: "Decisions", reviews)]
        if sameCommit >= 2 { parts.append(coreText("%lld on the same commit", table: "Decisions", sameCommit)) }
        if let repeated { parts.append(repeated ? coreText("some findings came back", table: "Decisions") : coreText("no finding came back", table: "Decisions")) }
        if asks > 0 { parts.append(asks == 1 ? coreText("1 ask to you", table: "Decisions") : coreText("%lld asks to you", table: "Decisions", asks)) }
        let open = ledger.filter(\.isOpen).count, closed = ledger.filter { ["fixed", "withdrawn", "dropped"].contains($0.status) }.count
        if !ledger.isEmpty { parts.append(coreText("%lld of %lld findings settled, %lld open", table: "Decisions", closed, ledger.count, open)) }
        return parts.joined(separator: ", ") + "."
    }

    /// What it means, in one line, for the brief and the card.
    public var reading: String? {
        guard looping else { return nil }
        return drifting
            ? coreText("The reviewer keeps raising new findings instead of the same ones staying broken. Moving the rest to follow-ups is usually right.", table: "Decisions")
            : coreText("The same findings keep coming back, so the builder is not fixing them. Say what to change, or split the task.", table: "Decisions")
    }
}

private var reviewStart: Regex<(Substring, Substring)> { /^Dispatcher \| (?:No required CI check|Required CI green) on ([0-9a-f]{7,40})\. Verifier started/ }
private func carriesFindings(_ text: String) -> Bool {
    let line = text.prefix { $0 != "\n" }
    return line.hasPrefix("Dispatcher | Verifier: FAIL (send-back ")
        || (line.hasPrefix("Dispatcher | Sergio ask: ") && (text.contains("Latest findings:") || text.contains("Open findings:") || line.contains("Sergio ask: Round ")))
}
private func isReviewAsk(_ text: String) -> Bool {
    text.hasPrefix("Dispatcher | Sergio ask: Verifier failed it ") || text.hasPrefix("Dispatcher | Sergio ask: Round ")
}

/// The findings in a ledger ask or comment: lines that start with `F<n>.`.
public func ledgerFindings(_ text: String) -> [Finding] {
    var out: [(Int, [String])] = []
    for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) {
        if line.contains(/^[\s#*_]*follow[ \-]?ups?\b/.ignoresCase()) { break }
        if let m = line.firstMatch(of: /^\s{0,3}F(\d{1,3})\.\s+(.*)$/), let n = Int(m.1) { out.append((n, [String(m.2)])) }
        else if !out.isEmpty, !line.hasPrefix("Reply with") { out[out.count - 1].1.append(line) }
    }
    return out.map { Finding(number: $0.0, text: $0.1.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), marks: [], file: nil) }
        .map { f in parseFindings("1. " + f.text).first.map { Finding(number: f.number, text: f.text, marks: $0.marks, file: $0.file) } ?? f }
}

/// "e2e.py:66": two findings in one file are different findings unless they name the same line.
private func place(_ f: Finding) -> String? {
    if let m = f.text.prefix(160).firstMatch(of: /([\w.\/\-]*\w\.[A-Za-z][A-Za-z0-9]{1,5}):(\d+)/) { return "\(m.1.split(separator: "/").last ?? m.1):\(m.2)" }
    return f.file
}

/// `events` and `comments` may hold other cards' entries; only this card's count.
public func reviewLoop(id: String, shortLink: String, state: CardState?, events: [PhaseEvent], comments: [TrelloComment]) -> ReviewLoop? {
    let sorted = comments.sorted { $0.at < $1.at }
    let heads = sorted.compactMap { $0.text.firstMatch(of: reviewStart).map { String($0.1.prefix(7)) } }
    let entered = events.filter { ($0.card == id || $0.card == shortLink) && $0.to == .verifying }.count
    let reviews = max(entered, heads.count, state?.reviews ?? 0)
    guard reviews > 0 else { return nil }
    let sameCommit = Dictionary(grouping: heads, by: { $0 }).values.map(\.count).max() ?? 0
    let asks = sorted.filter { isReviewAsk($0.text) }.count

    // Each failed review counts once, however often it names a file or criterion.
    let rounds: [Set<String>] = sorted.filter { carriesFindings($0.text) }.map { c in
        let body = String(c.text.drop { $0 != "\n" })
        let found = ledgerFindings(body).isEmpty ? parseFindings(body.components(separatedBy: "Latest findings:").last ?? body) : ledgerFindings(body)
        return Set(found.flatMap { f in f.marks + [place(f)].compactMap { $0 } })
    }.filter { !$0.isEmpty }
    var repeated: Bool?
    if rounds.count >= 2 {
        repeated = rounds.indices.contains { i in rounds[(i + 1)...].contains { !$0.isDisjoint(with: rounds[i]) } }
    }
    return ReviewLoop(reviews: reviews, sameCommit: sameCommit, asks: asks, repeated: repeated, ledger: state?.ledger ?? [])
}

/// Reviews per finished task, by repo, over tasks done since `since`. Repos with no finished task are left out.
public func reviewsPerTask(cards: [String: CardState], events: [PhaseEvent], since: Date) -> [(repo: String, tasks: Int, reviews: Double)] {
    let done = cards.filter { ($0.value.doneAt ?? .distantPast) >= since && $0.value.repo != nil }
    var by: [String: [Int]] = [:]
    for (id, c) in done {
        let n = max(events.filter { ($0.card == id || $0.card == c.shortLink) && $0.to == .verifying }.count, c.reviews ?? 0)
        by[c.repo!, default: []].append(n)
    }
    return by.map { (repo: $0.key, tasks: $0.value.count, reviews: Double($0.value.reduce(0, +)) / Double($0.value.count)) }
        .sorted { $0.reviews != $1.reviews ? $0.reviews > $1.reviews : $0.repo < $1.repo }
}

/// One row of `reviewsPerTask`, for the screen.
public struct RepoReviews: Equatable, Sendable {
    public var repo: String
    public var tasks: Int
    public var reviews: Double
    public init(repo: String, tasks: Int, reviews: Double) { self.repo = repo; self.tasks = tasks; self.reviews = reviews }
}
