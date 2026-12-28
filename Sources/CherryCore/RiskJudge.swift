import Foundation

// CF-317: what the AI judge sees, how its answer is checked, and how it combines with the rules' rating.
// The judge gets only the cleaned diff, answers JSON that is validated here, and can only raise the rating.

public let RISK_JUDGE_DIFF_START = "=== UNTRUSTED DIFF START ==="
public let RISK_JUDGE_DIFF_END = "=== UNTRUSTED DIFF END ==="
/// A cleaned diff longer than this is cut and the judge's answer counts as partial.
public let RISK_JUDGE_MAX_DIFF = 60_000
public let RISK_JUDGE_MAX_WHY = 400
public let RISK_JUDGE_MAX_EVIDENCE = 8

/// Scalars a reader cannot see: zero-width and direction marks, bidi overrides, invisible operators,
/// variation selectors, tag characters and the byte-order mark. They can hide text from a human reviewer.
private func isInvisible(_ s: Unicode.Scalar) -> Bool {
    switch s.value {
    case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0xFE00...0xFE0F, 0xE0000...0xE007F, 0xFEFF: return true
    default: return false
    }
}

/// Removes invisible scalars, then HTML comments (an unclosed one runs to the end), so neither can carry
/// hidden instructions. Invisibles go first so they cannot split a comment marker.
func cleanJudgeDiff(_ diff: String) -> String {
    var visible = String.UnicodeScalarView()
    visible.append(contentsOf: diff.unicodeScalars.filter { !isInvisible($0) })
    var text = String(visible)
    var out = ""
    while let open = text.range(of: "<!--") {
        out += text[..<open.lowerBound]
        guard let close = text.range(of: "-->", range: open.upperBound..<text.endIndex) else { text = ""; break }
        text = String(text[close.upperBound...])
    }
    out += text
    // The diff must not be able to close its own fence and speak outside it.
    return out.replacingOccurrences(of: "=== UNTRUSTED DIFF", with: "=== (quoted) UNTRUSTED DIFF")
}

/// The judge's prompt, whether the diff was cut, and the cache key for its answer.
/// Takes no title, body, commits or card text on purpose: only the diff and the rules' signals.
public func riskJudgeInput(diff: String, signals: RiskSignals, provider: String, model: String) -> (prompt: String, partial: Bool, key: String) {
    let clean = cleanJudgeDiff(diff)
    let partial = clean.count > RISK_JUDGE_MAX_DIFF
    let shown = partial ? String(clean.prefix(RISK_JUDGE_MAX_DIFF)) : clean
    let signalsJSON = (try? riskJSONEncoder().encode(signals)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    let prompt = RISK_JUDGE_PROMPT + "\nSignals:\n" + signalsJSON + "\n\n" + RISK_JUDGE_DIFF_START + "\n" + shown + "\n" + RISK_JUDGE_DIFF_END + "\n"
    let key = judgeSHA256Hex([clean, RISK_RULES_VERSION, provider, model].joined(separator: "\n"))
    return (prompt, partial, key)
}

/// Accepts the judge's answer only when it is one JSON object whose enums match. `why` is cut to 400
/// characters; evidence outside the PR's files, or malformed, is dropped and at most 8 are kept.
public func parseJudge(_ text: String, changedFiles: [String]) -> JudgeStatus {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return .failed("empty answer") }
    guard let open = trimmed.firstIndex(of: "{"), let close = trimmed.lastIndex(of: "}"), open < close else {
        return .failed("no JSON object in the answer")
    }
    guard let object = (try? JSONSerialization.jsonObject(with: Data(trimmed[open...close].utf8))) as? [String: Any] else {
        return .failed("answer is not valid JSON")
    }
    guard let radius = (object["blastRadius"] as? String).flatMap(Radius.init(rawValue:)) else {
        return .failed("blastRadius is not small, medium or large")
    }
    guard let door = (object["door"] as? String).flatMap(Door.init(rawValue:)) else {
        return .failed("door is not two-way, hard-to-undo or one-way")
    }
    guard let why = object["why"] as? String else { return .failed("why is missing") }
    let files = Set(changedFiles)
    let evidence = ((object["evidence"] as? [Any]) ?? []).compactMap { item -> JudgeEvidence? in
        guard let e = item as? [String: Any], let file = e["file"] as? String, files.contains(file),
              let line = e["line"] as? Int, let note = e["note"] as? String else { return nil }
        return JudgeEvidence(file: file, line: line, note: note)
    }
    return .ok(JudgeVerdict(blastRadius: radius, door: door, why: String(why.prefix(RISK_JUDGE_MAX_WHY)),
                            evidence: Array(evidence.prefix(RISK_JUDGE_MAX_EVIDENCE))))
}

/// The higher rating on each axis. A judge that is pending, failed or partial leaves the rules' rating.
/// When the judge raises an axis, that axis keeps the rules' reasons and adds the judge's.
public func combineRisk(rule: RiskRating, judge: JudgeStatus) -> RiskRating {
    guard case .ok(let v) = judge else { return rule }
    let raised = "raised by AI judge: \(v.why)"
    var out = rule
    if v.blastRadius > rule.radius.value { out.radius = Rated(v.blastRadius, why: rule.radius.why + [raised]) }
    if v.door > rule.door.value { out.door = Rated(v.door, why: rule.door.why + [raised]) }
    return out
}

/// SHA-256 as lowercase hex. Written out here since CryptoKit is missing on Linux and the package takes no dependencies.
func judgeSHA256Hex(_ text: String) -> String { judgeSHA256Hex(bytes: Array(text.utf8)) }

/// SHA-256 of raw bytes as lowercase hex.
func judgeSHA256Hex(bytes: [UInt8]) -> String {
    let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
    var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    var message = bytes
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
            let t1 = hh &+ (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) &+ ((e & f) ^ (~e & g)) &+ k[i] &+ w[i]
            let t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
            (hh, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
        }
        for (i, v) in [a, b, c, d, e, f, g, hh].enumerated() { h[i] = h[i] &+ v }
    }
    return h.map { v in (0..<4).map { String(format: "%02x", UInt8(truncatingIfNeeded: v >> (24 - UInt32($0) * 8))) }.joined() }.joined()
}
