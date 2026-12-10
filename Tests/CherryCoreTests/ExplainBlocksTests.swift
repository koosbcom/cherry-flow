import Foundation
import Testing
@testable import CherryCore

// The shared catalog for explaining decisions. Every sample is invented.

@Suite struct ExplainBlocksTests {
    private func parse(_ json: String) -> (blocks: [ExplainBlock], problems: [String]) {
        explainBlocks(from: try? JSONSerialization.jsonObject(with: Data(json.utf8)))
    }

    @Test("R91 every block type in the catalog decodes") func all() {
        let r = parse(#"""
        [{"type":"verdict","tone":"warn","text":"The repo has no required check."},
         {"type":"note","text":"So the dispatcher waits for nothing."},
         {"type":"compare","options":[{"name":"Check again","leadsTo":"Same question in 60 minutes","bad":["no progress"]},{"name":"Open the PR","leadsTo":"You update the branch","recommended":true}]},
         {"type":"steps","steps":[{"text":"Builder pushed","state":"done"},{"text":"Checks","state":"blocked"}]},
         {"type":"checklist","items":[{"text":"Tests pass","state":"pass"},{"text":"Lint","state":"unknown"}]},
         {"type":"diff","file":"src/a.ts","lines":[{"kind":"remove","text":"old()"},{"kind":"add","text":"new()"}]},
         {"type":"fact","label":"Required checks","value":"none","source":"branch protection on main"},
         {"type":"sources","checked":["the PR's checks tab"],"assumed":["CI config is unchanged"]}]
        """#)
        #expect(r.problems == ["use at most 6 blocks, not 8"])
        #expect(r.blocks.count == 6)
        #expect(r.blocks.first == .verdict(.warn, "The repo has no required check."))
    }

    @Test("R91 a bad block is dropped and named; the good ones stay") func badBlocks() {
        let r = parse(#"[{"type":"chart","data":[1,2]},{"type":"verdict","tone":"great","text":"x"},{"type":"note","text":"Kept."},{"type":"steps","steps":[{"text":"a","state":"soon"}]}]"#)
        #expect(r.blocks == [.note("Kept.")])
        #expect(r.problems.count == 3)
        #expect(r.problems.contains { $0.contains("chart") })
        #expect(parse(#"{"type":"note"}"#).problems == ["\"blocks\" must be a list of block objects"])
    }

    @Test("R91 long texts are cut and named; lists are capped") func limits() {
        let long = String(repeating: "a", count: 400)
        let r = parse(#"[{"type":"note","text":"\#(long)"}]"#)
        #expect(r.blocks == [.note(String(repeating: "a", count: ExplainLimits.text))])
        #expect(r.problems.count == 1)
        let items = (1...10).map { #"{"text":"i\#($0)","state":"pass"}"# }.joined(separator: ",")
        if case .checklist(let c) = parse(#"[{"type":"checklist","items":[\#(items)]}]"#).blocks.first { #expect(c.count == ExplainLimits.items) } else { Issue.record("no checklist") }
    }

    @Test("R92 the worst tells are found, plain text passes") func slop() {
        #expect(slopProblems("The repo has no required check, so the dispatcher waited 60 minutes.").isEmpty)
        #expect(slopProblems("It's crucial to note the pipeline\u{2014}which is robust\u{2014}failed.").count >= 3)
        #expect(!slopProblems("**Status:** red").isEmpty)
        #expect(!parse(#"[{"type":"note","text":"We should leverage the cache."}]"#).problems.isEmpty)
        let rules = plainWritingRules.components(separatedBy: "Example, bad").first ?? ""
        #expect(rules.contains("Sergio") && !rules.contains("\u{2014}")) // the dash appears only in the bad example
        #expect(explainCatalog.contains("\"type\":\"verdict\""))
    }

    @Test("R106 one label matcher for brief, screen and answers; a trailing period doesn't count") func choices() {
        #expect(sameChoice("Round per line.", "round  per line"))
        #expect(!sameChoice("Round per line", "Round per invoice"))
        let r = parseBrief("=== REPLY ===\n{\"context\":\"c\",\"problem\":\"p\",\"ask\":\"a?\",\"options\":[{\"label\":\"Round per line\",\"leadsTo\":\"Totals match.\"}]}\n=== END ===", options: ["Round per line."])
        #expect(r.brief?.options.map(\.label) == ["Round per line."] && r.problems.isEmpty)
        #expect(leadsTo("round per line", in: r.brief) == "Totals match.")
    }

    @Test("R106 JSON and markers never reach the screen") func shown() {
        #expect(shownText("Plain old answer.") == "Plain old answer.")
        #expect(shownText("I read it.\n=== REPLY ===\n{bad\n=== END ===") == "I read it.")
        #expect(!shownText("=== REPLY ===\n{bad\n=== END ===").contains("REPLY"))
    }

    @Test("R106 follow-ups carry the answer rules; an answer in another shape is named") func followUps() {
        #expect(helperFollowUp("Why?").contains("verdict") && helperFollowUp("Why?").contains("120 words"))
        let r = decodeTalkAnswer("=== REPLY ===\n{\"context\":\"c\",\"blocks\":[{\"type\":\"note\",\"text\":\"n\"}]}\n=== END ===")
        #expect(r.blocks != nil && r.problems.contains { $0.contains("context") })
    }
}

private func decodeTalkAnswer(_ reply: String) -> (blocks: [ExplainBlock]?, problems: [String]) { answerBlocks(reply) }
