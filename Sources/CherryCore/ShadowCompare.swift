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

    /// The 11 rows of the table; `other` never counts for coverage.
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
    /// When the tick started, from the Node side when it acted.
    public let tick: Date
    public let transition: ShadowTransition
    /// The normalized actions of each side in that tick, sorted; empty when that side did nothing.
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
    /// Unexplained divergences.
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
    let card: String
    let action: String
    let transition: ShadowTransition?
    /// Phase changes say the most about which transition a tick was.
    let isPhase: Bool
}

/// `tick` is the dispatcher's poll interval (`pollSeconds`, 30 in config.json).
public func compareShadow(node: Data, swift: Data, known: String, since: Date?, now: Date, tick: TimeInterval = 30) -> ShadowReport {
    let rules = knownDifferences(known)
    var hits: [ShadowTransition: Int] = [:], misses: [ShadowTransition: Int] = [:], explainedCount: [ShadowTransition: Int] = [:]
    var divergences: [ShadowDivergence] = [], explained: [ShadowDivergence] = []
    let a = ticks(shadowEvents(node, since: since), tick: tick), b = ticks(shadowEvents(swift, since: since), tick: tick)
    for card in Set(a.keys).union(b.keys).sorted() {
        for (n, s) in pair(a[card] ?? [], b[card] ?? [], within: tick) {
            let left = n.map { $0.map(\.action).sorted() } ?? [], right = s.map { $0.map(\.action).sorted() } ?? []
            let transition = kind(of: n ?? []) ?? kind(of: s ?? []) ?? .other
            if left == right { hits[transition, default: 0] += 1; continue }
            let start = (n ?? s ?? []).first?.at ?? now
            let reason = rules.first { ($0.card == "*" || $0.card == card) && $0.transition == transition }?.reason
            let d = ShadowDivergence(card: card, tick: start, transition: transition, node: left, swift: right, reason: reason)
            if reason == nil { divergences.append(d); misses[transition, default: 0] += 1 } else { explained.append(d); explainedCount[transition, default: 0] += 1 }
        }
    }
    let rows = ShadowTransition.counted.map { ShadowRow(transition: $0, hits: hits[$0] ?? 0, misses: misses[$0] ?? 0, explained: explainedCount[$0] ?? 0) }
    let uncovered = rows.filter { $0.hits == 0 }.map(\.transition.rawValue)
    let verdict: String
    if divergences.isEmpty && uncovered.isEmpty {
        verdict = "PASS"
    } else if let since, now.timeIntervalSince(since) >= Double(shadowCapDays) * 86_400 {
        verdict = "CAP REACHED (day \(Int(now.timeIntervalSince(since) / 86_400) + 1) of \(shadowCapDays)): Sergio decides"
    } else {
        var parts = uncovered.isEmpty ? [] : [uncovered.joined(separator: ", ")]
        if !divergences.isEmpty { parts.append("\(divergences.count) unexplained divergence\(divergences.count == 1 ? "" : "s")") }
        verdict = "NOT YET: " + parts.joined(separator: "; ")
    }
    let order = { (x: ShadowDivergence, y: ShadowDivergence) in x.tick == y.tick ? x.card < y.card : x.tick < y.tick }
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

// MARK: - Known differences

struct KnownDifference { let card: String; let transition: ShadowTransition; let reason: String }

/// One per line: `<card or *> <transition> <reason>`. Blank lines and `#` comments are skipped, and so is a line naming no transition.
func knownDifferences(_ text: String) -> [KnownDifference] {
    text.split(whereSeparator: \.isNewline).compactMap { raw in
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
        let words = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard words.count >= 2 else { return nil }
        // Transition names have up to two words ("CI wait", "review-loop round"); the longest match wins.
        for n in [2, 1] where words.count > n {
            if let t = ShadowTransition(loose: words[1...n].joined(separator: " ")) {
                return KnownDifference(card: words[0], transition: t, reason: words[(n + 1)...].joined(separator: " "))
            }
        }
        if let t = ShadowTransition(loose: words[1...].joined(separator: " ")) { return KnownDifference(card: words[0], transition: t, reason: "") }
        return nil
    }
}

// MARK: - Reading and normalizing

private struct ShadowLine: Decodable {
    let t: String?, card: String?, from: String?, to: String?, act: String?, note: String?, error: String?
}

func shadowEvents(_ data: Data, since: Date?) -> [ShadowEvent] {
    let decoder = JSONDecoder()
    return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
        guard let e = try? decoder.decode(ShadowLine.self, from: line), let t = e.t, let at = isoDate(t) else { return nil }
        if let since, at < since { return nil }
        if let to = e.to {
            let from = e.from ?? "-"
            return ShadowEvent(at: at, card: e.card ?? "-", action: "phase \(from) -> \(to)", transition: phaseTransition(from: from, to: to), isPhase: true)
        }
        if let act = e.act {
            let text = normalized(act)
            return ShadowEvent(at: at, card: e.card ?? actCard(act) ?? "-", action: text, transition: actTransition(text), isPhase: false)
        }
        if let note = e.note { return ShadowEvent(at: at, card: e.card ?? "-", action: "note " + normalized(note), transition: nil, isPhase: false) }
        if let error = e.error { return ShadowEvent(at: at, card: e.card ?? "-", action: "error " + normalized(error), transition: nil, isPhase: false) }
        // Any other shape (graphify, bin…): its keys and values, minus time and dry.
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { return nil }
        let rest = object.filter { !["t", "dry", "card"].contains($0.key) }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return ShadowEvent(at: at, card: e.card ?? "-", action: normalized(rest.joined(separator: " ")), transition: nil, isPhase: false)
    }
}

nonisolated(unsafe) private let threadPattern = try! Regex(#"thread:[A-Za-z0-9:._-]+"#)
nonisolated(unsafe) private let uuidPattern = try! Regex(#"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#)
nonisolated(unsafe) private let tempPattern = try! Regex(#"(/private)?(/var/folders|/tmp|/private/tmp)/[^\s:,)\]"']*"#)

/// Thread ids and temporary paths differ between two runs of the same decision.
func normalized(_ text: String) -> String {
    text.replacing(threadPattern, with: "thread:<id>").replacing(tempPattern, with: "<tmp>").replacing(uuidPattern, with: "<id>")
}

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

func phaseTransition(from: String, to: String) -> ShadowTransition? {
    switch (from, to) {
    case (_, "starting"), ("starting", "building"): return .builderStart
    case ("verifying", "building"): return .verifyFail
    case ("verifying", "approval"), ("verifying", "done"): return .verifyPass
    case ("approval", "done"), ("ci", "done"): return .merge
    case (_, "deciding"), ("deciding", _): return .decider
    case (_, "asking"), ("asking", _): return .ask
    case (_, "ci"), ("ci", _): return .ciWait
    default: return nil
    }
}

/// First match wins, so the specific comments come before the generic moves.
private let actRules: [(String, ShadowTransition)] = [
    ("MERGE ", .merge), ("PR merged:", .merge), ("Merged https", .merge),
    ("provider ran out", .providerFallback), ("continue ", .providerFallback),
    ("Stage approved", .stageApproval), ("local stage", .stageApproval),
    ("Round ", .reviewLoopRound), ("dropped the remaining findings", .reviewLoopRound), ("Follow-ups (not blocking)", .reviewLoopRound),
    ("Verifier: FAIL", .verifyFail), ("send findings", .verifyFail),
    ("Verifier PASS", .verifyPass),
    ("start decider", .decider), ("settle decider", .decider), ("record decider", .decider), ("decider decision", .decider), ("Decider started", .decider),
    ("Sergio ask:", .ask), ("send answer", .ask), ("send override", .ask), ("Got Sergio's answer", .ask), ("-> Needs", .ask),
    ("start groomer", .groom), ("settle groomer", .groom), ("Ready:", .groom), ("-> Ready", .groom), ("-> To Do", .groom), ("in Open questions", .groom),
    ("start builder", .builderStart), ("Builder started", .builderStart),
    ("PR ready:", .ciWait), ("CI green", .ciWait), ("required CI", .ciWait), ("CI red", .ciWait), ("ci fix", .ciWait), ("start verifier", .ciWait), ("-> Verifying", .ciWait),
    ("-> Done", .merge),
]

func actTransition(_ act: String) -> ShadowTransition? {
    // Only the text after "comment X:" counts for comments, so a card name never matches a rule.
    let body = act.hasPrefix("comment ") ? (act.split(separator: ":", maxSplits: 1).last.map(String.init) ?? act) : act
    return actRules.first { body.contains($0.0) }?.1
}

/// These ride along with a phase change (a round comes with verifying -> building, a stage approval with approval -> done), so they win over it.
private let specific: [ShadowTransition] = [.stageApproval, .reviewLoopRound, .providerFallback, .merge]

/// The transition of one tick: a specific act, else a phase change, else the first event a rule names.
func kind(of events: [ShadowEvent]) -> ShadowTransition? {
    let named = Set(events.filter { !$0.isPhase }.compactMap(\.transition))
    if let t = specific.first(where: named.contains) { return t }
    return events.first { $0.isPhase && $0.transition != nil }?.transition ?? events.lazy.compactMap(\.transition).first
}

// MARK: - Ticks and pairing

/// Each card's events, cut into ticks: a gap over half a tick starts a new one.
func ticks(_ events: [ShadowEvent], tick: TimeInterval) -> [String: [[ShadowEvent]]] {
    var out: [String: [[ShadowEvent]]] = [:]
    for e in events.sorted(by: { $0.at < $1.at }) {
        if var groups = out[e.card], let last = groups.last?.last, e.at.timeIntervalSince(last.at) <= tick / 2 {
            groups[groups.count - 1].append(e)
            out[e.card] = groups
        } else {
            out[e.card, default: []].append([e])
        }
    }
    return out
}

/// Pairs the two sides' ticks in order when they start within one tick of each other; a tick with no partner pairs with nil.
func pair(_ a: [[ShadowEvent]], _ b: [[ShadowEvent]], within tick: TimeInterval) -> [([ShadowEvent]?, [ShadowEvent]?)] {
    var out: [([ShadowEvent]?, [ShadowEvent]?)] = []
    var i = 0, j = 0
    while i < a.count || j < b.count {
        guard i < a.count else { out.append((nil, b[j])); j += 1; continue }
        guard j < b.count else { out.append((a[i], nil)); i += 1; continue }
        let x = a[i][0].at, y = b[j][0].at
        if abs(x.timeIntervalSince(y)) <= tick { out.append((a[i], b[j])); i += 1; j += 1 }
        else if x < y { out.append((a[i], nil)); i += 1 }
        else { out.append((nil, b[j])); j += 1 }
    }
    return out
}
