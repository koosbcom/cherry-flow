import Foundation
import Testing
@testable import CherryCore

// One test per test of the Node dispatcher's core.test.mjs, same observable result, invented data.
// The Node file's fixed businesses and repos come in here as parameters.

private let businesses = [
    DispatcherBusiness("alpha", pattern: #"^\s*\[Alpha\]"#),
    DispatcherBusiness("gamma", pattern: #"^\s*\[Gamm(a|as)\]"#),
    DispatcherBusiness("beta", pattern: #"^\s*\[Beta\]"#),
]
/// Among acme's repos only acme/pilot may auto-merge.
private let policy = AutoMergePolicy(mergeOnGreenRepos: ["acme/deals"], onlyRepos: ["acme": ["acme/pilot"]])
private let pilot = DispatcherRepoRules(level: .a, autoMerge: true)
private let rules = RiskRules(
    protectedPaths: [
        #"(^|/)(auth|security|iam)(/|\.)"#, #"(^|/)(terraform|infra)/|\.tf$|\.tfvars$"#, #"(^|/)(migrations?|db/migrate|flyway)/"#, #"^\.github/"#,
        #"(^|/)(package-lock\.json|pnpm-lock\.yaml|yarn\.lock|poetry\.lock)$"#, #"(^|/)\.claude/hooks/"#, #"(^|/)\.env(?!\.(example|sample|template)$)"#,
    ],
    testPaths: [
        #"(^|/)__tests__/"#, #"\.(test|spec)\.[cm]?[jt]sx?$"#, #"(^|/)e2e/"#, #"(^|/)src/test/"#, #"(^|/)tests?/"#, #"_test\.(go|py)$"#, #"(^|/)test_[^/]+\.py$"#,
    ],
    maxDiffLines: 400)

private func pr(_ files: [PRFile], additions: Int = 0, deletions: Int = 0) -> PRInfo {
    PRInfo(additions: additions, deletions: deletions, changedFiles: files.count, files: files)
}
private func score(_ p: PRInfo, _ rc: DispatcherRepoRules = pilot, repo: String = "") -> DispatcherCore.RiskScore {
    DispatcherCore.scoreRisk(p, rc, rules, repo: repo, policy: policy)
}

@Suite struct DispatcherCoreTests {
    typealias C = DispatcherCore

    @Test("N core.test.mjs repoOf / businessOf") func repoAndBusiness() {
        #expect(C.repoOf("Type: build\nRepo: acme/pilot · Path: src/x") == "acme/pilot")
        #expect(C.repoOf("no repo") == nil)
        #expect(C.businessOf("[Alpha] Pilot — I1", businesses: businesses) == "alpha")
        #expect(C.businessOf("[Gamma] Chat", businesses: businesses) == "gamma")
        #expect(C.businessOf("[Beta] D1 — x", businesses: businesses) == "beta")
        #expect(C.businessOf("[Team] x", businesses: businesses) == nil)
    }

    @Test("N core.test.mjs parseResult takes the last RESULT line") func parseResult() {
        #expect(C.parseResult("x\nRESULT: QUESTION: a?\nmore\nRESULT: PR https://github.com/acme/pilot/pull/12") == .pr(url: "https://github.com/acme/pilot/pull/12"))
        #expect(C.parseResult("**RESULT:** BLOCKED access: no token") == .blocked(reason: "access", text: "no token"))
        #expect(C.parseResult("RESULT: QUESTION: which env?") == .question("which env?"))
        #expect(C.parseResult("all done") == .none)
    }

    @Test("N core.test.mjs parseVerdict") func parseVerdict() {
        guard case .pass = C.parseVerdict("blah\nVERDICT: PASS") else { Issue.record("not a pass"); return }
        guard case .fail(let findings) = C.parseVerdict("notes\nVERDICT: FAIL\n1. a.js:3 bad") else { Issue.record("not a fail"); return }
        #expect(findings.contains("a.js:3"))
        #expect(C.parseVerdict("VERDICT: PASS\nVERDICT: FAIL") == .ambiguous)
        #expect(C.parseVerdict("nothing") == .none)
    }

    @Test("N core.test.mjs ciState") func ciState() {
        #expect(C.ciState([]) == .none)
        #expect(C.ciState([PRCheck(bucket: "pass"), PRCheck(bucket: "skipping")]) == .pass)
        #expect(C.ciState([PRCheck(bucket: "pass"), PRCheck(bucket: "pending")]) == .pending)
        #expect(C.ciState([PRCheck(bucket: "pending"), PRCheck(bucket: "fail")]) == .fail)
        #expect(C.ciState([PRCheck(bucket: "pass"), PRCheck(bucket: "cancel")]) == .pending)
    }

    @Test("N core.test.mjs scoreRisk: pilot small change auto-merges; protected path or big diff does not") func scoreRiskPilot() {
        #expect(score(pr([PRFile(path: "src/a.ts")], additions: 20, deletions: 5), repo: "acme/pilot") == .init(level: .a, reasons: [], autoMerge: true))
        let p = score(pr([PRFile(path: ".github/workflows/ci.yml")], additions: 2))
        #expect(p.level == .b); #expect(p.autoMerge == false)
        #expect(score(pr([PRFile(path: "src/a.ts")], additions: 390, deletions: 20)).autoMerge == false)
        #expect(score(pr([PRFile(path: "infra/main.tf"), PRFile(path: "db/migrate/1.sql")], additions: 900)).level == .c)
        #expect(score(pr([PRFile(path: "src/a.ts")], additions: 1), DispatcherRepoRules(level: .c, autoMerge: true)).autoMerge == false)
        // The other repos of an owner limited to one never auto-merge.
        #expect(score(pr([PRFile(path: "src/a.ts")], additions: 1), repo: "acme/other").autoMerge == false)
    }

    @Test("N core.test.mjs protected path patterns") func protectedPaths() {
        for p in ["src/auth/login.ts", "terraform/x.tf", "db/migrate/2.sql", "package-lock.json", ".claude/hooks/test-lock.mjs", ".env.prod"] {
            #expect(score(pr([PRFile(path: p)], additions: 1)).autoMerge == false, "\(p)")
        }
        #expect(score(pr([PRFile(path: "src/authorship.ts")], additions: 1), repo: "x/y").autoMerge == true)
    }

    @Test("N core.test.mjs humanComments drops signed bot comments and old ones") func humanComments() {
        let at = { (m: Double) in noon.addingTimeInterval(m * 60) }
        let cs = [
            CardComment(date: at(-120), text: "old"),
            CardComment(date: at(0), text: "Dispatcher | owner ask: approve"),
            CardComment(date: at(5), text: "Board Desk | 2026 recorded"),
            CardComment(date: at(10), text: "APPROVE abc1234"),
        ]
        #expect(C.humanComments(cs, since: ago(60)).map(\.text) == ["APPROVE abc1234"])
    }

    @Test("N core.test.mjs threadFinished requires a reply after phase start") func threadFinished() {
        #expect(C.threadFinished(.finished(at: ago(1)), since: noon) == false)
        #expect(C.threadFinished(.finished(at: noon.addingTimeInterval(60)), since: noon) == true)
        #expect(C.threadFinished(.working, since: noon) == false)
    }

    @Test("N core.test.mjs size counts non-test code only") func sizeCountsCode() {
        var p = PRInfo(additions: 456, deletions: 19, changedFiles: 4, files: [
            PRFile(path: "src/__tests__/integration/sync/dedupe.test.ts", additions: 128, deletions: 0),
            PRFile(path: "src/__tests__/regression/bugs/x.test.ts", additions: 189, deletions: 0),
            PRFile(path: "src/adapters/out/sync/writer.adapter.ts", additions: 74, deletions: 5),
            PRFile(path: "src/application/time/sync.use-case.ts", additions: 65, deletions: 14),
        ])
        let r = score(p, repo: "acme/pilot")
        #expect(r.level == .a); #expect(r.autoMerge == true)
        p.files.append(PRFile(path: "src/big.ts", additions: 300, deletions: 0))
        #expect(score(p, repo: "acme/pilot").autoMerge == false)
        #expect(score(pr([PRFile(path: "src/a.ts")], additions: 500), repo: "acme/pilot").autoMerge == false, "no per-file counts falls back to total")
    }

    @Test("N core.test.mjs .env is protected, .env.example is not") func envProtected() {
        #expect(score(pr([PRFile(path: ".env.prod", additions: 1, deletions: 0)]), repo: "x/y").autoMerge == false)
        #expect(score(pr([PRFile(path: ".env", additions: 1, deletions: 0)]), repo: "x/y").autoMerge == false)
        #expect(score(pr([PRFile(path: ".env.example", additions: 3, deletions: 0)]), repo: "x/y").autoMerge == true)
    }

    // Checks of this card beyond the Node tests.

    @Test("depsOf takes CF ids and 8-character legacy short ids") func depsOf() {
        #expect(C.depsOf("Type: build\nDepends on: U5 aB3dE5fG merged to main, U6 CF-201 merged, U6 CF-201 again") == ["aB3dE5fG", "CF-201"])
        #expect(C.depsOf("Depends on: none") == [])
        #expect(C.depsOf("no line") == [])
    }

    @Test("a business without a pattern matches its exact [Name]") func plainBusiness() {
        let list = businesses + [DispatcherBusiness("Corner  Shop")]
        #expect(C.businessOf("[ corner shop ] Fix", businesses: list) == "Corner  Shop")
        #expect(C.businessOf("[Corner Shops] Fix", businesses: list) == nil)
    }

    @Test("mergeOnGreen counts only for the listed repos") func mergeOnGreen() {
        let rc = DispatcherRepoRules(level: .c, mergeOnGreen: true)
        #expect(score(pr([PRFile(path: "infra/x.tf", additions: 900)]), rc, repo: "acme/deals").autoMerge == true)
        #expect(score(pr([PRFile(path: "src/a.ts", additions: 1)]), rc, repo: "acme/pilot").autoMerge == false)
    }

    @Test("other parsers keep the Node results") func parsers() {
        #expect(C.parseDecision("x\nDECISION: go ahead\nwith care") == .decision("go ahead\nwith care"))
        #expect(C.parseDecision("ESCALATE: owner") == .escalate("owner"))
        #expect(C.prRepo("https://github.com/Acme/Pilot/pull/7") == "acme/pilot")
        #expect(C.fill("a {{x}} {{y}}", ["x": "1"]) == "a 1 ")
        #expect(C.isLimit(.failed("rate limit")) && C.isLimit(.limit) && !C.isLimit(.working))
        let q = C.openQuestions("- [NEEDS CLARIFICATION: Which region? — default: one — owner: x]")
        #expect(q.first?.question == "Which region?"); #expect(q.first?.defaultAnswer == "one")
        #expect(C.existingPr("Existing PR: https://github.com/a/b/pull/3") == "https://github.com/a/b/pull/3")
        #expect(C.parseGroom("DECISIONS:\nQ1: yes\nQ2: ESCALATE: who", 2) == [1: .init(escalate: false, text: "yes"), 2: .init(escalate: true, text: "who")])
        #expect(C.parseGroom("DECISIONS:\nQ1: yes", 2) == nil)
        #expect(C.waitCondition("PR #4 approved by @someone", repo: "a/b") == .init(pr: "https://github.com/a/b/pull/4", needs: "approved", by: "someone"))
        #expect(C.cardNote("x\nCARD NOTE:\nhello\nRESULT: PR y") == "hello")
        #expect(C.accessNeeds("Needs access: aws profile `p-one`, Keychain `k/acc`") == [.aws("p-one"), .keychain("k", account: "acc")])
        #expect(C.signQuestions("- AC3: the owner signs off the result").count == 1)
        #expect(C.ciAction("RERUN: flaky") == .init(kind: "rerun", text: "flaky"))
        #expect(C.businessDaysBetween(noon, noon.addingTimeInterval(7 * 86400)) == 5)
        let r = C.parseRecheck("F1: FIXED — done\n1. new `a.ts:3` thing\nFollow-ups\nlater")
        #expect(r.marks["F1"] == .init(status: "fixed", why: "done")); #expect(r.fresh.first?.file == "a.ts"); #expect(r.followups == "later")
        #expect(C.parseReplies("F2: DISPUTE not real")["F2"] == .init(kind: "dispute", why: "not real"))
        #expect(C.dropIds("drop F4, F5 and F7; keep F6") == ["F4", "F5", "F7"])
        #expect(C.ledgerLine([.init(id: "F1", status: "fixed", round: 1), .init(id: "F2", status: "fixed", round: 1), .init(id: "F3", status: "open", round: 3)], round: 3, drift: true) == "Round 3: F1–F2 fixed, F3 new (drift).")
        #expect(C.baseOf("Base: feature/x-y\n") == "feature/x-y")
        #expect(C.stageAnswer("approve\nApproved pins:\na/b@abcdef1") == .approve(pins: ["a/b@abcdef1"]))
        #expect(C.pinsAnswer("ship anyway: hotfix\nShip pins:\na/b@abcdef12") == .ship(reason: "hotfix", pins: ["a/b@abcdef12"]))
        #expect(C.samePins(["a/b@abcdef1"], ["A/B@abcdef1234"]))
        #expect(C.expandHome("~/x", home: "/h") == "/h/x")
    }

    @Test("T3 fields map to a status the way the Node dispatcher reads them") func statusFromT3() {
        let since = noon, later = noon.addingTimeInterval(60)
        for state in ["idle", "asked-you", "plan-ready"] {
            #expect(C.threadFinished(T3Status(state: state, queued: 0, lastReplyAt: later), since: since), "\(state)")
            #expect(!C.threadFinished(T3Status(state: state, queued: 1, lastReplyAt: later), since: since), "\(state) queued")
            #expect(!C.threadFinished(T3Status(state: state, queued: 0, lastReplyAt: nil), since: since), "\(state) no reply")
        }
        #expect(T3Status(state: "running", lastReplyAt: later) == .working)
        #expect(T3Status(state: "waiting") == .waiting)
        #expect(T3Status(state: "error", lastError: "boom") == .failed("boom"))
    }

    @Test("regexes keep JavaScript's classes, boundaries and spaces") func jsSemantics() {
        #expect(C.depsOf("Depends on: U6 CF-\u{661}\u{662} merged") == []) // Arabic-Indic digits are not \d in JavaScript
        guard case .pass = C.parseVerdict("VERDICT: PASSé") else { Issue.record("é is not a word character in JavaScript"); return }
        #expect(C.stageAnswer("approve\nApproved pins:\n\u{FEFF}a/b@abcdef1\u{FEFF}") == .approve(pins: ["a/b@abcdef1"]))
        #expect(C.topicOf("Topic: x\u{85}y") == "x\u{85}y") // U+0085 is no line break in JavaScript
        #expect(C.parseResult("RESULT: QUESTION: why?\u{2028}RESULT: PR https://github.com/a/b/pull/1") == .none) // U+2028 ends no line in split(/\r?\n/), and $ is the end of input
        #expect(JSRegex("[]").test("x") == false && JSRegex("[]").valid)
        #expect(JSRegex("[^]").test("\n"))
        #expect(JSRegex("k", "i").test("\u{212A}") == false) // the Kelvin sign is not k in JavaScript
        #expect(JSRegex("ſ", "i").test("s") == false)
        #expect(JSRegex("a{x}").test("a{x}"))
        #expect(JSRegex("(?<name>ab)", "i").first("AB")?[1] == "AB")
    }

    @Test("a pattern that does not compile never stops the process") func badPatterns() {
        #expect(JSRegex("(?<=a+)b").valid == false)
        let bad = RiskRules(protectedPaths: ["(?<=a+)b"], testPaths: ["(?<=a+)b"])
        let r = DispatcherCore.scoreRisk(pr([PRFile(path: "src/a.ts", additions: 1, deletions: 0)]), pilot, bad, repo: "acme/pilot", policy: policy)
        #expect(r.autoMerge == false) // a protected pattern that cannot be read protects everything
        #expect(C.businessOf("[Alpha] x", businesses: [DispatcherBusiness("alpha", pattern: "(?<=a+)b")]) == nil)
    }

    @Test("huge finding numbers do not crash") func hugeNumbers() {
        #expect(C.parseGroom("DECISIONS:\nQ99999999999999999999999: yes\nQ1: ok", 1) == [1: .init(escalate: false, text: "ok")])
        #expect(C.parseGroom("DECISIONS:\nQ99999999999999999999999: yes", 1) == nil)
        let max = "F\(Int.max)"
        #expect(C.ledgerLine([.init(id: max, status: "fixed", round: 1), .init(id: "F99999999999999999999999", status: "fixed", round: 1), .init(id: "F1", status: "fixed", round: 1)])
                == "Round 1: F1, \(max), F99999999999999999999999 fixed.")
    }

    @Test("maxDiffLines 0 means the default 400") func zeroLimit() {
        let zero = RiskRules(protectedPaths: [], testPaths: [], maxDiffLines: 0)
        #expect(DispatcherCore.scoreRisk(pr([PRFile(path: "src/a.ts", additions: 2, deletions: 0)]), pilot, zero, repo: "acme/pilot", policy: policy).level == .a)
        let big = DispatcherCore.scoreRisk(pr([PRFile(path: "src/a.ts", additions: 401, deletions: 0)]), pilot, zero, repo: "acme/pilot", policy: policy)
        #expect(big.level == .b); #expect(big.reasons == ["non-test diff 401 lines > 400"])
    }

    @Test("signature lines name owners only when given") func signOwners() {
        let line = "- AC3: Robin posts the signed confirmation"
        #expect(C.signQuestions(line).count == 1) // "signed"
        #expect(C.signQuestions("- AC3: Robin confirms it", owners: ["Robin"]).count == 1)
        #expect(C.signQuestions("- AC3: Robin confirms it").isEmpty)
    }
}
