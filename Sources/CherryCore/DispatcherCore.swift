import Foundation

// Port of the Node dispatcher's lib/core.mjs: pure rules, no I/O. Names follow the Node ones so both can be read side by side.
// What the Node file fixed for named businesses and repos (title patterns, which repos may auto-merge) comes in as parameters here.

public enum RiskLevel: String, Comparable, CaseIterable, Codable, Sendable {
    case a = "A", b = "B", c = "C"
    public static func < (l: RiskLevel, r: RiskLevel) -> Bool { allCases.firstIndex(of: l)! < allCases.firstIndex(of: r)! }
    /// One level riskier, C at most.
    public var bumped: RiskLevel { self == .a ? .b : .c }
}

/// A business a card title can name. With `pattern` its titles match that regex (case-insensitive);
/// without one the title's leading `[Name]` must equal `key`, ignoring case and extra spaces.
public struct DispatcherBusiness: Equatable, Sendable {
    public var key: String
    public var pattern: String?
    public init(_ key: String, pattern: String? = nil) { self.key = key; self.pattern = pattern }
}

/// The repo settings scoreRisk and autoMergeAllowed read.
public struct DispatcherRepoRules: Equatable, Sendable {
    public var level: RiskLevel?
    public var autoMerge: Bool
    public var mergeOnGreen: Bool
    public init(level: RiskLevel? = nil, autoMerge: Bool = false, mergeOnGreen: Bool = false) {
        self.level = level; self.autoMerge = autoMerge; self.mergeOnGreen = mergeOnGreen
    }
}

/// Hard limits on auto-merge, checked at startup and right before every merge.
/// `mergeOnGreenRepos`: the only repos where `mergeOnGreen` counts. `onlyRepos`: for an owner, the only repos of it that may auto-merge.
public struct AutoMergePolicy: Equatable, Sendable {
    public var mergeOnGreenRepos: [String]
    public var onlyRepos: [String: [String]]
    public init(mergeOnGreenRepos: [String] = [], onlyRepos: [String: [String]] = [:]) {
        self.mergeOnGreenRepos = mergeOnGreenRepos; self.onlyRepos = onlyRepos
    }
}

/// The global settings scoreRisk reads: path regexes (case-insensitive) and the size limit.
public struct RiskRules: Equatable, Sendable {
    public var protectedPaths: [String]
    public var testPaths: [String]
    /// 0 or nil means the default, 400, as in the Node config.
    public var maxDiffLines: Int?
    public init(protectedPaths: [String] = [], testPaths: [String] = [], maxDiffLines: Int? = nil) {
        self.protectedPaths = protectedPaths; self.testPaths = testPaths; self.maxDiffLines = maxDiffLines
    }
}

public enum DispatcherCore {
    // MARK: Card lines

    public static func repoOf(_ desc: String) -> String? {
        JSRegex(#"^Repo:\s*([\w.-]+/[\w.-]+)"#, "m").first(desc)?[1]
    }

    public static func businessName(_ s: String) -> String {
        s.jsTrimmed.jsReplaceAll(#"\s+"#, with: " ").lowercased()
    }

    public static func businessOf(_ title: String, businesses: [DispatcherBusiness]) -> String? {
        for b in businesses { if let p = b.pattern, JSRegex(p, "i").test(title) { return b.key } }
        guard let m = JSRegex(#"^\s*\[([^\]\n]+)\]"#).first(title), let raw = m[1] else { return nil }
        let name = businessName(raw)
        return businesses.first { $0.pattern == nil && Array(businessName($0.key).utf16) == Array(name.utf16) }?.key
    }

    // MARK: Agent replies

    public enum BuilderResult: Equatable, Sendable {
        case none
        case pr(url: String)
        case blocked(reason: String, text: String)
        case question(String)
    }

    /// Last RESULT line in a builder reply.
    public static func parseResult(_ text: String) -> BuilderResult {
        guard let l = lines(text).last(where: { JSRegex(#"^\s*\**RESULT:"#, "i").test($0) }) else { return .none }
        let body = l.jsReplace(#"^\s*\**RESULT:\**\s*"#, with: "", flags: "i").jsTrimmed
        if let m = JSRegex(#"^PR\s+(https://github\.com/[\w.-]+/[\w.-]+/pull/\d+)"#, "i").first(body) { return .pr(url: m[1]!) }
        if let m = JSRegex(#"^BLOCKED\s+([a-z-]+)\s*:\s*(.*)$"#, "i").first(body) { return .blocked(reason: m[1]!.lowercased(), text: m[2] ?? "") }
        if let m = JSRegex(#"^QUESTION\s*:\s*(.*)$"#, "i").first(body) { return .question(m[1] ?? "") }
        return .none
    }

    public enum Verdict: Equatable, Sendable {
        case none, ambiguous
        case pass(findings: String)
        case fail(findings: String)
    }

    /// Exactly one VERDICT line in the verifier's final message; findings are everything after it. Two or more: ambiguous.
    public static func parseVerdict(_ text: String) -> Verdict {
        let all = JSRegex(#"^\s*\**VERDICT:\**\s*(PASS|FAIL)\b"#, "im").all(text)
        guard let m = all.first else { return .none }
        if all.count > 1 { return .ambiguous }
        let findings = String(text[m.range.upperBound...]).jsTrimmed
        return m[1]!.uppercased() == "PASS" ? .pass(findings: findings) : .fail(findings: findings)
    }

    public enum Decision: Equatable, Sendable {
        case none
        case decision(String)
        case escalate(String)
    }

    /// Decider output: last "DECISION:" or "ESCALATE:" line; the text runs to the end of the message.
    public static func parseDecision(_ text: String) -> Decision {
        guard let m = JSRegex(#"^\s*\**(DECISION|ESCALATE):\**\s*"#, "im").all(text).last else { return .none }
        let body = String(text[m.range.upperBound...]).jsTrimmed
        if body.isEmpty { return .none }
        return m[1]!.uppercased() == "DECISION" ? .decision(body) : .escalate(body)
    }

    /// "https://github.com/Owner/repo/pull/7" -> "owner/repo"
    public static func prRepo(_ url: String) -> String? {
        JSRegex(#"^https://github\.com/([\w.-]+/[\w.-]+)/pull/\d+"#, "i").first(url)?[1]?.lowercased()
    }

    // MARK: Merge gate

    public static func autoMergeAllowed(_ repo: String, _ rc: DispatcherRepoRules?, policy: AutoMergePolicy) -> Bool {
        let r = repo.lowercased()
        guard let rc else { return false }
        if rc.mergeOnGreen { return policy.mergeOnGreenRepos.contains { $0.lowercased() == r } }
        if !rc.autoMerge || rc.level != .a { return false }
        for (owner, allowed) in policy.onlyRepos where r.hasPrefix(owner.lowercased() + "/") {
            if !allowed.contains(where: { $0.lowercased() == r }) { return false }
        }
        return true
    }

    public enum CIState: String, Equatable, Sendable { case pass, fail, pending, none }

    public static func ciState(_ checks: [PRCheck]) -> CIState {
        if checks.isEmpty { return .none }
        if checks.contains(where: { $0.bucket == "fail" }) { return .fail }
        // A cancelled check (superseded run, outage) is not a code failure: wait for the re-run.
        if checks.contains(where: { $0.bucket == "pending" || $0.bucket == "cancel" }) { return .pending }
        if !checks.contains(where: { $0.bucket == "pass" }) { return .none } // all skipped is not green
        return .pass
    }

    public static func bump(_ l: RiskLevel) -> RiskLevel { l.bumped }
    public static func maxLevel(_ a: RiskLevel, _ b: RiskLevel) -> RiskLevel { a >= b ? a : b }

    public struct RiskScore: Equatable, Sendable {
        public var level: RiskLevel
        public var reasons: [String]
        public var autoMerge: Bool
    }

    /// Deterministic risk level for a PR. The level only goes up from the repo's base level.
    public static func scoreRisk(_ pr: PRInfo, _ rc: DispatcherRepoRules, _ cfg: RiskRules, repo: String = "", policy: AutoMergePolicy) -> RiskScore {
        var level = rc.level ?? .c
        var reasons: [String] = []
        let files = pr.files.map(\.path)
        // A protected pattern that does not compile protects every path, so a bad setting never opens auto-merge.
        let prot = cfg.protectedPaths.map { JSRegex($0, "i") }
        let hits = files.filter { f in prot.contains { !$0.valid || $0.test(f) } }
        if !hits.isEmpty { level = level.bumped; reasons.append("protected paths: \(hits.prefix(5).joined(separator: ", "))") }
        if pr.changedFiles >= 100 || files.count >= 100 { level = .c; reasons.append("100+ files: file list may be truncated") }
        // Size counts non-test code only; falls back to the PR total when per-file counts are missing.
        let tests = cfg.testPaths.map { JSRegex($0, "i") }.filter(\.valid) // a test pattern that does not compile marks nothing as test
        let perFile = pr.files.allSatisfy { $0.additions != nil }
        let size = perFile
            ? pr.files.filter { f in !tests.contains { $0.test(f.path) } }.reduce(0) { $0 + ($1.additions ?? 0) + ($1.deletions ?? 0) }
            : pr.additions + pr.deletions
        let limit = cfg.maxDiffLines.flatMap { $0 == 0 ? nil : $0 } ?? 400
        if size > limit { level = level.bumped; reasons.append("non-test diff \(size) lines > \(limit)") }
        var rules = rc; rules.level = level
        let autoMerge = (level == .a || rc.mergeOnGreen) && autoMergeAllowed(repo.isEmpty ? "unknown/unknown" : repo, rules, policy: policy)
        return RiskScore(level: level, reasons: reasons, autoMerge: autoMerge)
    }

    // MARK: Comments and threads

    /// Comments written by a person (not a signed bot comment such as "Dispatcher | …"), newer than `since`, oldest first.
    public static func humanComments(_ comments: [CardComment], since: Date) -> [CardComment] {
        let signed = JSRegex(#"^\s*[^|\n]{2,40} \|"#)
        return comments.filter { $0.date > since && !signed.test($0.text) }.sorted { $0.date < $1.date }
    }

    public static func fill(_ template: String, _ vars: [String: String]) -> String {
        JSRegex(#"\{\{(\w+)\}\}"#).replace(template) { vars[$0[1]!] ?? "" }
    }

    /// The thread's run finished after `since`.
    public static func threadFinished(_ st: T3Status?, since: Date) -> Bool {
        if case .finished(let at?)? = st { return at > since }
        return false
    }

    public static func isLimit(_ st: T3Status?) -> Bool {
        switch st {
        case .limit?: return true
        case .failed(let e)?: return JSRegex("limit", "i").test(e)
        default: return false
        }
    }

    // MARK: Questions, dependencies, access

    public struct OpenQuestion: Equatable, Sendable {
        public var line: String
        public var question: String
        public var defaultAnswer: String?
        public var worker: Bool
        public var sign: Bool = false
    }

    /// "- [NEEDS CLARIFICATION: <question> — default: <d> — owner: <o>]" lines, in order.
    public static func openQuestions(_ desc: String) -> [OpenQuestion] {
        desc.components(separatedBy: "\n").compactMap { line in
            guard let m = JSRegex(#"^\s*[-*]\s*\[NEEDS CLARIFICATION:\s*(.*)\]\s*$"#).first(line) else { return nil }
            let body = (m[1] ?? "").jsTrimmed
            let d = JSRegex(#"^(.*?)\s+—\s+default:\s+(.*?)(?:\s+—\s+owner:.*)?$"#).first(body)
            let q = (d.map { $0[1] ?? "" } ?? body.jsReplace(#"\s+—\s+owner:.*$"#, with: "")).jsTrimmed
            return OpenQuestion(line: line, question: q, defaultAnswer: d?[2]?.jsTrimmed,
                                worker: JSRegex(#"\b(worker|no brief names|none assigned)\b"#, "i").test(body))
        }
    }

    /// Cards named in the "Depends on:" line: an 8-character legacy short id ("U5 aB3dE5fG merged") or a CF id ("U6 CF-201 merged"). "none": [].
    public static func depsOf(_ desc: String) -> [String] {
        let line = JSRegex(#"^Depends on:(.*)$"#, "m").first(desc)?[1] ?? ""
        if JSRegex(#"^\s*none\b"#, "i").test(line) { return [] }
        var out: [String] = []
        for m in JSRegex(#"\b[A-Z]\d+[a-z]?\s+(CF-\d+|[A-Za-z0-9]{8})\b"#).all(line) where !out.contains(m[1]!) { out.append(m[1]!) }
        return out
    }

    /// "Existing PR: https://github.com/o/r/pull/N", for cards that already have a PR to continue.
    public static func existingPr(_ desc: String) -> String? {
        JSRegex(#"^\s*Existing PR:\s*(https://github\.com/[\w.-]+/[\w.-]+/pull/\d+)"#, "im").first(desc)?[1]
    }

    public struct GroomAnswer: Equatable, Sendable {
        public var escalate: Bool
        public var text: String
    }

    /// Groomer output: "Q<n>: <decision>" or "Q<n>: ESCALATE <reason>" lines after the last "DECISIONS:" line. Nil unless Q1…Qn all answered.
    public static func parseGroom(_ text: String, _ n: Int = 0) -> [Int: GroomAnswer]? {
        guard let start = JSRegex(#"^\s*\**DECISIONS:\**\s*$"#, "im").first(text) else { return nil }
        var out: [Int: GroomAnswer] = [:]
        for m in JSRegex(#"^\s*[-*]?\s*Q(\d+):\s*(.+)$"#, "im").all(String(text[start.range.lowerBound...])) {
            guard let k = Int(m[1]!) else { continue } // an index past Int.max can never be one of Q1…Qn
            let v = m[2]!.jsTrimmed
            out[k] = JSRegex(#"^ESCALATE\b"#, "i").test(v)
                ? GroomAnswer(escalate: true, text: v.jsReplace(#"^ESCALATE\b[:\s]*"#, with: "", flags: "i"))
                : GroomAnswer(escalate: false, text: v)
        }
        if n > 0, (1...n).contains(where: { out[$0] == nil }) { return nil }
        return out
    }

    public struct WaitCondition: Equatable, Sendable {
        public var pr: String
        /// "merged" or "approved".
        public var needs: String
        public var by: String?
    }

    /// What a dependency block waits on, when the dispatcher can check it itself: "PR <url> merged" or "PR <url> approved by <login>"
    /// ("#N" counts in the card's repo). Nil when it is not checkable.
    public static func waitCondition(_ text: String, repo: String = "") -> WaitCondition? {
        var url = JSRegex(#"https://github\.com/[\w.-]+/[\w.-]+/pull/\d+"#).first(text)?[0]
        if url == nil, !repo.isEmpty, let m = JSRegex(#"(?:PR\s*#?|#)(\d+)\b"#, "i").first(text) { url = "https://github.com/\(repo)/pull/\(m[1]!)" }
        guard let url else { return nil }
        if let by = JSRegex(#"approv\w*\b[^.\n]{0,60}?\b(?:by|as|from)\s+@?([A-Za-z0-9][\w-]*)"#, "i").first(text) {
            return WaitCondition(pr: url, needs: "approved", by: by[1])
        }
        return WaitCondition(pr: url, needs: "merged", by: nil)
    }

    /// The builder's "CARD NOTE:" block (everything after that line, up to the RESULT line): the dispatcher posts it on the card.
    public static func cardNote(_ text: String) -> String? {
        guard let m = JSRegex(#"^\s*\**CARD NOTE:\**"#, "im").first(text) else { return nil }
        let rest = String(text[m.range.lowerBound...]).jsReplace(#"^\s*\**CARD NOTE:\**\s*"#, with: "", flags: "i")
        let body = JSRegex(#"^\s*\**RESULT:"#, "im").split(rest)[0].jsTrimmed
        return body.isEmpty ? nil : body
    }

    /// "Needs access: aws profile `name`, Keychain `name/account`". Names only, never values.
    public static func accessNeeds(_ desc: String) -> [AccessNeed] {
        let line = JSRegex(#"^\s*Needs access:(.*)$"#, "im").first(desc)?[1] ?? ""
        if line.jsTrimmed.isEmpty || JSRegex(#"^\s*none\b"#, "i").test(line) { return [] }
        return JSRegex(#"(aws profile|keychain)\s+`([^`]+)`"#, "i").all(line).map { m in
            if JSRegex("aws", "i").test(m[1]!) { return .aws(m[2]!) }
            let parts = m[2]!.components(separatedBy: "/")
            return .keychain(parts[0], account: parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil)
        }
    }

    /// Acceptance-criterion lines that need an owner's signature after the build. Each becomes a readiness question.
    /// `owners`: names that, followed by posts/confirms/approves/signs/gives, also ask for a signature.
    public static func signQuestions(_ desc: String, owners: [String] = []) -> [OpenQuestion] {
        let named = owners.isEmpty ? "" : "|(?:" + owners.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + ") (posts|confirms|approves|signs|gives)"
        let sign = JSRegex(#"\b(signed|sign-?off|signs off|owner readback|readback from (the )?owner"# + named + #")\b"#, "i")
        return desc.components(separatedBy: "\n").filter {
            JSRegex(#"^\s*[-*]\s+"#).test($0) && sign.test($0) && !JSRegex(#"^\s*[-*]\s*(Decided|Resolved)\b"#).test($0) && !$0.contains("NEEDS CLARIFICATION")
        }.map { line in
            let ac = line.jsReplace(#"^\s*[-*]\s*(\[[ xX]\]\s*)?"#, with: "").jsTrimmed.jsSlice(300)
            return OpenQuestion(line: line, question: "This acceptance criterion needs an owner signature after the build: \"\(ac)\". Rewrite it as evidence the verifier can check (a test, log, PR state or diff); ESCALATE only if a human must decide something before the build", defaultAnswer: nil, worker: false, sign: true)
        }
    }

    public struct CIAction: Equatable, Sendable {
        /// rerun, rescope, discard or fix.
        public var kind: String
        public var text: String
    }

    /// Decider answer for a card whose CI stayed red: "RERUN: why", "RESCOPE: …", "DISCARD: why", or a plain fix instruction.
    public static func ciAction(_ text: String) -> CIAction {
        if let m = JSRegex(#"^\s*(RERUN|RESCOPE|DISCARD)\b[:\s-]*([\s\S]*)$"#, "i").first(text) {
            return CIAction(kind: m[1]!.lowercased(), text: (m[2] ?? "").jsTrimmed)
        }
        return CIAction(kind: "fix", text: text.jsTrimmed)
    }

    /// Whole weekdays (Mon-Fri) between two instants, in UTC.
    public static func businessDaysBetween(_ a: Date, _ b: Date) -> Int {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        var d = cal.date(bySettingHour: 12, minute: 0, second: 0, of: a)!
        var n = 0
        while true {
            d = cal.date(byAdding: .day, value: 1, to: d)!
            if d > b { break }
            let w = cal.component(.weekday, from: d)
            if w != 1 && w != 7 { n += 1 }
        }
        return n
    }

    // MARK: Review loops that converge

    public struct Finding: Equatable, Sendable {
        public var text: String
        public var file: String?
    }

    static let followups = JSRegex(#"^[\s#*_]*follow[ -]?ups?\b"#, "i")
    static func fileOf(_ text: String) -> String? {
        JSRegex(#"`?([\w./-]*\w\.[A-Za-z][A-Za-z0-9]{0,5})(?::\d+)?`?"#).first(text.jsSlice(160))?[1]
    }

    /// Numbered findings before any "Follow-ups" heading. The first may start at any number; then each must be the next one,
    /// so a list inside a finding stays part of it.
    public static func parseNumbered(_ text: String) -> [Finding] {
        var items: [[String]] = []
        var last = 0
        let item = JSRegex(#"^\s{0,3}(\d{1,3})[.)]\s+(.*)$"#)
        for line in lines(text) {
            if followups.test(line) { break }
            if let m = item.first(line), items.isEmpty || Int(m[1]!)! == last + 1 { items.append([m[2] ?? ""]); last = Int(m[1]!)! }
            else if !items.isEmpty { items[items.count - 1].append(line) }
        }
        return items.map { l in
            let t = l.joined(separator: "\n").jsTrimmed
            return Finding(text: t, file: fileOf(t))
        }
    }

    public struct Mark: Equatable, Sendable {
        /// fixed, open or withdrawn.
        public var status: String
        public var why: String
    }

    public struct Recheck: Equatable, Sendable {
        public var marks: [String: Mark]
        public var fresh: [Finding]
        public var followups: String
    }

    /// A re-review: "F<n>: FIXED|OPEN|WITHDRAWN <why>" marks for earlier findings, numbered new findings, and the follow-ups text.
    public static func parseRecheck(_ text: String) -> Recheck {
        let mark = JSRegex(#"^\s*(?:\d{1,3}[.)]\s*)?[-*]?\s*\**(F\d+)\**\s*[:—–-]\s*\**(FIXED|OPEN|WITHDRAWN)\**\s*[:—–-]?\s*(.*)$"#, "i")
        var marks: [String: Mark] = [:], rest: [String] = []
        let all = lines(text)
        let fu = all.firstIndex { followups.test($0) }
        for line in fu.map({ Array(all[..<$0]) }) ?? all {
            if let m = mark.first(line) {
                let why = (m[3] ?? "").jsTrimmed.jsReplace(#"^[.:;,—–-]+\s*"#, with: "")
                marks[m[1]!.uppercased()] = Mark(status: m[2]!.lowercased(), why: why)
            } else { rest.append(line) }
        }
        let follow = fu.map { all[($0 + 1)...].joined(separator: "\n").jsTrimmed } ?? ""
        return Recheck(marks: marks, fresh: parseNumbered(rest.joined(separator: "\n")), followups: follow)
    }

    public struct Reply: Equatable, Sendable {
        /// fixed or dispute.
        public var kind: String
        public var why: String
    }

    /// The builder's "F<n>: FIXED" / "F<n>: DISPUTE <why>" lines.
    public static func parseReplies(_ text: String) -> [String: Reply] {
        var out: [String: Reply] = [:]
        for m in JSRegex(#"^[ \t]*[-*]?[ \t]*\**(F\d+)\**[ \t]*[:—–-][ \t]*\**(FIXED|DISPUTED?)\**[ \t]*[:—–-]?[ \t]*(.*)$"#, "im").all(text) {
            out[m[1]!.uppercased()] = Reply(kind: m[2]!.lowercased() == "fixed" ? "fixed" : "dispute", why: (m[3] ?? "").jsTrimmed)
        }
        return out
    }

    public struct Rulings: Equatable, Sendable {
        public var drop: [(id: String, why: String)]
        public var keep: [String]
        public static func == (l: Rulings, r: Rulings) -> Bool {
            l.keep == r.keep && l.drop.map(\.id) == r.drop.map(\.id) && l.drop.map(\.why) == r.drop.map(\.why)
        }
    }

    /// The decider's "DROP F<n>: why" and "KEEP F<n>" lines.
    public static func parseRulings(_ text: String) -> Rulings {
        var out = Rulings(drop: [], keep: [])
        for m in JSRegex(#"^[ \t]*[-*]?[ \t]*\**(DROP|KEEP)\**[ \t]+(F\d+)\b[ \t]*[:—–-]?[ \t]*(.*)$"#, "im").all(text) {
            let id = m[2]!.uppercased()
            if m[1]!.uppercased() == "DROP" { out.drop.append((id, (m[3] ?? "").jsTrimmed)) } else { out.keep.append(id) }
        }
        return out
    }

    /// Ids the owner drops in plain words: "drop F4, F5 and F7; keep F6" -> F4, F5, F7.
    public static func dropIds(_ text: String) -> [String] {
        var ids: [String] = []
        for m in JSRegex(#"\bdrop\b([^.;\n]*)"#, "i").all(text) {
            let part = JSRegex(#"\bkeep\b"#, "i").split(m[1] ?? "")[0]
            for id in JSRegex(#"\bF(\d+)\b"#, "i").all(part) { let v = "F" + id[1]!; if !ids.contains(v) { ids.append(v) } }
        }
        return ids
    }

    public struct LedgerEntry: Equatable, Sendable {
        public var id: String
        /// fixed, withdrawn, dropped, disputed or open.
        public var status: String
        public var round: Int
        public init(id: String, status: String, round: Int) { self.id = id; self.status = status; self.round = round }
    }

    static func idRanges(_ ids: [String]) -> String {
        // Numeric order; an id too large for Int sorts after the others and never joins a range.
        let n = ids.map { (id: $0, n: Int($0.dropFirst())) }.sorted { a, b in
            switch (a.n, b.n) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.id.count != b.id.count ? a.id.count < b.id.count : a.id < b.id
            }
        }
        func name(_ e: (id: String, n: Int?)) -> String { e.n.map { "F\($0)" } ?? e.id }
        var out: [String] = [], i = 0
        while i < n.count {
            var j = i
            while j + 1 < n.count, let a = n[j].n, let b = n[j + 1].n, a < Int.max, b == a + 1 { j += 1 }
            out.append(j > i ? "\(name(n[i]))–\(name(n[j]))" : name(n[i]))
            i = j + 1
        }
        return out.joined(separator: ", ")
    }

    /// "Round 3: F1–F2 fixed, F3 open, F4 new (drift)."
    public static func ledgerLine(_ ledger: [LedgerEntry], round: Int = 1, drift: Bool = false) -> String {
        let groups: [(String, (LedgerEntry) -> Bool)] = [
            ("fixed", { $0.status == "fixed" }), ("withdrawn", { $0.status == "withdrawn" }), ("dropped", { $0.status == "dropped" }),
            ("disputed", { $0.status == "disputed" }), ("open", { $0.status == "open" && $0.round != round }), ("new", { $0.status == "open" && $0.round == round }),
        ]
        let parts = groups.compactMap { name, pick -> String? in
            let ids = ledger.filter(pick).map(\.id)
            return ids.isEmpty ? nil : "\(idRanges(ids)) \(name)"
        }
        return "Round \(round): \(parts.isEmpty ? "no findings" : parts.joined(separator: ", "))\(drift ? " (drift)" : "")."
    }

    // MARK: Feature branches and stages

    public static func baseOf(_ desc: String) -> String? { JSRegex(#"^Base:\s*(feature/[\w./-]+)\s*$"#, "m").first(desc)?[1] }
    public static func promoteOf(_ desc: String) -> String? { JSRegex(#"^Promote:\s*(feature/[\w./-]+)\s*$"#, "m").first(desc)?[1] }
    public static func stageOf(_ desc: String) -> String? { JSRegex(#"^Stage:\s*(local|dev|prod)\s*$"#, "m").first(desc)?[1] }
    public static func topicOf(_ desc: String) -> String {
        (JSRegex(#"^Topic:\s*(.+?)\s*$"#, "m").first(desc)?[1] ?? "").jsTrimmed
    }

    /// The last RESULT line says the stage is ready for the owner.
    public static func stageReady(_ text: String) -> Bool {
        guard let l = lines(text).last(where: { JSRegex(#"^\s*\**RESULT:"#, "i").test($0) }) else { return false }
        return JSRegex(#"^\s*\**RESULT:\**\s*STAGE READY\b"#, "i").test(l)
    }

    public enum StageAnswer: Equatable, Sendable {
        case approve(pins: [String])
        case ship(reason: String, pins: [String])
        case reject(String)
    }

    static let pin = JSRegex(#"^[\w.-]+/[\w.-]+@[0-9a-f]{7,40}$"#, "i")
    static func pins(after heading: String, in text: String) -> [String] {
        let parts = JSRegex(heading, "im").split(text)
        let after = parts.count > 1 ? parts[1] : ""
        return lines(after).map { $0.jsTrimmed }.filter { pin.test($0) }
    }
    static func reject(_ t: String) -> StageAnswer? {
        JSRegex(#"^reject\s*:\s*([\s\S]+)$"#, "i").first(t).map { .reject($0[1]!.jsTrimmed.jsSlice(1500)) }
    }

    /// The owner's answer on a stage card: approve (with the pins Cherry Flow adds) or reject with what is wrong.
    public static func stageAnswer(_ text: String) -> StageAnswer? {
        let t = text.jsTrimmed
        if JSRegex(#"^approve\b"#, "i").test(t) { return .approve(pins: pins(after: #"^\s*Approved pins:\s*$"#, in: t)) }
        return reject(t)
    }

    /// The owner's choice when prod would ship other commits than approved: "ship anyway: <reason>" then "Ship pins:", or "reject: …".
    public static func pinsAnswer(_ text: String) -> StageAnswer? {
        let t = text.jsTrimmed
        if let ship = JSRegex(#"^ship anyway\s*:\s*([^\n]*)"#, "i").first(t) {
            return .ship(reason: (ship[1] ?? "").jsTrimmed.jsSlice(500), pins: pins(after: #"^\s*Ship pins:\s*$"#, in: t))
        }
        return reject(t)
    }

    /// `Would ship: owner/repo@sha` lines a prod stage agent writes when the commits it would deploy are not the approved pins.
    public static func wouldShip(_ text: String) -> [String] {
        lines(text).compactMap { JSRegex(#"^\s*[-*]?\s*Would ship:\s*(\S+@[0-9a-f]{7,40})\s*$"#, "i").first($0)?[1] }
    }

    /// `Pinned: owner/repo@sha` lines of a stage note.
    public static func pinnedIn(_ text: String) -> [String] {
        lines(text).compactMap { JSRegex(#"^\s*[-*]?\s*Pinned:\s*(\S+@[0-9a-f]{7,40})\s*$"#, "i").first($0)?[1] }
    }

    /// Same commits per repo: a 7-character sha matches the full one it starts.
    public static func samePins(_ a: [String], _ b: [String]) -> Bool {
        func map(_ l: [String]) -> [String: String] {
            var out: [String: String] = [:]
            for p in l { let parts = p.components(separatedBy: "@"); out[parts[0].lowercased()] = (parts.count > 1 ? parts[1] : "").lowercased() }
            return out
        }
        let x = map(a), y = map(b)
        if x.count != y.count { return false }
        for (r, sha) in x {
            guard let o = y[r], o.hasPrefix(sha) || sha.hasPrefix(o), min(o.count, sha.count) >= 7 else { return false }
        }
        return true
    }

    public static func expandHome(_ p: String, home: String = ProcessInfo.processInfo.environment["HOME"] ?? "") -> String {
        p.hasPrefix("~/") ? home + p.dropFirst() : p
    }

    /// Lines split the way JavaScript's `split(/\r?\n/)` does.
    static func lines(_ s: String) -> [String] {
        s.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    }
}

// MARK: - Regex with JavaScript semantics

/// A JavaScript regex (no `u` flag) run on NSRegularExpression, which uses ICU. The pattern is rewritten so it means what it means
/// in JavaScript: `\d`, `\w` and `\b` are ASCII, `\s` and `.` use JavaScript's space and line-break sets, `^` and `$` follow the `m` flag,
/// `[]` matches nothing, and `i` folds case the way JavaScript does. A pattern that still does not compile never matches and
/// leaves `valid` false: nothing here stops the process.
struct JSRegex: @unchecked Sendable {
    struct Match {
        let groups: [String?]
        let range: Range<String.Index>
        subscript(_ i: Int) -> String? { i < groups.count ? groups[i] : nil }
    }

    let re: NSRegularExpression
    let valid: Bool

    init(_ pattern: String, _ flags: String = "") {
        let icu = Self.translate(pattern, ignoreCase: flags.contains("i"), multiline: flags.contains("m"))
        if let re = try? NSRegularExpression(pattern: icu) { self.re = re; valid = true }
        else { re = try! NSRegularExpression(pattern: "(?!)"); valid = false }
    }

    // JavaScript's WhiteSpace and LineTerminator characters, as ICU set members.
    static let spaces = #"\t\n\x{0B}\f\r \x{A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}\x{FEFF}"#
    static let breaks = #"\n\r\x{2028}\x{2029}"#
    static let word = "A-Za-z0-9_"
    static let boundary = "(?:(?<=[\(word)])(?![\(word)])|(?<![\(word)])(?=[\(word)]))"
    static let notBoundary = "(?:(?<=[\(word)])(?=[\(word)])|(?<![\(word)])(?![\(word)]))"

    /// The characters JavaScript's `i` flag lets `c` match: its simple upper case, and what upper-cases to the same.
    static func caseVariants(_ c: Unicode.Scalar) -> [Unicode.Scalar] {
        func canon(_ s: Unicode.Scalar) -> Unicode.Scalar {
            let u = String(s).uppercased().unicodeScalars
            guard u.count == 1, let x = u.first else { return s }
            return s.value >= 128 && x.value < 128 ? s : x
        }
        let target = canon(c)
        var out: [Unicode.Scalar] = [c]
        for cand in [target] + String(target).lowercased().unicodeScalars + String(c).lowercased().unicodeScalars
        where !out.contains(cand) && canon(cand) == target { out.append(cand) }
        return out
    }

    static func lit(_ c: Unicode.Scalar, inClass: Bool) -> String {
        let special: Set<Character> = inClass ? ["\\", "[", "]", "&", "^", "$", "{", "}", "-"] : ["\\", "[", "]", "(", ")", "{", "}", "^", "$", ".", "|", "?", "*", "+", "/"]
        if c.value < 32 || c.value > 126 { return String(format: "\\x{%X}", c.value) }
        return special.contains(Character(c)) ? "\\" + String(c) : String(c)
    }

    static func translate(_ p: String, ignoreCase: Bool, multiline: Bool) -> String {
        let s = Array(p.unicodeScalars)
        var out = "", i = 0
        func folded(_ c: Unicode.Scalar, inClass: Bool) -> String {
            let v = ignoreCase ? caseVariants(c) : [c]
            if v.count == 1 { return lit(c, inClass: inClass) }
            let body = v.map { lit($0, inClass: true) }.joined()
            return inClass ? body : "[\(body)]"
        }
        while i < s.count {
            let c = s[i]
            switch c {
            case "\\" where i + 1 < s.count:
                let e = s[i + 1]; i += 2
                switch e {
                case "d": out += "[0-9]"
                case "D": out += "[^0-9]"
                case "w": out += "[\(word)]"
                case "W": out += "[^\(word)]"
                case "s": out += "[\(spaces)]"
                case "S": out += "[^\(spaces)]"
                case "b": out += boundary
                case "B": out += notBoundary
                default:
                    if e.properties.isAlphabetic || ("0"..."9").contains(e) { out += "\\" + String(e) } // \n, \x41, A, \1 …
                    else { out += folded(e, inClass: false) }
                }
            case "[":
                i += 1
                var negate = false
                if i < s.count, s[i] == "^" { negate = true; i += 1 }
                if i < s.count, s[i] == "]" { i += 1; out += negate ? #"[\x{0}-\x{10FFFF}]"# : "(?!)"; continue } // [] and [^]
                var body = ""
                while i < s.count, s[i] != "]" {
                    var atom: Unicode.Scalar?
                    if s[i] == "\\", i + 1 < s.count {
                        let e = s[i + 1]; i += 2
                        switch e {
                        case "d": body += "0-9"
                        case "D": body += "[^0-9]"
                        case "w": body += word
                        case "W": body += "[^\(word)]"
                        case "s": body += spaces
                        case "S": body += "[^\(spaces)]"
                        case "b": body += #"\x{8}"#
                        default:
                            if e.properties.isAlphabetic || ("0"..."9").contains(e) { body += "\\" + String(e) } else { atom = e }
                        }
                    } else { atom = s[i]; i += 1 }
                    guard let a = atom else { continue }
                    // A range a-b of plain characters.
                    if i + 1 < s.count, s[i] == "-", s[i + 1] != "]", s[i + 1] != "\\", s[i + 1].value >= a.value {
                        let b = s[i + 1]; i += 2
                        body += lit(a, inClass: true) + "-" + lit(b, inClass: true)
                        if ignoreCase, b.value - a.value <= 2000 {
                            var extra: [Unicode.Scalar] = []
                            for v in a.value...b.value { if let u = Unicode.Scalar(v) { for x in caseVariants(u) where !(a.value...b.value).contains(x.value) && !extra.contains(x) { extra.append(x) } } }
                            body += extra.map { lit($0, inClass: true) }.joined()
                        }
                    } else {
                        body += folded(a, inClass: true)
                    }
                }
                i += 1 // the closing ]
                out += "[" + (negate ? "^" : "") + body + "]"
            case "{":
                // A quantifier stays; any other brace is a literal, as in JavaScript.
                let rest = String(String.UnicodeScalarView(s[i...]))
                if let r = rest.range(of: #"^\{[0-9]+(,[0-9]*)?\}"#, options: .regularExpression) { out += rest[r]; i += rest[r].unicodeScalars.count }
                else { out += "\\{"; i += 1 }
            case "}": out += "\\}"; i += 1
            case "]": out += "\\]"; i += 1
            case ".": out += "[^\(breaks)]"; i += 1
            case "^": out += multiline ? "(?:^|(?<=[\(breaks)]))" : "^"; i += 1
            case "$": out += multiline ? "(?=[\(breaks)]|\\z)" : "\\z"; i += 1
            case "(" where i + 3 < s.count && s[i + 1] == "?" && s[i + 2] == "<" && s[i + 3] != "=" && s[i + 3] != "!":
                // A named group: its name is copied as written.
                while i < s.count, s[i] != ">" { out += String(s[i]); i += 1 }
                if i < s.count { out += ">"; i += 1 }
            case "(", ")", "|", "?", "*", "+": out += String(c); i += 1
            default: out += folded(c, inClass: false); i += 1
            }
        }
        return out
    }

    func all(_ s: String) -> [Match] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { match(s, $0) }
    }

    func first(_ s: String) -> Match? {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)).flatMap { match(s, $0) }
    }

    private func match(_ s: String, _ r: NSTextCheckingResult) -> Match? {
        guard let whole = Range(r.range, in: s) else { return nil }
        return Match(groups: (0..<r.numberOfRanges).map { i in Range(r.range(at: i), in: s).map { String(s[$0]) } }, range: whole)
    }

    func test(_ s: String) -> Bool { first(s) != nil }

    func replace(_ s: String, _ with: (Match) -> String) -> String {
        var out = "", last = s.startIndex
        for m in all(s) { out += s[last..<m.range.lowerBound]; out += with(m); last = m.range.upperBound }
        return out + s[last...]
    }

    func split(_ s: String) -> [String] {
        var out: [String] = [], last = s.startIndex
        for m in all(s) { out.append(String(s[last..<m.range.lowerBound])); last = m.range.upperBound }
        out.append(String(s[last...]))
        return out
    }
}

extension String {
    /// Replaces the first match only, as JavaScript's `replace` does with a regex that has no `g` flag.
    func jsReplace(_ pattern: String, with: String, flags: String = "") -> String {
        guard let m = JSRegex(pattern, flags).first(self) else { return self }
        return String(self[..<m.range.lowerBound]) + with + String(self[m.range.upperBound...])
    }

    /// Replaces every match, as JavaScript's `replace` does with the `g` flag.
    func jsReplaceAll(_ pattern: String, with: String) -> String {
        JSRegex(pattern).replace(self) { _ in with }
    }

    /// JavaScript's `trim()`: its space and line-break characters, BOM included.
    var jsTrimmed: String {
        let ws = CharacterSet(charactersIn: "\t\n\u{0B}\u{0C}\r \u{A0}\u{1680}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
            .union(CharacterSet(charactersIn: "\u{2000}"..."\u{200A}"))
        return trimmingCharacters(in: ws)
    }

    /// JavaScript's `slice(0, n)`: the first n UTF-16 units.
    func jsSlice(_ n: Int) -> String {
        utf16.count <= n ? self : String(decoding: Array(utf16.prefix(n)), as: UTF16.self)
    }
}
