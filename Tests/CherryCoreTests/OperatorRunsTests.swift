import Foundation
import Testing
@testable import CherryCore

// CF-639: the Operator's contract between the dispatcher and the app. The examples come from kits/native-agents/README.md.

private let operatorReadme = packageRoot.appendingPathComponent("kits/native-agents/README.md")
private let operatorFixture = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/operator/runs.jsonl")

/// The body of the README's fenced block whose opening line ends with `tag`.
private func readmeBlock(_ tag: String) throws -> String {
    let lines = try String(contentsOf: operatorReadme, encoding: .utf8).components(separatedBy: "\n")
    let start = try #require(lines.firstIndex { $0.hasPrefix("```") && $0.hasSuffix(" " + tag) }, "no block \(tag)")
    let end = try #require(lines[(start + 1)...].firstIndex { $0 == "```" }, "block \(tag) not closed")
    return lines[(start + 1)..<end].joined(separator: "\n")
}

private func iso(_ text: String) -> Date { operatorDate(text)! }

@Suite struct OperatorRunsTests {
    @Test("Operator fixture parse: one run per outcome, in file order") func fixtureParse() throws {
        let runs = parseOperatorRuns(try Data(contentsOf: operatorFixture))
        #expect(runs.map(\.id) == ["op-1", "op-2", "op-3", "op-5"])
        #expect(runs.map(\.outcome) == [.answered, .escalated, .timedOut, .failed])
        #expect(Set(runs.map(\.outcome)) == Set(OperatorOutcome.allCases))

        let answered = runs[0]
        #expect(answered.card == "CF-9001" && answered.project == "Storefront" && answered.repo == "acme/web")
        #expect(answered.at == iso("2026-12-27T14:00:00Z"))
        #expect(answered.endedAt == iso("2026-12-27T14:04:30Z"))
        #expect(answered.answer == "Use the existing retry helper.")
        #expect(answered.evidence == ["Sources/Net/Retry.swift:12 retry(times:delay:)"])
        #expect(answered.thread == "cf-1234" && answered.category == nil)

        let escalated = runs[1]
        #expect(escalated.category == "product")
        #expect(escalated.options == ["Charge by file", "Charge by page"])
        #expect(escalated.recommendation == "Charge by file; pages vary too much between customers.")
        #expect(escalated.split == "Ship export without billing first, then a card for billing.")

        // Missing optional keys read as empty.
        let failed = runs[3]
        #expect(failed.repo == nil && failed.endedAt == nil && failed.evidence.isEmpty && failed.options.isEmpty)
    }

    @Test("Operator broken line skipped, and other unreadable lines never stop the rest") func brokenLineSkipped() {
        let good = #"{"v":1,"id":"a","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#
        let lines = [
            good,
            #"{"v":1,"id":"b","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q""#,  // half written
            #"{"v":1,"id":"c","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"gone"}"#,
            #"{"v":2,"id":"d","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#,
            #"{"v":1,"id":"e","card":"CF-1","project":"p","at":"yesterday","question":"q","outcome":"failed"}"#,
            #"{"v":1,"id":"f","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#,
            "[]", "", "not json",
            good.replacingOccurrences(of: #""a""#, with: #""g""#) + "\r",
        ]
        var data = Data((lines.joined(separator: "\n") + "\n").utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0x0A])  // invalid UTF-8 costs only its line
        data.append(Data(good.replacingOccurrences(of: #""a""#, with: #""h""#).utf8))  // last line without newline
        #expect(parseOperatorRuns(data).map(\.id) == ["a", "g", "h"])
        #expect(parseOperatorRuns(Data()).isEmpty)
    }

    @Test("Operator run round trip and the README example") func runRoundTrip() throws {
        let example = try #require(parseOperatorRuns(Data(try readmeBlock("operator-run").utf8)).first)
        #expect(example.outcome == .answered && example.thread == "cf-1234")
        let run = OperatorRun(id: "x", card: "CF-1", project: "p", at: noon, endedAt: ago(-5), question: "q",
                              outcome: .escalated, category: "cost", evidence: ["e"], recommendation: "r", options: ["a"])
        let line = try JSONEncoder().encode(run)
        #expect(parseOperatorRuns(line) == [run])
        #expect(String(decoding: line, as: UTF8.self).contains(#""at":"\#(operatorISO(noon))""#))
        #expect(try JSONDecoder().decode(OperatorRun.self, from: line) == run)
    }

    @Test("Operator run board key: optional, read from the README example, kept on a round trip, v stays 1")
    func boardKey() throws {
        let example = try #require(parseOperatorRuns(Data(try readmeBlock("operator-run").utf8)).first)
        #expect(example.board == "5f00000000000000000000a1" && example.v == 1)
        // Lines written before the key read as no board.
        #expect(parseOperatorRuns(try Data(contentsOf: operatorFixture)).allSatisfy { $0.board == nil })
        let run = OperatorRun(id: "x", card: "CF-1", project: "p", board: "b1", at: noon, question: "q", outcome: .answered)
        let line = try JSONEncoder().encode(run)
        #expect(String(decoding: line, as: UTF8.self).contains(#""board":"b1""#))
        #expect(parseOperatorRuns(line) == [run])
        let without = try JSONEncoder().encode(OperatorRun(id: "y", card: "CF-1", project: "p", at: noon, question: "q", outcome: .answered))
        #expect(!String(decoding: without, as: UTF8.self).contains("board"))
        let readme = try String(contentsOf: operatorReadme, encoding: .utf8)
        #expect(readme.contains("`board`") && readme.contains("idBoard"))
    }

    @Test("Operator escalation strict parse of the README example") func escalationParse() throws {
        let ask = try readmeBlock("operator-escalation")
        let escalation = try #require(parseOperatorEscalation(ask))
        #expect(escalation.question == "Charge the new export by page or by file?")
        #expect(escalation.category == "product" && escalation.kind == .product)
        #expect(escalation.evidence == ["Sources/Export/Exporter.swift:40 writes one file per order."])
        #expect(escalation.recommendation == "Charge by file; pages vary too much between customers.")
        #expect(escalation.options == ["Charge by file", "Charge by page"])
        #expect(escalation.split == "Ship export without billing first, then a card for billing.")

        // Without Recommendation: or without Options: it is not the Operator's.
        let lines = ask.components(separatedBy: "\n")
        let noRecommendation = lines.filter { !$0.hasPrefix("Recommendation:") }.joined(separator: "\n")
        #expect(parseOperatorEscalation(noRecommendation) == nil)
        let noOptions = lines.filter { !$0.hasPrefix("Options:") && !$0.hasPrefix("1. ") && !$0.hasPrefix("2. ") }
            .joined(separator: "\n")
        #expect(parseOperatorEscalation(noOptions) == nil)
        let optionsHeaderOnly = lines.filter { !$0.hasPrefix("1. ") && !$0.hasPrefix("2. ") }.joined(separator: "\n")
        #expect(parseOperatorEscalation(optionsHeaderOnly) == nil)
        let emptyQuestion = ask.replacingOccurrences(of: "Operator escalated: Charge the new export by page or by file?",
                                                     with: "Operator escalated:  ")
        #expect(parseOperatorEscalation(emptyQuestion) == nil)
        #expect(parseOperatorEscalation("") == nil)

        // Split: is optional; an unknown category keeps its text; text before the ask is ignored.
        let noSplit = try #require(parseOperatorEscalation(lines.filter { !$0.hasPrefix("Split:") }.joined(separator: "\n")))
        #expect(noSplit.split == nil && noSplit.options.count == 2)
        let odd = try #require(parseOperatorEscalation("Needs you\n\n" + ask.replacingOccurrences(of: ": product", with: ": taste")))
        #expect(odd.category == "taste" && odd.kind == nil)
        // A dash list is not numbered options.
        let dashed = ask.replacingOccurrences(of: "1. ", with: "- ").replacingOccurrences(of: "2. ", with: "- ")
        #expect(parseOperatorEscalation(dashed) == nil)
    }

    @Test("Operator answer parse of the README example") func answerParse() throws {
        let comment = try readmeBlock("operator-answer")
        let answer = try #require(parseOperatorAnswer(comment))
        #expect(answer.answer == "Use the existing retry helper.")
        #expect(answer.evidence == ["Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.",
                                    "Tests/NetTests/RetryTests.swift covers it."])
        // CRLF from a card comment reads the same.
        #expect(parseOperatorAnswer(comment.replacingOccurrences(of: "\n", with: "\r\n")) == answer)
        // No evidence, or no answer text, is not the Operator's.
        #expect(parseOperatorAnswer("Operator answer: Use it.") == nil)
        #expect(parseOperatorAnswer("Operator answer: Use it.\nEvidence:\n") == nil)
        #expect(parseOperatorAnswer("Operator answer:\nEvidence:\n- a") == nil)
        #expect(parseOperatorAnswer("Some other comment\n- a") == nil)
        // An escalation is not an answer.
        #expect(parseOperatorAnswer(try readmeBlock("operator-escalation")) == nil)
    }

    @Test("Operator README documents the agent output and the categories") func readmeContract() throws {
        let decision = try readmeBlock("operator-agent-decision")
        #expect(decision.hasPrefix("DECISION: ") && decision.contains("\nEVIDENCE:\n- "))
        let escalate = try readmeBlock("operator-agent-escalate")
        for label in ["ESCALATE: ", "\nCATEGORY: ", "\nRECOMMENDATION: ", "\nOPTIONS:\n- ", "\nSPLIT: "] {
            #expect(escalate.contains(label), "\(label)")
        }
        let readme = try String(contentsOf: operatorReadme, encoding: .utf8)
        for category in OperatorCategory.allCases { #expect(readme.contains("`\(category.rawValue)`"), "\(category)") }
        #expect(readme.contains("operator/runs.jsonl") && readme.contains("s.operator.until"))
    }

    @Test("Operator F1 a malformed or impossible timestamp skips the line, in at and in endedAt") func strictTimestamps() {
        func line(_ id: String, at: String = "2026-12-27T14:00:00Z", endedAt: String? = nil) -> String {
            let ended = endedAt.map { #","endedAt":"\#($0)""# } ?? ""
            return #"{"v":1,"id":"\#(id)","card":"CF-1","project":"p","at":"\#(at)"\#(ended),"question":"q","outcome":"failed"}"#
        }
        let bad = ["2026-12-27T14:00:00Zgarbage", "2026-02-30T14:00:00Z", "2025-02-29T00:00:00Z", "2026-13-01T00:00:00Z",
                   "2026-12-27T24:00:00Z", "2026-12-27T14:60:00Z", "2026-12-27T14:00:60Z", "2026-12-27 14:00:00Z",
                   "2026-12-27T14:00:00", "2026-12-27T14:00:00.Z", "2026-12-27T14:00:00+0100", "2026-12-27T14:00:00+24:00",
                   " 2026-12-27T14:00:00Z", "2026-12-27", "２026-12-27T14:00:00Z"]
        for text in bad {
            #expect(operatorDate(text) == nil, "\(text)")
            #expect(parseOperatorRuns(Data(line("x", at: text).utf8)).isEmpty, "at \(text)")
            #expect(parseOperatorRuns(Data(line("x", endedAt: text).utf8)).isEmpty, "endedAt \(text)")
        }
        #expect(operatorDate("2028-02-29T00:00:00Z") != nil)
        #expect(operatorDate("2026-12-27T14:00:00.250Z") == iso("2026-12-27T14:00:00Z").addingTimeInterval(0.25))
        #expect(operatorDate("2026-12-27T15:30:00+01:30") == iso("2026-12-27T14:00:00Z"))
        #expect(operatorDate("2026-12-27T14:00:00-03:00") == iso("2026-12-27T17:00:00Z"))
        let file = [line("a"), line("b", endedAt: "2026-02-30T14:00:00Z"), line("c", endedAt: "2026-12-27T14:05:00Z")]
        #expect(parseOperatorRuns(Data(file.joined(separator: "\n").utf8)).map(\.id) == ["a", "c"])
    }

    @Test("Operator F2 a line that is not strict JSON is skipped and its neighbours still parse") func strictJSON() {
        let good = #"{"v":1,"id":"a","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#
        func with(_ id: String) -> String { good.replacingOccurrences(of: #""id":"a""#, with: #""id":"\#(id)""#) }
        let broken = [
            #"{"v":1,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed",}"#,
            #"{"v":1,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed","evidence":["e",]}"#,
            #"{"v":1,,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#,
            #"{"v":01,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#,
            #"{"v":1,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"} {}"#,
            #"{"v":1,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q\x","outcome":"failed"}"#,
            #"{"v":1 "id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#,
            #"[{"v":1,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}]"#,
        ]
        for line in broken {
            #expect(!operatorStrictJSON(Data(line.utf8)), "\(line)")
            let file = [with("before"), line, with("after")].joined(separator: "\n")
            #expect(parseOperatorRuns(Data(file.utf8)).map(\.id) == ["before", "after"], "\(line)")
        }
        // Valid JSON in all its forms still reads.
        let fancy = #" { "v" : 1 , "id":"\u0061\"b\\","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","#
            + #""question":"q","outcome":"failed","evidence":[],"options":[ "x" ],"repo":null,"extra":{"n":[-1.5E+2,true,false,null]}}"#
        #expect(operatorStrictJSON(Data(fancy.utf8)))
        #expect(parseOperatorRuns(Data(fancy.utf8)).map(\.id) == [#"a"b\"#])
    }

    @Test("Operator F2 a line with invalid UTF-8 anywhere is skipped, even in a field the reader ignores") func strictUTF8() {
        let good = #"{"v":1,"id":"a","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed"}"#
        func with(_ id: String) -> String { good.replacingOccurrences(of: #""id":"a""#, with: #""id":"\#(id)""#) }
        for raw: [UInt8] in [[0xFF], [0xC3], [0xED, 0xA0, 0x80], [0xC0, 0xAF]] {
            var line = Data(#"{"v":1,"id":"x","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed","extra":""#.utf8)
            line.append(contentsOf: raw)
            line.append(Data(#""}"#.utf8))
            #expect(!operatorStrictJSON(line), "\(raw)")
            var file = Data((with("before") + "\n").utf8)
            file.append(line)
            file.append(Data(("\n" + with("after")).utf8))
            #expect(parseOperatorRuns(file).map(\.id) == ["before", "after"], "\(raw)")
        }
        // Real UTF-8 in any field still reads.
        let accented = good.replacingOccurrences(of: #""question":"q""#, with: #""question":"Usar a função é ok? 🍒""#)
        #expect(parseOperatorRuns(Data(accented.utf8)).first?.question == "Usar a função é ok? 🍒")
    }

    @Test("Operator F6 nesting in an ignored field is read as deep as the decoder reads it") func nestingLimit() throws {
        func line(arrays: Int) -> Data {
            let deep = String(repeating: "[", count: arrays) + "0" + String(repeating: "]", count: arrays)
            return Data(#"{"v":1,"id":"a","card":"CF-1","project":"p","at":"2026-12-27T14:00:00Z","question":"q","outcome":"failed","extra":\#(deep)}"#.utf8)
        }
        for arrays in [63, 64, 200, 511] {
            #expect(operatorStrictJSON(line(arrays: arrays)), "\(arrays)")
            #expect(parseOperatorRuns(line(arrays: arrays)).map(\.id) == ["a"], "\(arrays)")
        }
        // Past the decoder's own limit both refuse, so the validator never keeps a line the decoder can't read.
        #expect((try? JSONSerialization.jsonObject(with: line(arrays: 512))) == nil)
        #expect(!operatorStrictJSON(line(arrays: 512)))
        #expect(parseOperatorRuns(line(arrays: 512)).isEmpty)
        // Very deep input is refused without blowing the stack.
        #expect(!operatorStrictJSON(line(arrays: 100_000)))
    }

    @Test("Operator F3 one escalation block: fields of a second ask never fill the first") func escalationBlock() throws {
        let ask = try readmeBlock("operator-escalation")
        let lines = ask.components(separatedBy: "\n")
        let noRecommendation = lines.filter { !$0.hasPrefix("Recommendation:") }.joined(separator: "\n")
        let second = "Operator escalated: Another question?\nWhy it is yours: cost\nEvidence:\n- e\nRecommendation: Other.\nOptions:\n1. X"
        #expect(parseOperatorEscalation(noRecommendation + "\n\n" + second) == nil)
        let noOptions = lines.filter { !$0.hasPrefix("Options:") && !$0.hasPrefix("1. ") && !$0.hasPrefix("2. ") }
        #expect(parseOperatorEscalation(noOptions.joined(separator: "\n") + "\n" + second) == nil)
        // An answer after the ask doesn't lend its evidence either.
        let noEvidence = lines.filter { !$0.hasPrefix("Evidence:") && !$0.hasPrefix("- ") }.joined(separator: "\n")
        #expect(parseOperatorEscalation(noEvidence) == nil)
        #expect(parseOperatorEscalation(noEvidence + "\nOperator answer: A\nEvidence:\n- e") == nil)
        // Without Why it is yours: it is not the Operator's.
        #expect(parseOperatorEscalation(lines.filter { !$0.hasPrefix("Why it is yours:") }.joined(separator: "\n")) == nil)
        #expect(parseOperatorEscalation(ask.replacingOccurrences(of: "Why it is yours: product", with: "Why it is yours:")) == nil)
        // A full first ask is read whole, whatever follows.
        let first = try #require(parseOperatorEscalation(ask + "\n" + second))
        #expect(first.question == "Charge the new export by page or by file?" && first.options == ["Charge by file", "Charge by page"])
        #expect(first.recommendation == "Charge by file; pages vary too much between customers.")
    }

    @Test("Operator F4 the answer's evidence must sit under the same answer") func answerBlock() {
        #expect(parseOperatorAnswer("Operator answer: A\nOperator answer: B\nEvidence:\n- e") == nil)
        #expect(parseOperatorAnswer("Operator answer: A\n\nOperator escalated: Q\nEvidence:\n- e") == nil)
        #expect(parseOperatorAnswer("Operator answer: A\nEvidence:\n- a\nOperator answer: B\nEvidence:\n- b")
            == OperatorAnswer(answer: "A", evidence: ["a"]))
    }

    @Test("Operator quiet window is an absolute time 60 minutes after the start") func quietWindow() {
        #expect(operatorQuietUntil(start: ago(60)) == noon)
        #expect(operatorRunsURL(home: URL(fileURLWithPath: "/Users/x")).path
            == "/Users/x/Library/Application Support/Cherry Flow/operator/runs.jsonl")
    }
}
