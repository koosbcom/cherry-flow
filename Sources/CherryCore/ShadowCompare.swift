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
    /// What the report shows.
    let action: String
    /// What pairing compares: the kind of line and the JSON type of its value, so an act never equals a note with the same words.
    let key: String
    let transition: ShadowTransition
    /// A PR link in the raw line, used to give a card to a `MERGE` that names none.
    let pr: String?
    /// The phase left, for a phase change; two different phase changes from one phase are alternatives of one step.
    let from: String?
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
    let (left, right) = withMergeCards(shadowEvents(node, since: from), shadowEvents(swift, since: from), tick: tick)
    let a = Dictionary(grouping: left, by: \.card), b = Dictionary(grouping: right, by: \.card)
    var hits: [ShadowTransition: Int] = [:], misses: [ShadowTransition: Int] = [:], explainedCount: [ShadowTransition: Int] = [:]
    var divergences: [ShadowDivergence] = [], explained: [ShadowDivergence] = []
    for card in Set(a.keys).union(b.keys).sorted() {
        let items = match(a[card] ?? [], b[card] ?? [], within: tick, since: since)
        let open = items.filter { !$0.matched }
        for (t, n) in hitTicks(items, open: open, tick: tick) { hits[t, default: 0] += n }
        for moment in moments(open, tick: tick) {
            for d in split(moment, card: card) {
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

func shadowEvents(_ data: Data, since: Date?) -> [ShadowEvent] {
    data.split(separator: UInt8(ascii: "\n")).compactMap { line in
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              let t = o["t"] as? String, let at = shadowDate(t) else { return nil }
        if let since, at < since { return nil }
        let card = o["card"] as? String
        if let to = o["to"] as? String {
            let from = o["from"] as? String ?? "-"
            return ShadowEvent(at: at, card: card ?? "-", action: "[phase] \(from) -> \(to)", key: "phase\u{1F}\(from)\u{1F}\(to)",
                               transition: phaseTransition(from: from, to: to), pr: nil, from: from)
        }
        if let act = o["act"] as? String {
            let text = normalized(act)
            return ShadowEvent(at: at, card: card ?? actCard(act) ?? "-", action: text, key: "act\u{1F}" + text,
                               transition: actTransition(text), pr: prLink(act), from: nil)
        }
        // Notes, errors and any other shape: strings normalized first, then serialized with their JSON types.
        let rest = o.filter { !["t", "dry", "card"].contains($0.key) }.mapValues(normalizedJSON)
        let text = rest.sorted { $0.key < $1.key }.map { key, value in "[\(key)] " + ((value as? String) ?? jsonText(value)) }.joined(separator: " ")
        return ShadowEvent(at: at, card: card ?? "-", action: text, key: "other\u{1F}" + jsonText(rest), transition: .other, pr: nil, from: nil)
    }
}

/// A MERGE names only its PR. Within one tick, the card that names the same PR on either side owns it, so both sides agree.
func withMergeCards(_ a: [ShadowEvent], _ b: [ShadowEvent], tick: TimeInterval) -> ([ShadowEvent], [ShadowEvent]) {
    let owners = (a + b).filter { $0.card != "-" && $0.pr != nil }
    func assign(_ events: [ShadowEvent]) -> [ShadowEvent] {
        events.map { e in
            guard e.card == "-", let pr = e.pr else { return e }
            let near = owners.filter { $0.pr == pr && abs($0.at.timeIntervalSince(e.at)) <= tick }
                .min { abs($0.at.timeIntervalSince(e.at)) < abs($1.at.timeIntervalSince(e.at)) }
            var copy = e
            if let near { copy.card = near.card }
            return copy
        }
    }
    return (assign(a), assign(b))
}

private func normalizedJSON(_ value: Any) -> Any {
    if let s = value as? String {
        // A value that is a temp path is one path, spaces and all.
        return s.prefixMatch(of: tempStart) != nil ? "<tmp>" : normalized(s)
    }
    if let list = value as? [Any] { return list.map(normalizedJSON) }
    if let object = value as? [String: Any] { return object.mapValues(normalizedJSON) }
    return value
}

/// JSON with sorted keys and unescaped slashes; a bare string comes back quoted, so "7" and 7 differ.
private func jsonText(_ value: Any) -> String {
    let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
    if let d = try? JSONSerialization.data(withJSONObject: value, options: options) { return String(decoding: d, as: UTF8.self) }
    return "\(value)"
}

nonisolated(unsafe) private let threadPattern = try! Regex(#"thread:[^\s()"',\]]+"#)
nonisolated(unsafe) private let quotedTemp = try! Regex(#""(?:/private)?(?:/var/folders|/tmp)/[^"]*""#)
nonisolated(unsafe) private let singleQuotedTemp = try! Regex(#"'(?:/private)?(?:/var/folders|/tmp)/[^']*'"#)
nonisolated(unsafe) private let bareTemp = try! Regex(#"(?:/private)?(?:/var/folders|/tmp)/[^\s:,)\]"']*"#)
nonisolated(unsafe) private let tempStart = try! Regex(#"(?:/private)?(?:/var/folders|/tmp)/"#)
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
    ("Stage approved by", .stageApproval),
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

/// Largest one-to-one match of two sorted time lists within one tick: earliest with earliest.
private func greedy(_ x: [ShadowEvent], _ y: [ShadowEvent], within tick: TimeInterval) -> (pairs: [Item], x: [ShadowEvent], y: [ShadowEvent]) {
    var pairs: [Item] = [], lx: [ShadowEvent] = [], ly: [ShadowEvent] = []
    var i = 0, j = 0
    while i < x.count || j < y.count {
        guard i < x.count else { ly.append(y[j]); j += 1; continue }
        guard j < y.count else { lx.append(x[i]); i += 1; continue }
        let d = x[i].at.timeIntervalSince(y[j].at)
        if abs(d) <= tick { pairs.append(Item(node: x[i], swift: y[j])); i += 1; j += 1 }
        else if d < 0 { lx.append(x[i]); i += 1 }
        else { ly.append(y[j]); j += 1 }
    }
    return (pairs, lx, ly)
}

/// Pairs events with the same key. Inside the --since window first; only what is left there may pair with an event just
/// before the cut, and events before the cut with no partner inside are dropped.
private func match(_ a: [ShadowEvent], _ b: [ShadowEvent], within tick: TimeInterval, since: Date?) -> [Item] {
    var out: [Item] = []
    let left = Dictionary(grouping: a, by: \.key), right = Dictionary(grouping: b, by: \.key)
    let cut = since ?? .distantPast
    for key in Set(left.keys).union(right.keys) {
        let x = (left[key] ?? []).sorted { $0.at < $1.at }, y = (right[key] ?? []).sorted { $0.at < $1.at }
        let inside = greedy(x.filter { $0.at >= cut }, y.filter { $0.at >= cut }, within: tick)
        let late = greedy(inside.x, y.filter { $0.at < cut }, within: tick)
        let early = greedy(x.filter { $0.at < cut }, inside.y, within: tick)
        out += inside.pairs + late.pairs + early.pairs
        out += late.x.map { Item(node: $0, swift: nil) } + early.y.map { Item(node: nil, swift: $0) }
    }
    return out
}

/// Hits per transition: matched events cut into ticks (gaps over half a tick); a tick counts unless an unmatched event
/// of the same transition sits within half a tick of it.
private func hitTicks(_ items: [Item], open: [Item], tick: TimeInterval) -> [ShadowTransition: Int] {
    var out: [ShadowTransition: Int] = [:]
    let half = tick / 2
    for (t, group) in Dictionary(grouping: items.filter(\.matched), by: \.transition) {
        let misses = open.filter { $0.transition == t }.map(\.at)
        var ticks: [[Date]] = []
        for at in group.map(\.at).sorted() {
            if let last = ticks.last?.last, at.timeIntervalSince(last) <= half { ticks[ticks.count - 1].append(at) } else { ticks.append([at]) }
        }
        out[t] = ticks.filter { dates in
            !misses.contains { $0 >= dates.first!.addingTimeInterval(-half) && $0 <= dates.last!.addingTimeInterval(half) }
        }.count
    }
    return out
}

/// Unmatched events of one card cut where nothing happened for more than a tick.
private func moments(_ items: [Item], tick: TimeInterval) -> [[Item]] {
    var out: [[Item]] = []
    for item in items.sorted(by: { $0.at < $1.at }) {
        if let last = out.last?.last, item.at.timeIntervalSince(last.at) <= tick { out[out.count - 1].append(item) } else { out.append([item]) }
    }
    return out
}

/// One divergence per transition. The only mixing: when the two sides left the same phase for different ones (Node to
/// verifying, Swift to asking), the Swift side's transition joins the Node side's, as in T34. `other` never mixes.
private func split(_ open: [Item], card: String) -> [ShadowDivergence] {
    let nodeSide = open.compactMap(\.node), swiftSide = open.compactMap(\.swift)
    var joins: [ShadowTransition: ShadowTransition] = [:]
    for n in nodeSide where n.from != nil && n.transition != .other {
        for s in swiftSide where s.from == n.from && s.transition != .other && s.transition != n.transition && joins[s.transition] == nil {
            joins[s.transition] = n.transition
        }
    }
    func root(_ t: ShadowTransition) -> ShadowTransition { joins[t] ?? t }
    let kinds = ShadowTransition.allCases.filter { t in (nodeSide + swiftSide).contains { root($0.transition) == t } }
    return kinds.map { t in
        let n = nodeSide.filter { root($0.transition) == t }, s = swiftSide.filter { root($0.transition) == t }
        let first = (n + s).map(\.at).min() ?? .distantPast
        return ShadowDivergence(card: card, tick: first, transition: t, node: n.map(\.action).sorted(), swift: s.map(\.action).sorted(), reason: nil)
    }
}
