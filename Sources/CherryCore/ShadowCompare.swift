// Shadow run check: compares the Node dispatcher's events.jsonl with what the Swift one would have done (CF-364).
import Foundation

/// The 11 transitions the shadow run must see right at least once, plus `other` for everything else.
public enum ShadowTransition: String, CaseIterable, Sendable {
    case groom = "groom"
    case builderStart = "builder start"
    case ciWait = "CI wait"
    case verifyPass = "verify PASS"
    case verifyFail = "verify FAIL/send-back"
    case decider = "decider"
    case ask = "ask"
    case merge = "merge"
    case providerFallback = "provider fallback"
    case reviewLoopRound = "review-loop round"
    case stageApproval = "stage approval"
    case other = "other"

    /// The 11 rows of the table; `other` never counts for coverage or for PASS.
    public static let counted: [ShadowTransition] = allCases.filter { $0 != .other }

    /// Accepts the name in any case, with spaces or hyphens ("ci-wait", "verify-fail" too).
    init?(loose text: String) {
        func key(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "-", with: " ") }
        let k = key(text)
        if let hit = Self.allCases.first(where: { key($0.rawValue) == k || key($0.rawValue).hasPrefix(k + "/") }) { self = hit } else { return nil }
    }
}

public struct ShadowDivergence: Equatable, Sendable {
    public let card: String
    /// When the first differing event happened.
    public let tick: Date
    public let transition: ShadowTransition
    /// The normalized actions only one side took around that tick, sorted; empty when that side did nothing.
    public let node: [String]
    public let swift: [String]
    /// The known-differences line that explains it, if any.
    public let reason: String?
}

public struct ShadowRow: Equatable, Sendable {
    public let transition: ShadowTransition
    public let hits: Int
    /// Divergences with no explanation.
    public let misses: Int
    public let explained: Int
}

public struct ShadowReport: Equatable, Sendable {
    public let rows: [ShadowRow]
    /// Unexplained divergences, `other` included.
    public let divergences: [ShadowDivergence]
    public let explained: [ShadowDivergence]
    public let verdict: String
    public var exitStatus: Int32 { divergences.isEmpty ? 0 : 1 }
}

/// Days the shadow run may last before Sergio decides (decision 5).
public let shadowCapDays = 10

/// One line of the log, reduced to what both dispatchers must agree on.
struct ShadowEvent {
    let at: Date
    var card: String
    let action: String
    let transition: ShadowTransition
    /// A PR link in the raw line, used to give a card to a `MERGE` that names none.
    let pr: String?
}

/// A matched pair, or an event only one side has.
private struct Item {
    let node: ShadowEvent?, swift: ShadowEvent?
    var at: Date { (node ?? swift)!.at }
    var transition: ShadowTransition { (node ?? swift)!.transition }
    var matched: Bool { node != nil && swift != nil }
}

/// `tick` is the dispatcher's poll interval (`pollSeconds`, 30 in config.json). Events pair one to one when they carry the same
/// normalized action on the same card within one tick of each other; what is left over is a divergence.
public func compareShadow(node: Data, swift: Data, known: String, since: Date?, now: Date, tick: TimeInterval = 30) -> ShadowReport {
    let rules = knownDifferences(known)
    // Read one tick before --since, so a pair cut in half by it still pairs.
    let from = since?.addingTimeInterval(-tick)
    let a = Dictionary(grouping: shadowEvents(node, since: from, tick: tick), by: \.card)
    let b = Dictionary(grouping: shadowEvents(swift, since: from, tick: tick), by: \.card)
    var hits: [ShadowTransition: Int] = [:], misses: [ShadowTransition: Int] = [:], explainedCount: [ShadowTransition: Int] = [:]
    var divergences: [ShadowDivergence] = [], explained: [ShadowDivergence] = []
    for card in Set(a.keys).union(b.keys).sorted() {
        var items = match(a[card] ?? [], b[card] ?? [], within: tick)
        if let since { items = items.filter { ($0.node?.at ?? .distantPast) >= since || ($0.swift?.at ?? .distantPast) >= since } }
        for moment in moments(items, tick: tick) {
            let open = moment.filter { !$0.matched }
            let openKinds = Set(open.map(\.transition))
            for t in Set(moment.filter(\.matched).map(\.transition)) where !openKinds.contains(t) { hits[t, default: 0] += 1 }
            for d in split(open, card: card) {
                let reason = rules.first { ($0.card == "*" || $0.card == card) && $0.transition == d.transition }?.reason
                let full = ShadowDivergence(card: d.card, tick: d.tick, transition: d.transition, node: d.node, swift: d.swift, reason: reason)
                if reason == nil { divergences.append(full); misses[d.transition, default: 0] += 1 }
                else { explained.append(full); explainedCount[d.transition, default: 0] += 1 }
            }
        }
    }
    let rows = ShadowTransition.counted.map { ShadowRow(transition: $0, hits: hits[$0] ?? 0, misses: misses[$0] ?? 0, explained: explainedCount[$0] ?? 0) }
    let uncovered = rows.filter { $0.hits == 0 }.map(\.transition.rawValue)
    // `other` divergences still exit 1, but never block PASS (decider, 2026-12-17).
    let blocking = divergences.filter { $0.transition != .other }.count
    let verdict: String
    if blocking == 0 && uncovered.isEmpty {
        verdict = "PASS"
    } else if let since, now.timeIntervalSince(since) >= Double(shadowCapDays) * 86_400 {
        verdict = "CAP REACHED (day \(Int(now.timeIntervalSince(since) / 86_400) + 1) of \(shadowCapDays)): Sergio decides"
    } else {
        var parts = uncovered.isEmpty ? [] : [uncovered.joined(separator: ", ")]
        if blocking > 0 { parts.append("\(blocking) unexplained divergence\(blocking == 1 ? "" : "s")") }
        verdict = "NOT YET: " + parts.joined(separator: "; ")
    }
    let order = { (x: ShadowDivergence, y: ShadowDivergence) in x.tick == y.tick ? (x.card, x.transition.rawValue) < (y.card, y.transition.rawValue) : x.tick < y.tick }
    return ShadowReport(rows: rows, divergences: divergences.sorted(by: order), explained: explained.sorted(by: order), verdict: verdict)
}

/// The table, each divergence, the explained ones apart, then the verdict as the last line.
public func renderShadowReport(_ r: ShadowReport) -> String {
    let iso = ISO8601DateFormatter()
    let width = ShadowTransition.counted.map(\.rawValue.count).max() ?? 0
    func pad(_ s: String, _ n: Int) -> String { s + String(repeating: " ", count: max(0, n - s.count)) }
    func side(_ actions: [String]) -> String { actions.isEmpty ? "(nothing)" : actions.joined(separator: " | ") }
    var out = [pad("transition", width) + "  hits  misses  explained"]
    for row in r.rows { out.append(pad(row.transition.rawValue, width) + "  " + pad("\(row.hits)", 4) + "  " + pad("\(row.misses)", 6) + "  \(row.explained)") }
    out.append("")
    out.append("\(r.divergences.count) divergences, \(r.explained.count) explained")
    for d in r.divergences {
        out.append("- \(d.card) at \(iso.string(from: d.tick)), \(d.transition.rawValue)")
        out.append("  node:  \(side(d.node))")
        out.append("  swift: \(side(d.swift))")
    }
    if !r.explained.isEmpty {
        out.append("")
        out.append("Explained:")
        for d in r.explained {
            out.append("- \(d.card) at \(iso.string(from: d.tick)), \(d.transition.rawValue): \(d.reason ?? "")")
            out.append("  node:  \(side(d.node))")
            out.append("  swift: \(side(d.swift))")
        }
    }
    out.append("")
    out.append(r.verdict)
    return out.joined(separator: "\n") + "\n"
}

/// `--since`: ISO 8601 with `Z` or an offset, with or without fractions of a second.
public func shadowDate(_ text: String) -> Date? {
    if let d = isoDate(text) { return d }
    for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
        let f = ISO8601DateFormatter()
        f.formatOptions = options
        if let d = f.date(from: text) { return d }
    }
    return nil
}

// MARK: - Known differences

struct KnownDifference { let card: String; let transition: ShadowTransition; let reason: String }

/// One per line: `<card or *> <transition> <reason>`, any whitespace between them. Blank lines and `#` comments are skipped,
/// and so is a line with no transition or no reason, so it can never hide a divergence unexplained.
func knownDifferences(_ text: String) -> [KnownDifference] {
    text.split(whereSeparator: \.isNewline).compactMap { raw in
        let words = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first, !first.hasPrefix("#") else { return nil }
        // Transition names have up to two words ("CI wait", "review-loop round"); the longest match wins.
        for n in [2, 1] where words.count > n + 1 {
            if let t = ShadowTransition(loose: words[1...n].joined(separator: " ")) {
                return KnownDifference(card: first, transition: t, reason: words[(n + 1)...].joined(separator: " "))
            }
        }
        return nil
    }
}

// MARK: - Reading and normalizing

func shadowEvents(_ data: Data, since: Date?, tick: TimeInterval) -> [ShadowEvent] {
    var events: [ShadowEvent] = data.split(separator: UInt8(ascii: "\n")).compactMap { line in
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              let t = o["t"] as? String, let at = shadowDate(t) else { return nil }
        if let since, at < since { return nil }
        let card = o["card"] as? String
        if let to = o["to"] as? String {
            let from = o["from"] as? String ?? "-"
            return ShadowEvent(at: at, card: card ?? "-", action: "[phase] \(from) -> \(to)", transition: phaseTransition(from: from, to: to), pr: nil)
        }
        if let act = o["act"] as? String {
            let text = normalized(act)
            return ShadowEvent(at: at, card: card ?? actCard(act) ?? "-", action: text, transition: actTransition(text), pr: prLink(act))
        }
        // Notes, errors and any other shape keep their kind, so an act and a note with the same words differ.
        let rest = o.filter { !["t", "dry", "card"].contains($0.key) }.sorted { $0.key < $1.key }
        let text = rest.map { key, value in "[\(key)] " + normalized(jsonText(value)) }.joined(separator: " ")
        return ShadowEvent(at: at, card: card ?? "-", action: text, transition: .other, pr: nil)
    }
    // A MERGE names only its PR; within one tick, the card that names the same PR owns it.
    for i in events.indices where events[i].card == "-" {
        guard let pr = events[i].pr else { continue }
        let owner = events.filter { $0.card != "-" && $0.pr == pr && abs($0.at.timeIntervalSince(events[i].at)) <= tick }
            .min { abs($0.at.timeIntervalSince(events[i].at)) < abs($1.at.timeIntervalSince(events[i].at)) }
        if let owner { events[i].card = owner.card }
    }
    return events
}

private func jsonText(_ value: Any) -> String {
    if let s = value as? String { return s }
    if JSONSerialization.isValidJSONObject(value), let d = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) { return String(decoding: d, as: UTF8.self) }
    return "\(value)"
}

nonisolated(unsafe) private let threadPattern = try! Regex(#"thread:[^\s()"',\]]+"#)
nonisolated(unsafe) private let quotedTemp = try! Regex(#""(?:/private)?(?:/var/folders|/tmp)/[^"]*""#)
nonisolated(unsafe) private let singleQuotedTemp = try! Regex(#"'(?:/private)?(?:/var/folders|/tmp)/[^']*'"#)
nonisolated(unsafe) private let bareTemp = try! Regex(#"(?:/private)?(?:/var/folders|/tmp)/[^\s:,)\]"']*"#)
nonisolated(unsafe) private let prPattern = try! Regex(#"https://github\.com/[^\s/]+/[^\s/]+/pull/\d+"#)

/// Thread ids and temporary paths differ between two runs of the same decision; other ids stay, since they name real targets.
func normalized(_ text: String) -> String {
    text.replacing(threadPattern, with: "thread:<id>")
        .replacing(quotedTemp, with: "\"<tmp>\"").replacing(singleQuotedTemp, with: "'<tmp>'").replacing(bareTemp, with: "<tmp>")
}

func prLink(_ text: String) -> String? { text.firstMatch(of: prPattern).map { String(text[$0.range]) } }

/// The card an act names, in the Node formats ("move X -> P", "start builder X on repo", "comment X: …").
func actCard(_ act: String) -> String? {
    let w = act.split(separator: " ").map(String.init)
    guard let verb = w.first else { return nil }
    func word(_ i: Int) -> String? { i < w.count ? (w[i].hasSuffix(":") ? String(w[i].dropLast()) : w[i]) : nil }
    switch verb {
    case "move", "comment", "label", "continue", "stop": return word(1)
    case "start", "send", "nudge", "retry", "ci", "answer", "rerun", "switch": return word(2)
    case "record", "first-turn": return word(3)
    case "settle", "MERGE": return nil
    default: return w.dropFirst().first { $0.range(of: #"^[A-Z][A-Z0-9]*-\d+:?$"#, options: .regularExpression) != nil }.map { $0.hasSuffix(":") ? String($0.dropLast()) : $0 }
    }
}

func phaseTransition(from: String, to: String) -> ShadowTransition {
    switch (from, to) {
    case (_, "starting"), ("starting", "building"): return .builderStart
    case ("verifying", "building"): return .verifyFail
    case ("verifying", "approval"), ("verifying", "done"): return .verifyPass
    case ("approval", "done"), ("ci", "done"): return .merge
    case (_, "deciding"), ("deciding", _): return .decider
    case (_, "asking"), ("asking", _): return .ask
    case (_, "ci"), ("ci", _): return .ciWait
    default: return .other
    }
}

/// Comment bodies, matched at their start; the first match wins.
private let commentRules: [(String, ShadowTransition)] = [
    ("Ready:", .groom), ("Recorded Sergio's answer in Open questions", .groom),
    ("Builder started:", .builderStart),
    ("PR ready:", .ciWait), ("CI green on", .ciWait), ("No required CI check", .ciWait), ("Required CI red", .ciWait),
    ("Verifier: FAIL", .verifyFail), ("Verifier PASS", .verifyPass),
    ("The decider dropped the remaining findings", .reviewLoopRound), ("Follow-ups (not blocking)", .reviewLoopRound),
    ("decider decision", .decider), ("Decider started on:", .decider),
    ("Sergio ask: Approve the local stage", .stageApproval), ("Stage approved by", .stageApproval),
    ("Sergio ask:", .ask), ("Got Sergio's answer", .ask), ("Sergio's override sent", .ask),
    ("PR merged:", .merge),
    ("The builder's provider ran out", .providerFallback),
]

/// By the act's verb and shape; anything else is `other`.
func actTransition(_ act: String) -> ShadowTransition {
    let w = act.split(separator: " ").map(String.init)
    guard let verb = w.first else { return .other }
    let second = w.count > 1 ? w[1] : ""
    switch verb {
    case "MERGE": return .merge
    case "continue": return w.count >= 4 && w[2] == "on" ? .providerFallback : .other
    case "start", "settle", "record":
        switch (verb, second) {
        case (_, "groomer"): return .groom
        case ("start", "builder"): return .builderStart
        case (_, "decider"): return .decider
        case ("start", "verifier"): return .ciWait
        default: return .other
        }
    case "send":
        switch second { case "answer", "override": return .ask; case "findings": return .verifyFail; default: return .other }
    case "ci": return second == "fix" ? .ciWait : .other
    case "move":
        guard let arrow = act.range(of: " -> ") else { return .other }
        switch String(act[arrow.upperBound...]) {
        case "Ready", "To Do": return .groom
        case "Verifying": return .ciWait
        case "Needs Sergio", "Needs you": return .ask
        case "Done": return .merge
        default: return .other
        }
    case "comment":
        guard let colon = act.firstIndex(of: ":") else { return .other }
        let body = act[act.index(after: colon)...].drop { $0 == " " }
        if body.hasPrefix("Verifier: FAIL"), body.contains("Round ") { return .reviewLoopRound }
        if body.hasPrefix("Verifier PASS"), body.contains(" Merged https://") { return .merge }
        return commentRules.first { body.hasPrefix($0.0) }?.1 ?? .other
    default: return .other
    }
}

// MARK: - Pairing

/// For each action, the earliest Node event pairs with the earliest Swift event within one tick: with one tolerance on sorted
/// times this greedy match is the largest, so a missing tick on one side never steals the partner of the next.
private func match(_ a: [ShadowEvent], _ b: [ShadowEvent], within tick: TimeInterval) -> [Item] {
    var out: [Item] = []
    let left = Dictionary(grouping: a, by: \.action), right = Dictionary(grouping: b, by: \.action)
    for action in Set(left.keys).union(right.keys) {
        let x = (left[action] ?? []).sorted { $0.at < $1.at }, y = (right[action] ?? []).sorted { $0.at < $1.at }
        var i = 0, j = 0
        while i < x.count || j < y.count {
            guard i < x.count else { out.append(Item(node: nil, swift: y[j])); j += 1; continue }
            guard j < y.count else { out.append(Item(node: x[i], swift: nil)); i += 1; continue }
            let d = x[i].at.timeIntervalSince(y[j].at)
            if abs(d) <= tick { out.append(Item(node: x[i], swift: y[j])); i += 1; j += 1 }
            else if d < 0 { out.append(Item(node: x[i], swift: nil)); i += 1 }
            else { out.append(Item(node: nil, swift: y[j])); j += 1 }
        }
    }
    return out
}

/// One card's items cut where nothing happened for more than a tick; each piece counts at most one hit per transition.
private func moments(_ items: [Item], tick: TimeInterval) -> [[Item]] {
    var out: [[Item]] = []
    for item in items.sorted(by: { $0.at < $1.at }) {
        if let last = out.last?.last, item.at.timeIntervalSince(last.at) <= tick { out[out.count - 1].append(item) } else { out.append([item]) }
    }
    return out
}

/// One divergence per transition the Node side got wrong; Swift events of transitions Node did not take join the first,
/// so "Node moved to Verifying, Swift asked" is one divergence.
private func split(_ open: [Item], card: String) -> [ShadowDivergence] {
    guard !open.isEmpty else { return [] }
    let nodeSide = open.compactMap(\.node), swiftSide = open.compactMap(\.swift)
    let order = ShadowTransition.allCases
    let nodeKinds = order.filter { t in nodeSide.contains { $0.transition == t } }
    let kinds = nodeKinds.isEmpty ? order.filter { t in swiftSide.contains { $0.transition == t } } : nodeKinds
    return kinds.enumerated().map { index, t in
        let n = nodeSide.filter { $0.transition == t }
        let s = swiftSide.filter { $0.transition == t || (index == 0 && !kinds.contains($0.transition)) }
        let first = (n + s).map(\.at).min() ?? .distantPast
        return ShadowDivergence(card: card, tick: first, transition: t, node: n.map(\.action).sorted(), swift: s.map(\.action).sorted(), reason: nil)
    }
}
