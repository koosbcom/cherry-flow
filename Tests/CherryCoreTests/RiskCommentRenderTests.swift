import Foundation
import Testing
@testable import CherryCore

// CF-318: the risk comment's body. Every sample is invented.

private let head = "0123456789abcdef0123456789abcdef01234567"
private let otherHead = "fedcba9876543210fedcba9876543210fedcba98"

private let smallWhy = "small: 1 runtime file in src/, 2 direct and 3 total importers"
private let twoWayWhy = "two-way: no migration, schema, dependency, infra, release or data-deleting change found; a revert undoes it"

private func rating(_ radius: Radius = .small, _ radiusWhy: [String] = [smallWhy], _ door: Door = .twoWay, _ doorWhy: [String] = [twoWayWhy]) -> RiskRating {
    RiskRating(radius: Rated(radius, why: radiusWhy), door: Rated(door, why: doorWhy))
}

private func evaluation(head: String = head, signals: RiskSignals? = nil, rule: RiskRating = rating(), judge: JudgeStatus = .pending,
                        final: RiskRating? = nil, reaches: MergeReach = .nothing, autoMerge: AutoMergeRow = .off) -> RiskEvaluation {
    let s = signals ?? RiskSignals(kinds: ["src/cart/total.ts": .runtime, "src/cart/total.test.ts": .test],
                                   effort: DiffEffort(nonTestLines: 12, files: 2))
    return RiskEvaluation(repo: "acme/storefront", pr: 42, head: head, base: "main", signals: s,
                          importers: ImporterCount(direct: 2, total: 3, method: .graph), rule: rule, judge: judge,
                          final: final ?? rule, mergeReaches: reaches, autoMerge: autoMerge)
}

/// The table rows above the first `<details>`: label → (rating, why).
private func rows(_ body: String) -> [(label: String, rating: String, why: String)] {
    let top = body.components(separatedBy: "<details>")[0]
    return top.split(separator: "\n").map(String.init).filter { $0.hasPrefix("| ") && !$0.hasPrefix("| |") }.map { line in
        let cells = line.dropFirst(2).dropLast(2).components(separatedBy: " | ")
        return (cells[0], cells.count > 1 ? cells[1] : "", cells.count > 2 ? cells[2...].joined(separator: " | ") : "")
    }
}

private func row(_ body: String, _ label: String) -> (rating: String, why: String)? {
    rows(body).first { $0.label == label }.map { ($0.rating, $0.why) }
}

private let enLabels = ["Door", "Blast radius", "Review effort", "AI judge", "Auto-merge"]

@Suite struct RiskCommentRenderTests {
    @Test("every row has a visible reason") func everyRowHasReason() throws {
        let body = renderRiskComment(evaluation(), lang: .en, ratedAt: noon)
        #expect(body.hasPrefix("<!-- cherry-flow:risk v1 head=\(head) -->\n"))
        #expect(body.contains("\n## Cherry Flow risk: two-way · small blast radius\n"))
        #expect(body.contains("Rated commit `0123456` · 2026-12-08 12:00 UTC · merge reaches nothing"))
        let found = rows(body)
        #expect(found.map(\.label) == enLabels)
        for r in found { #expect(!r.why.trimmingCharacters(in: .whitespaces).isEmpty, "\(r.label) has no reason") }
        #expect(row(body, "Door")?.why.contains("no migration") == true)
        #expect(row(body, "Blast radius")?.why.contains("importers") == true)
        #expect(row(body, "Review effort")?.why == "12 non-test lines in 2 files (limit 400)")
        #expect(row(body, "AI judge")?.rating.contains("pending") == true)
        #expect(row(body, "Auto-merge")?.why == "Off for this repo")
        #expect(!body.contains("[!CAUTION]") && !body.contains("[!WARNING]"))
        // The details come after the table, with the blind spots always listed.
        let details = try #require(body.range(of: "<details>"))
        let table = try #require(body.range(of: "| | Rating | Why |"))
        #expect(table.lowerBound < details.lowerBound)
        for spot in ["dynamic imports", "reflection", "runtime config", "events", "other repos and services"] {
            #expect(body.contains(spot), "blind spot \(spot) missing")
        }
    }

    @Test("raised rating shows both reasons") func raisedRating() {
        let judgeWhy = "the changed total is read by checkout and invoices"
        let verdict = JudgeVerdict(blastRadius: .medium, door: .twoWay, why: judgeWhy,
                                   evidence: [JudgeEvidence(file: "src/checkout/pay.ts", line: 18, note: "calls total()")])
        let final = rating(.medium, ["medium: raised by the AI judge"])
        let body = renderRiskComment(evaluation(judge: .ok(verdict), final: final), lang: .en, ratedAt: noon)
        #expect(body.contains("## Cherry Flow risk: two-way · medium blast radius"))
        let blast = row(body, "Blast radius")
        #expect(blast?.rating == "medium")
        #expect(blast?.why.contains(smallWhy) == true)
        #expect(blast?.why.contains("raised by AI judge: \(judgeWhy)") == true)
        #expect(row(body, "AI judge")?.rating.contains("raised") == true)
        #expect(row(body, "AI judge")?.why.contains("blast radius") == true)
        #expect(body.contains("src/checkout/pay.ts:18"))
    }

    @Test("pt-BR heading and caution outside details") func ptBRCaution() throws {
        let oneWay = rating(.small, [smallWhy], .oneWay, ["one-way: data-deleting SQL (db/drop.sql) reaches prod; a revert undoes code, not data"])
        let body = renderRiskComment(evaluation(rule: oneWay, reaches: .prod), lang: .ptBR, ratedAt: noon)
        #expect(body.split(separator: "\n").contains { $0.hasPrefix("## Risco Cherry Flow:") })
        let caution = try #require(body.range(of: "> [!CAUTION]"))
        let details = try #require(body.range(of: "<details>"))
        #expect(caution.lowerBound < details.lowerBound)
        #expect(body.contains("data-deleting SQL (db/drop.sql)"))
        #expect(rows(body).count == 5)
        for r in rows(body) { #expect(!r.why.isEmpty) }
        // The hard-to-undo door warns instead.
        let hard = rating(.small, [smallWhy], .hardToUndo, ["hard-to-undo: migration (db/001.sql); a revert undoes code, not data"])
        let warned = renderRiskComment(evaluation(rule: hard), lang: .en, ratedAt: noon)
        let warning = try #require(warned.range(of: "> [!WARNING]"))
        #expect(warning.lowerBound < (try #require(warned.range(of: "<details>"))).lowerBound)
        #expect(!warned.contains("[!CAUTION]"))
    }

    @Test("single PR row") func singlePRRow() {
        let body = renderRiskComment(evaluation(autoMerge: .notForThisPR(.single)), lang: .en, ratedAt: noon)
        #expect(row(body, "Auto-merge")?.why == "Not for this PR (single PR)")
        let others: [(AutoMergeRow, String)] = [
            (.eligible(missing: ["checks pass", "an approval"]), "Eligible: merges when checks pass, an approval"),
            (.notEligible(["CI file changed", "check skipping"]), "Not eligible: CI file changed; check skipping"),
            (.merged(sha: head), "Merged at 0123456"),
            (.paused(revertPr: 17), "Paused after revert of #17"),
            (.notForThisPR(.featureBranch), "Not for this PR (feature branch)"),
            (.notForThisPR(.stage), "Not for this PR (stage)"),
            (.notForThisPR(.promote), "Not for this PR (promote)"),
        ]
        for (state, why) in others {
            #expect(row(renderRiskComment(evaluation(autoMerge: state), lang: .en, ratedAt: noon), "Auto-merge")?.why == why)
        }
    }

    @Test("long body is cut keeping the table") func longBodyIsCut() {
        var kinds: [String: FileKind] = [:]
        for i in 0..<5_000 { kinds["src/módulo-ação/configuração-çãõé-\(i).ts"] = .runtime }
        let signals = RiskSignals(kinds: kinds, suppressionListed: kinds.keys.sorted().prefix(800).map { "eslint-disable: \($0)" },
                                  effort: DiffEffort(nonTestLines: 9_000, files: 5_000))
        let evidence = (0..<600).map { JudgeEvidence(file: "src/módulo-ação/configuração-\($0).ts", line: $0, note: "função de cálculo alterada") }
        let verdict = JudgeVerdict(blastRadius: .small, door: .twoWay, why: "mudança só de configuração", evidence: evidence)
        for lang in RiskLanguage.allCases {
            let body = renderRiskComment(evaluation(signals: signals, judge: .ok(verdict)), lang: lang, ratedAt: noon)
            #expect(body.utf8.count <= 60_000, "\(lang): \(body.utf8.count) bytes")
            #expect(body.hasPrefix("<!-- cherry-flow:risk v1 head=\(head) -->"))
            let found = rows(body)
            #expect(found.count == 5)
            for r in found { #expect(!r.why.isEmpty) }
        }
        let en = renderRiskComment(evaluation(signals: signals, judge: .ok(verdict)), lang: .en, ratedAt: noon)
        #expect(en.contains("Rated commit `0123456`"))
        #expect(row(en, "Review effort")?.why == "9000 non-test lines in 5000 files (limit 400)")
        #expect(en.contains("other repos and services"))
    }

    @Test("hash ignores the rated time") func hashIgnoresRatedTime() {
        for lang in RiskLanguage.allCases {
            let a = renderRiskComment(evaluation(), lang: lang, ratedAt: noon)
            let b = renderRiskComment(evaluation(), lang: lang, ratedAt: noon.addingTimeInterval(3_600))
            #expect(a != b)
            #expect(riskBodyHash(a) == riskBodyHash(b))
            #expect(riskBodyHash(a).count == 64)
            let other = renderRiskComment(evaluation(head: otherHead), lang: lang, ratedAt: noon)
            #expect(riskBodyHash(other) != riskBodyHash(a))
        }
        // Plain SHA-256 of the body, so it matches any other sha256 tool.
        #expect(riskBodyHash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test("the English comment text is listed as machine-read") func machineRead() throws {
        var lines = try sourceLines("Sources/CherryCore/RiskCommentRender.swift")
        // Only the English table of RiskText.swift; the pt-BR table is the translation.
        let text = try sourceLines("Sources/CherryCore/RiskText.swift")
        let start = try #require(text.firstIndex { $0.contains("// MARK: en") })
        let end = try #require(text.firstIndex { $0.contains("// MARK: pt-BR") })
        lines += text[start..<end]
        let found = untranslatedSentences(in: lines, allow: "RiskComment")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/RiskComment.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
