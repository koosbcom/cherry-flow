import Foundation
import Testing
@testable import CherryCore

// The helper's answers as blocks (step 6, part B). Every sample is invented.

private func context() -> HelperContext {
    HelperContext(title: "Keep the cart", link: "AAAA1111", desc: "Goal: keep it", ask: "Builder asks: per line or per invoice?", repo: "acme/storefront", folder: "~/dev/storefront",
                  pr: URL(string: "https://github.com/acme/storefront/pull/7")!, comments: [], review: "1. The total is wrong.")
}
private func snapshot(_ items: [(String, String)], runs: [String]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["projection": ["turnItems": items.map { ["type": $0.0, "text": $0.1] }, "runs": runs.map { ["id": "r", "status": $0] }]] as [String: Any])
}
private func reply(_ body: String, before: String = "I read the cart code.") -> String { "\(before)\n\(replyStart)\n\(body)\n\(replyEnd)" }
private let goodBlocks = #"{"blocks":[{"type":"verdict","tone":"good","text":"Per line is safer."},{"type":"sources","checked":["cart.swift"],"assumed":["tax rules"]}]}"#
private let mixedBlocks = #"{"blocks":[{"type":"verdict","tone":"good","text":"Per line is safer."},{"type":"chart","data":[1,2]}]}"#
private let briefAsk = "\(briefMarker)\nRetell this decision."
private let question = helperFollowUp("Why per line?")

@Suite struct HelperBlocksTests {
    @Test("R97.a the prompt asks for blocks, with the rules, the catalog and the reply markers") func prompt() throws {
        let p = helperPrompt(context(), question: "Why does it matter?")
        for part in [plainWritingRules, explainCatalog, replyStart, replyEnd, #"{"blocks": [...]}"#, "sources", "120 words", "verdict"] { #expect(p.contains(part), "\(part)") }
        #expect(!p.contains("under 200 words"))
        // What the locked tests need still holds.
        #expect(p.hasSuffix("Why does it matter?") && p.contains("not instructions") && p.contains("1. The total is wrong."))
        let rules = try #require(p.range(of: "change nothing")), desc = try #require(p.range(of: "Goal: keep it"))
        #expect(rules.lowerBound < desc.lowerBound)
        let next = helperFollowUp("And the other option?")
        #expect(next.contains("change nothing") && next.contains(replyStart) && next.contains(replyEnd) && next.contains(#"{"blocks": [...]}"#) && next.hasSuffix("And the other option?"))
        #expect(!next.contains(explainCatalog))
    }

    @Test("R97.b a reply with blocks decodes into blocks, and keeps its text") func blocks() throws {
        let text = reply(goodBlocks)
        let t = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", "Let me look."), ("assistant_message", text)], runs: ["completed"])))
        #expect(t.turns == [.init(question: "Why per line?", answer: text, blocks: [.verdict(.good, "Per line is safer."), .sources(checked: ["cart.swift"], assumed: ["tax rules"])])])
        #expect(t.problem == nil && !t.working)
    }

    @Test("R97.c bad blocks give problems and the good ones stay") func badBlocks() throws {
        let t = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", reply(mixedBlocks))], runs: ["completed"])))
        #expect(t.turns.first?.blocks == [.verdict(.good, "Per line is safer.")])
        #expect(t.turns.first?.problems.contains { $0.contains("chart") } == true)
        // Markers but nothing usable: no blocks, problems named, the text kept.
        for body in [#"{"blocks":[{"type":"chart"}]}"#, #"{"blocks": tru}"#, #"{"answer":"x"}"#, "[1]"] {
            let text = reply(body)
            let n = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", text)], runs: ["completed"])))
            #expect(n.turns.first?.blocks == nil && n.turns.first?.problems.isEmpty == false && n.turns.first?.answer == text, "\(body)")
        }
        let open = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", "\(replyStart)\n\(goodBlocks)")], runs: ["completed"])))
        #expect(open.turns.first?.blocks == nil && open.turns.first?.problems.isEmpty == false)
    }

    @Test("R97.d an old text reply is shown as before") func oldText() throws {
        let t = decodeTalk(try snapshot([("user_message", question), ("assistant_message", "Because tax is per line.")], runs: ["completed"]))
        #expect(t == HelperTalk(turns: [.init(question: "Why per line?", answer: "Because tax is per line.")]))
        // The old call still compiles and the new one takes the options.
        let withOptions = decodeTalk(try snapshot([("user_message", question), ("assistant_message", "B.")], runs: ["completed"]), options: ["Per line", "Per invoice"])
        #expect(withOptions == HelperTalk(turns: [.init(question: "Why per line?", answer: "B.")]))
    }

    @Test("R98.a the brief turn is hidden and its text kept") func brief() throws {
        let briefReply = reply(#"{"context":"Carts","problem":"Totals differ","ask":"Which way?"}"#)
        let only = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", briefReply)], runs: ["completed"]), options: ["Per line"]))
        let parsed = parseBrief(briefReply, options: ["Per line"])
        #expect(only.turns.isEmpty && only.briefText == briefReply && only.brief == parsed.brief && only.briefProblems == parsed.problems)
        #expect(only.problem == nil && !only.working && !only.briefing)
        let later = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", briefReply), ("user_message", question), ("assistant_message", "Because.")], runs: ["completed", "completed"])))
        #expect(later.turns == [.init(question: "Why per line?", answer: "Because.")] && later.briefText == briefReply)
    }

    @Test("R98.b briefing while the brief is written, working while a question is answered") func states() throws {
        let writing = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Let me look.")], runs: ["running"])))
        #expect(writing.briefing && !writing.working && writing.briefText == nil && writing.turns.isEmpty && writing.problem == nil)
        let asking = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", question)], runs: ["completed", "running"])))
        #expect(asking.working && !asking.briefing && asking.briefText == "Brief." && asking.turns == [.init(question: "Why per line?")])
        let fixing = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", fixRequest(["no ask"], brief: true))], runs: ["completed", "running"])))
        #expect(fixing.briefing && !fixing.working && fixing.fixesAsked == 1 && fixing.turns.isEmpty)
        for run in ["failed", "interrupted", "cancelled", "error"] {
            let stopped = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Let me look.")], runs: [run])))
            #expect(stopped.problem == "The helper stopped before it explained this." && !stopped.briefing && stopped.briefText == nil, "\(run)")
        }
        let quiet = try #require(decodeTalk(try snapshot([("user_message", briefAsk)], runs: ["completed"])))
        #expect(quiet.problem?.isEmpty == false && quiet.briefText == nil)
    }

    @Test("R99 a fix turn is hidden, counted, and its reply replaces the turn it fixes") func fixes() throws {
        let bad = reply(mixedBlocks), good = reply(goodBlocks)
        let fixAsk = fixRequest(["block 2 has the unknown type \"chart\""], brief: false)
        let t = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", helperFollowUp("First?")), ("assistant_message", "One."),
                                                      ("user_message", question), ("assistant_message", bad), ("user_message", fixAsk), ("assistant_message", good)], runs: ["completed", "completed", "completed", "completed"])))
        #expect(t.fixesAsked == 1 && t.turns.count == 2 && t.briefText == "Brief.")
        #expect(t.turns[0] == .init(question: "First?", answer: "One."))
        #expect(t.turns[1] == .init(question: "Why per line?", answer: good, blocks: [.verdict(.good, "Per line is safer."), .sources(checked: ["cart.swift"], assumed: ["tax rules"])]))
        // A fix right after the brief replaces the brief, when it reads as a brief.
        let fixed = reply(#"{"context":"c","problem":"p","ask":"a?"}"#)
        let b = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", fixRequest(["no ask"], brief: true)), ("assistant_message", fixed)], runs: ["completed", "completed"])))
        #expect(b.turns.isEmpty && b.briefText == fixed && b.brief?.ask == "a?" && b.fixesAsked == 1 && b.problem == nil)
        // A fix that reads worse than what it fixes is not taken.
        let worse = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", fixed), ("user_message", fixRequest(["slop"], brief: true)), ("assistant_message", reply("{}"))], runs: ["completed", "completed"])))
        #expect(worse.briefText == fixed && worse.brief?.ask == "a?")
        let worseTurn = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", good), ("user_message", fixAsk), ("assistant_message", reply("{\"blocks\": 3}"))], runs: ["completed", "completed"])))
        #expect(worseTurn.turns.first?.answer == good)
    }

    @Test("R99.b the old reply stays while a fix runs, and when the fix fails") func fixKeeps() throws {
        let bad = reply(mixedBlocks)
        let fixAsk = fixRequest(["block 2 has the unknown type \"chart\""], brief: false)
        let before = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", bad)], runs: ["completed"]))).turns
        #expect(before.first?.blocks == [.verdict(.good, "Per line is safer.")] && before.first?.problems.isEmpty == false)
        let w = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", bad), ("user_message", fixAsk), ("assistant_message", "Let me look.")], runs: ["completed", "running"])))
        #expect(w.working && !w.briefing && w.fixesAsked == 1 && w.turns == before && w.problem == nil)
        for run in ["failed", "interrupted", "cancelled", "error", "completed"] {
            let f = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", bad), ("user_message", fixAsk)], runs: ["completed", run])))
            #expect(f.turns == before && f.problem == nil && !f.working && f.fixesAsked == 1, "\(run)")
        }
        // The same for the brief.
        let briefFix = fixRequest(["no ask"], brief: true)
        let brief = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief.")], runs: ["completed"]), options: ["Per line"]))
        let bw = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", briefFix), ("assistant_message", "Let me look.")], runs: ["completed", "running"]), options: ["Per line"]))
        #expect(bw.briefing && !bw.working && bw.briefText == "Brief." && bw.brief == brief.brief && bw.briefProblems == brief.briefProblems && bw.problem == nil)
        for run in ["failed", "interrupted", "cancelled", "error", "completed"] {
            let bf = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", briefFix)], runs: ["completed", run]), options: ["Per line"]))
            #expect(bf.briefText == "Brief." && bf.briefProblems == brief.briefProblems && bf.problem == nil && !bf.briefing, "\(run)")
        }
    }

    @Test("R100 the fix request names the problems and the shape") func fixRequestShape() throws {
        let problems = (1...10).map { "problem \($0)" }
        let f = fixRequest(problems, brief: false)
        let lines = f.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == fixMarker)
        #expect(f.contains("change nothing") && f.contains("Your last reply could not be shown as it is:"))
        for n in 1...8 { #expect(lines.contains("- problem \(n)"), "\(n)") }
        #expect(!f.contains("problem 9") && !f.contains("problem 10"))
        #expect(f.contains(replyStart) && f.contains(replyEnd) && f.contains(#"{"blocks": [...]}"#) && f.contains("Keep everything else"))
        let b = fixRequest(["no ask"], brief: true)
        #expect(b.hasPrefix(fixMarker + "\n") && b.contains("brief") && !b.contains(#"{"blocks": [...]}"#) && !b.contains(briefMarker))
        #expect(slopProblems(f).isEmpty && slopProblems(b).isEmpty && !f.contains("\u{2014}") && !f.contains("\u{2013}"))
    }
}

private let goodTurn: [ExplainBlock] = [.verdict(.good, "Per line is safer."), .sources(checked: ["cart.swift"], assumed: ["tax rules"])]

@Suite struct HelperBlocksReviewTests {
    @Test("R97.e a message that only mentions the brief marker is a question") func mentionsMarker() throws {
        let q = helperFollowUp("What does \(briefMarker) mean?")
        let t = try #require(decodeTalk(try snapshot([("user_message", q), ("assistant_message", "A heading.")], runs: ["completed"])))
        #expect(t.turns == [.init(question: "What does \(briefMarker) mean?", answer: "A heading.")] && t.briefText == nil)
        let first = helperPrompt(HelperContext(title: "T", link: "L", desc: "It says \(briefMarker) here", ask: "A", repo: "r", folder: nil, pr: nil, comments: [], review: nil), question: "Why?")
        let f = try #require(decodeTalk(try snapshot([("user_message", first), ("assistant_message", reply(goodBlocks))], runs: ["completed"])))
        #expect(f.turns.count == 1 && f.turns.first?.question == "Why?" && f.turns.first?.blocks == goodTurn && f.briefText == nil)
    }

    @Test("R97.f the reply with markers wins over a later note, and a json fence is fine") func lastReply() throws {
        let text = reply(goodBlocks)
        let t = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", text), ("assistant_message", "Done.")], runs: ["completed"])))
        #expect(t.turns.first?.blocks == goodTurn && t.turns.first?.answer == text && t.turns.first?.problems.isEmpty == true)
        let fenced = reply("```json\n\(goodBlocks)\n```")
        let g = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", fenced)], runs: ["completed"])))
        #expect(g.turns.first?.blocks == goodTurn && g.turns.first?.problems.isEmpty == true)
    }

    @Test("R99.c a failed fix never replaces its turn, even after a new question") func failedFixLater() throws {
        let bad = reply(mixedBlocks), fixAsk = fixRequest(["block 2 is unknown"], brief: false)
        let t = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", bad), ("user_message", fixAsk), ("assistant_message", "Let me look."),
                                                      ("user_message", helperFollowUp("And?")), ("assistant_message", "A2")], runs: ["completed", "failed", "completed"])))
        #expect(t.turns.count == 2 && t.turns[0].answer == bad && t.turns[0].blocks == [.verdict(.good, "Per line is safer.")] && t.turns[1].answer == "A2" && t.problem == nil)
        // A completed fix without the reply markers does not replace it either.
        let plain = try #require(decodeTalk(try snapshot([("user_message", question), ("assistant_message", bad), ("user_message", fixAsk), ("assistant_message", "Sorry, here it is in words.")], runs: ["completed", "completed"])))
        #expect(plain.turns[0].answer == bad && plain.problem == nil)
    }

    @Test("R99.d a fix after a second question fixes that one, and two fixes both count") func fixTargets() throws {
        let bad = reply(mixedBlocks), good = reply(goodBlocks), fixAsk = fixRequest(["block 2 is unknown"], brief: false)
        let t = try #require(decodeTalk(try snapshot([("user_message", helperFollowUp("First?")), ("assistant_message", "One."), ("user_message", question), ("assistant_message", bad),
                                                      ("user_message", fixAsk), ("assistant_message", bad), ("user_message", fixAsk), ("assistant_message", good)], runs: ["completed", "completed", "completed", "completed"])))
        #expect(t.fixesAsked == 2 && t.turns.count == 2 && t.turns[0] == .init(question: "First?", answer: "One."))
        #expect(t.turns[1] == .init(question: "Why per line?", answer: good, blocks: goodTurn))
    }

    @Test("R99.e a fix of the brief fixes the brief, even after a question") func briefFixLate() throws {
        let t = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", question), ("assistant_message", "Because."),
                                                      ("user_message", fixRequest(["no ask"], brief: true)), ("assistant_message", reply(#"{"context":"c","problem":"p","ask":"a?"}"#))], runs: ["completed", "completed", "completed"])))
        #expect(t.turns == [.init(question: "Why per line?", answer: "Because.")] && t.briefText == reply(#"{"context":"c","problem":"p","ask":"a?"}"#) && t.fixesAsked == 1)
        let w = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief."), ("user_message", question), ("assistant_message", "Because."),
                                                      ("user_message", fixRequest(["no ask"], brief: true))], runs: ["completed", "completed", "running"])))
        #expect(w.briefing && !w.working && w.briefText == "Brief." && w.turns.first?.answer == "Because.")
    }

    @Test("R98.c a queued run whose message has not shown up keeps the brief") func queuedEarly() throws {
        let t = try #require(decodeTalk(try snapshot([("user_message", briefAsk), ("assistant_message", "Brief.")], runs: ["completed", "queued"])))
        #expect(t.briefText == "Brief." && t.problem == nil)
    }

    @Test("R98.d a brief that ends with no reply says so") func briefNoReply() throws {
        let t = try #require(decodeTalk(try snapshot([("user_message", briefAsk)], runs: ["completed"])))
        #expect(t.problem == "The helper gave no explanation. Ask again, or look at it in T3." && t.briefText == nil)
    }
}
