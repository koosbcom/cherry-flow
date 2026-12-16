import Foundation

// The body of the one risk comment Cherry Flow keeps on a PR. Everything a reviewer needs is above the first
// `<details>`: the door warning, the rated commit and a table whose every row carries its reason.

/// Non-test lines above which review effort reads as over the limit.
public let riskReviewEffortLimit = 400
/// GitHub caps a comment at 65,536 characters; the body stays under this many UTF-8 bytes to keep a margin.
public let riskCommentByteLimit = 60_000

/// How much of the long lists a render keeps. `nil` keeps everything.
private struct RiskCut {
    var items: Int?
    var files: Int?
    var text: Int?
}

/// The comment body for one evaluation, in the repo's language. Above the byte limit the `<details>` lists are cut
/// first, then the file list, then long free text; the marker, heading, warning, rated line and table always stay.
public func renderRiskComment(_ ev: RiskEvaluation, lang: RiskLanguage, ratedAt: Date) -> String {
    let t = RiskText.of(lang)
    var cuts = [RiskCut(), RiskCut(items: 20)]
    for files in [1_000, 500, 200, 100, 50, 20, 0] { cuts.append(RiskCut(items: 20, files: files)) }
    cuts.append(RiskCut(items: 0, files: 0, text: 300))
    var body = ""
    for cut in cuts {
        body = render(ev, t, ratedAt, cut)
        if body.utf8.count <= riskCommentByteLimit { return body }
    }
    return body
}

/// SHA-256 (hex) of a body without its `Rated …` line, so a new rating time alone never edits the comment.
public func riskBodyHash(_ body: String) -> String {
    let prefixes = RiskLanguage.allCases.map { RiskText.of($0).ratedPrefix }
    let kept = body.components(separatedBy: "\n").filter { line in !prefixes.contains { line.hasPrefix($0) } }
    return riskSHA256(Data(kept.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
}

private func render(_ ev: RiskEvaluation, _ t: RiskText, _ ratedAt: Date, _ cut: RiskCut) -> String {
    var out = ["<!-- cherry-flow:risk v1 head=\(ev.head) -->", "", t.heading(t.door(ev.final.door.value), t.radius(ev.final.radius.value)), ""]

    let doorWhy = clip(joined(ev.final.door.why, t), cut.text)
    switch ev.final.door.value {
    case .oneWay: out += ["> [!CAUTION]", "> \(t.oneWayCallout) \(oneLine(doorWhy))", ""]
    case .hardToUndo: out += ["> [!WARNING]", "> \(t.hardToUndoCallout) \(oneLine(doorWhy))", ""]
    case .twoWay: break
    }

    out += [t.rated(String(ev.head.prefix(7)), utcText(ratedAt), ev.mergeReaches.rawValue), ""]

    let judgeWhy: String? = { if case .ok(let v) = ev.judge { return v.why } else { return nil } }()
    let effort = ev.signals.effort
    let rows: [(String, String, String)] = [
        (t.doorLabel, t.door(ev.final.door.value), reasons(ev.final.door, ev.rule.door, judgeWhy, t)),
        (t.radiusLabel, t.radius(ev.final.radius.value), reasons(ev.final.radius, ev.rule.radius, judgeWhy, t)),
        (t.effortLabel, t.effortRating(effort.nonTestLines <= riskReviewEffortLimit),
         t.effortWhy(effort.nonTestLines, effort.files, riskReviewEffortLimit)),
        judgeRow(ev, t),
        (t.autoMergeLabel, t.autoMergeRating(ev.autoMerge), autoMergeWhy(ev.autoMerge, t)),
    ]
    out += [t.tableHeader, "|---|---|---|"]
    out += rows.map { "| \(cell($0.0)) | \(cell($0.1)) | \(cell(clip($0.2, cut.text))) |" }
    out.append("")

    out += details(t.signalsSummary, signalLines(ev, t, cut))
    out += details(t.judgeSummary, judgeLines(ev, t, cut))
    out += details(t.blindSpotsSummary, [t.blindSpotsIntro, ""] + t.blindSpots.map { "- \($0)" })
    return out.joined(separator: "\n")
}

// MARK: - Rows

/// The final rating's reasons. When the AI judge raised it, the rule's reasons stay and the judge's reason follows.
private func reasons<T: Comparable>(_ final: Rated<T>, _ rule: Rated<T>, _ judgeWhy: String?, _ t: RiskText) -> String {
    if final.value > rule.value {
        let raised = judgeWhy.flatMap { $0.isEmpty ? nil : $0 } ?? joined(final.why, t)
        return (rule.why + ["\(t.raisedBy) \(raised)"]).joined(separator: "; ")
    }
    return joined(final.why.isEmpty ? rule.why : final.why, t)
}

private func judgeRow(_ ev: RiskEvaluation, _ t: RiskText) -> (String, String, String) {
    switch ev.judge {
    case .pending: return (t.judgeLabel, t.judgePending, t.judgePendingWhy)
    case .partial: return (t.judgeLabel, t.judgePartial, t.judgePartialWhy)
    case .failed(let reason): return (t.judgeLabel, t.judgeFailed, t.judgeFailedWhy(reason.isEmpty ? t.noReason : reason))
    case .ok(let v):
        let why = v.why.isEmpty ? t.judgeAgreedWhy : v.why
        var raised: [String] = []
        if ev.final.radius.value > ev.rule.radius.value { raised.append(t.raisedRadius(ev.final.radius.value)) }
        if ev.final.door.value > ev.rule.door.value { raised.append(t.raisedDoor(ev.final.door.value)) }
        if !raised.isEmpty { return (t.judgeLabel, t.judgeRaised, t.judgeRaisedWhat(raised.joined(separator: ", "), why)) }
        if v.blastRadius < ev.rule.radius.value || v.door < ev.rule.door.value { return (t.judgeLabel, t.judgeLower, t.judgeLowerWhy(why)) }
        return (t.judgeLabel, t.judgeAgreed, why)
    }
}

private func autoMergeWhy(_ row: AutoMergeRow, _ t: RiskText) -> String {
    switch row {
    case .off: return t.autoMergeOff
    case .eligible(let missing): return t.autoMergeEligible(missing.isEmpty ? t.autoMergeNothingMissing : missing.joined(separator: ", "))
    case .notEligible(let reasons): return t.autoMergeNotEligible(reasons.isEmpty ? t.noReason : reasons.joined(separator: "; "))
    case .merged(let sha): return t.autoMergeMerged(String(sha.prefix(7)))
    case .paused(let pr): return t.autoMergePaused(pr)
    case .notForThisPR(let kind): return t.autoMergeNotForThisPR(t.prKind(kind))
    }
}

// MARK: - Details

private func signalLines(_ ev: RiskEvaluation, _ t: RiskText, _ cut: RiskCut) -> [String] {
    let s = ev.signals
    let groups = [s.hardBlocks, s.destructiveSql, s.renameSql, s.testWeakened, s.suppressionBlock,
                  s.suppressionListed, s.removedResource, s.releaseVersion, s.removedKey, s.schemaRemovals]
    var out: [String] = []
    for (title, items) in zip(t.signalGroups, groups) where !items.isEmpty {
        out += ["**\(title)**", ""] + bullets(items.map { "`\(oneLine($0))`" }, cut.items, t) + [""]
    }
    if out.isEmpty { out += [t.noSignals, ""] }
    out += [t.importers(ev.importers.direct, ev.importers.total, ev.importers.method.rawValue), ""]
    let files = s.kinds.sorted { $0.key < $1.key }.map { "`\(oneLine($0.key))`: \($0.value.rawValue)" }
    if !files.isEmpty { out += ["**\(t.filesHeading(files.count))**", ""] + bullets(files, cut.files, t) }
    return out
}

private func judgeLines(_ ev: RiskEvaluation, _ t: RiskText, _ cut: RiskCut) -> [String] {
    var out = [oneLine(clip(judgeRow(ev, t).2, cut.text)), ""]
    guard case .ok(let v) = ev.judge else { return out }
    out.append("\(t.radiusLabel): \(t.radius(v.blastRadius)) · \(t.doorLabel): \(t.door(v.door))")
    out.append("")
    if v.evidence.isEmpty { return out + [t.noEvidence] }
    return out + bullets(v.evidence.map { "`\(oneLine($0.file)):\($0.line)`: \(oneLine(clip($0.note, cut.text)))" }, cut.items, t)
}

private func details(_ summary: String, _ lines: [String]) -> [String] {
    ["<details>", "<summary>\(summary)</summary>", ""] + lines + ["", "</details>", ""]
}

/// A bullet list kept to `limit` items, with a last line saying how many were left out.
private func bullets(_ items: [String], _ limit: Int?, _ t: RiskText) -> [String] {
    guard let limit, items.count > limit else { return items.map { "- \($0)" } }
    return items.prefix(limit).map { "- \($0)" } + ["- \(t.more(items.count - limit))"]
}

// MARK: - Text

private func joined(_ why: [String], _ t: RiskText) -> String {
    let kept = why.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    return kept.isEmpty ? t.noReason : kept.joined(separator: "; ")
}

private func oneLine(_ s: String) -> String {
    s.split(whereSeparator: \.isNewline).joined(separator: " ")
}

/// A table cell: one line, with pipes escaped so they don't split the row.
private func cell(_ s: String) -> String {
    oneLine(s).replacingOccurrences(of: "|", with: "\\|")
}

private func clip(_ s: String, _ limit: Int?) -> String {
    guard let limit, s.count > limit else { return s }
    return String(s.prefix(limit)) + "…"
}

private func utcText(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
    return f.string(from: d)
}

// MARK: - SHA-256

private let sha256K: [UInt32] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]

/// SHA-256 in plain Swift (FIPS 180-4), the same as CherryStore's `PureSHA256`, which CherryCore cannot import:
/// CryptoKit is missing on Linux, where CherryCore also builds.
func riskSHA256(_ data: Data) -> [UInt8] {
    var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    var message = [UInt8](data)
    let bits = UInt64(message.count) * 8
    message.append(0x80)
    while message.count % 64 != 56 { message.append(0) }
    for i in (0..<8).reversed() { message.append(UInt8(truncatingIfNeeded: bits >> (UInt64(i) * 8))) }
    func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
    var w = [UInt32](repeating: 0, count: 64)
    for chunk in stride(from: 0, to: message.count, by: 64) {
        for i in 0..<16 {
            let j = chunk + i * 4
            w[i] = UInt32(message[j]) << 24 | UInt32(message[j + 1]) << 16 | UInt32(message[j + 2]) << 8 | UInt32(message[j + 3])
        }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
        for i in 0..<64 {
            let t1 = hh &+ (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) &+ ((e & f) ^ (~e & g)) &+ sha256K[i] &+ w[i]
            let t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
            (hh, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
        }
        for (i, v) in [a, b, c, d, e, f, g, hh].enumerated() { h[i] = h[i] &+ v }
    }
    return h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - UInt32($0) * 8)) } }
}
