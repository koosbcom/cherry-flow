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

    @Test("CF-396 a commands block decodes whole; one with no commands is refused") func commands() {
        let r = parse(#"""
        [{"type":"commands","commands":[{"label":"Run the tests","command":"swift test --filter StuckTests"},
                                        {"label":"Open the PR","command":"gh pr view 12 --repo acme/storefront --web"}]}]
        """#)
        #expect(r.problems.isEmpty)
        #expect(r.blocks == [.commands([CopyCommand("Run the tests", "swift test --filter StuckTests"),
                                        CopyCommand("Open the PR", "gh pr view 12 --repo acme/storefront --web")])])
        #expect(r.blocks.first?.texts == ["Run the tests", "Open the PR"]) // commands are code, not checked as prose
        for empty in [#"[{"type":"commands","commands":[]}]"#, #"[{"type":"commands"}]"#] {
            let e = parse(empty)
            #expect(e.blocks.isEmpty)
            #expect(e.problems.contains { $0.contains("commands") && $0.contains("non-empty") })
        }
        let noCommand = parse(#"[{"type":"commands","commands":[{"label":"Run it"}]}]"#)
        #expect(noCommand.blocks.isEmpty && noCommand.problems.contains { $0.contains("\"label\" and \"command\"") })
        #expect(explainCatalog.contains("\"type\":\"commands\""))
    }

    @Test("CF-396 Copy all puts every command on the clipboard, one per line") func copyAll() {
        let c = [CopyCommand("Build", "swift build"), CopyCommand("Test", "swift test"), CopyCommand("Deploy", "cherry-flow run --card CF-12 -- npm run deploy")]
        #expect(copyAllText(c) == "swift build\nswift test\ncherry-flow run --card CF-12 -- npm run deploy")
        #expect(copyAllText(c).split(separator: "\n").map(String.init) == c.map(\.command))
    }

    @Test("CF-396 a command never gets cut, so a long or multi-line one is refused") func commandShape() {
        let long = "echo " + String(repeating: "a", count: ExplainLimits.command)
        let r = parse(#"[{"type":"commands","commands":[{"label":"Long","command":"\#(long)"},{"label":"Two","command":"cd app\nswift test"},{"label":"Ok","command":"swift build"}]}]"#)
        #expect(r.blocks == [.commands([CopyCommand("Ok", "swift build")])])
        #expect(r.problems.count == 2)
        let wide = "swift test --filter " + String(repeating: "Suite", count: 60)
        #expect(parse(#"[{"type":"commands","commands":[{"label":"Wide","command":"\#(wide)"}]}]"#).blocks == [.commands([CopyCommand("Wide", wide)])])
    }

    @Test("CF-396 a command with a credential shows whole through cherry-flow run, never with the secret's value") func credentialCommand() {
        let wrapped = "cherry-flow run --card CF-12 -- npm run deploy --env production"
        let r = parse(#"[{"type":"commands","commands":[{"label":"Deploy with the API key","command":"\#(wrapped)"}]}]"#)
        #expect(r.problems.isEmpty)
        #expect(r.blocks == [.commands([CopyCommand("Deploy with the API key", wrapped)])])
        #expect(commandProblem("cherry-flow run --card CF-12 -- sh -c 'curl -H \"Authorization: Bearer $API_TOKEN\" https://api.example.test'") == nil)
        #expect(commandProblem("GH_TOKEN_FILE=~/.config/token gh auth status") == nil)
        #expect(commandProblem("swift test --filter TokenTests") == nil)
        // A literal value is refused and dropped, so it never reaches the screen or the clipboard.
        for leak in ["API_TOKEN=sk-live-123 npm run deploy", "curl --password hunter2 https://x.test", "STRIPE_SECRET_KEY='abc' node pay.js", "deploy --api-key=abc123"] {
            let p = commandProblem(leak)
            #expect(p?.contains("cherry-flow run --card <card id> --") == true, "\(leak)")
            let b = parse(#"[{"type":"commands","commands":[{"label":"Leak","command":"\#(leak.replacingOccurrences(of: "\"", with: "\\\""))"}]}]"#)
            #expect(b.blocks.isEmpty, "\(leak)")
            #expect(b.problems.count == 1, "\(leak)")
        }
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
