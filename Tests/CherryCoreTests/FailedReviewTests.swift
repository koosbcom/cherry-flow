import Foundation
import Testing
@testable import CherryCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let review = """
1. [src/checkout/cart.py:343](/Users/someone/cart.py:343) **AC3.** The total drops a line.
   To pass:
   1. Count every line.
   - Keep the order.
2. `src/checkout/tax.py:12` (AC2, TAX-18.b) A rounded tax is accepted.
3) **AC1, R10.j / T57.** The text matcher misses a case.

Follow-ups (not blocking):
1. An old logger writes names. -> Clean it up
"""
private func at(_ minutes: Double, _ text: String) -> TrelloComment { TrelloComment(at: ago(minutes), text: text) }
private func asked(_ findings: String, at minutes: Double = 5) -> TrelloComment { at(minutes, "Dispatcher | Sergio ask: Verifier failed it 3 times, after a decider round. Latest findings:\n\(findings)\nReply with a comment on this card; I pass it on and resume.") }
private func failed(_ comments: [TrelloComment], full: String? = nil) -> FailedReview? { latestAsk(comments).flatMap { failedReview(ask: $0, comments: comments, full: full) } }
/// What the next reviewer sees of an answer.
private func seen(_ reply: String) -> String { String(reply.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(700)) }

@Suite struct FailedReviewTests {
    @Test("C1 splits a review into its findings") func split() {
        let f = parseFindings(review)
        #expect(f.map(\.number) == [1, 2, 3])
        #expect(f.first?.text == "[src/checkout/cart.py:343](/Users/someone/cart.py:343) **AC3.** The total drops a line.\n   To pass:\n   1. Count every line.\n   - Keep the order.")
        #expect(f.map(\.marks) == [["AC3"], ["AC2", "TAX-18.b"], ["AC1", "R10.j", "T57"]])
        #expect(f.map(\.file) == ["cart.py", "tax.py", nil])
        #expect(parseFindings("1. First\n2. Second").map(\.text) == ["First", "Second"])
        // an id far down in the explanation is not what the finding is about
        #expect(parseFindings("1. " + String(repeating: "word ", count: 60) + "AC9").first?.marks == [])
    }

    @Test("C2 leaves follow-ups out and accepts a review without numbers") func other() {
        #expect(!parseFindings(review).contains { $0.text.contains("logger") })
        for title in ["**Follow-ups (not blocking):**", "Follow-ups (not blocking)", "## Follow-up", "Follow ups:"] { #expect(parseFindings("1. One\n\(title)\n- later").map(\.text) == ["One"], "\(title)") }
        let one = parseFindings("The total is wrong (AC4).\n\nIt should be 3.")
        #expect(one == [Finding(number: 1, text: "The total is wrong (AC4).\n\nIt should be 3.", marks: ["AC4"], file: nil)])
        #expect(parseFindings(" \n").isEmpty && parseFindings("Follow-ups:\n- later").isEmpty)
    }

    @Test("C3 reads the complete review from T3") func thread() throws {
        let r = t3ThreadRequest(base: URL(string: "http://127.0.0.1:4100")!, token: "TOK", thread: "thread:project:a/b")
        #expect(r.httpMethod == "GET" && r.httpBody == nil)
        #expect(r.url?.absoluteString == "http://127.0.0.1:4100/api/orchestration/threads/thread%3Aproject%3Aa%2Fb")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer TOK" && r.value(forHTTPHeaderField: "x-t3-orchestration-protocol") == "2")
        func snapshot(_ items: [[String: Any]]) throws -> Data { try JSONSerialization.data(withJSONObject: ["projection": ["turnItems": items, "runs": []]] as [String: Any]) }
        func said(_ text: String, _ type: String = "assistant_message") -> [String: Any] { ["type": type, "text": text, "runId": "r1"] }
        #expect(decodeFailedVerdict(try snapshot([said("Review this", "user_message"), said("VERDICT: FAIL\n1. old"), ["type": "command", "output": "x"], said("All checked.\n**VERDICT:** FAIL\n1. One\n2. Two\n"), ["type": "command", "text": "ls"]])) == "1. One\n2. Two")
        #expect(decodeFailedVerdict(try snapshot([said("VERDICT: PASS")])) == nil)
        #expect(decodeFailedVerdict(try snapshot([said("VERDICT: FAIL\n1. One\nVERDICT: PASS")])) == nil)
        #expect(decodeFailedVerdict(try snapshot([said("VERDICT: FAIL\n1. One"), said("Look again", "user_message")])) == nil)
        #expect(decodeFailedVerdict(try snapshot([])) == nil && decodeFailedVerdict(json("{}")) == nil && decodeFailedVerdict(json("nope")) == nil)
    }

    @Test("C4 never works with half a review") func whole() {
        let short = failed([asked(review)])
        #expect(short?.problem == nil && short?.findings.count == 3)
        let full = "1. First " + String(repeating: "a", count: 1000) + "\n2. Second " + String(repeating: "b", count: 1000) + "\n3. Third"
        let cut = asked(String(full.prefix(1500)))
        let alone = failed([cut])
        #expect(alone?.problem?.isEmpty == false && alone?.reply(fixing: [1], rest: .leaveOut) == nil)
        let both = failed([cut], full: full)
        #expect(both?.problem == nil && both?.findings.map(\.number) == [1, 2, 3])
        #expect(both?.reply(fixing: [2], rest: .leaveOut)?.contains(String(repeating: "b", count: 1000)) == true)
        let another = failed([cut], full: "1. Something else\n2. Entirely")
        #expect(another?.problem?.isEmpty == false && another?.findings.contains { $0.text == "Entirely" } == false)
        #expect(failed([at(5, "Dispatcher | Sergio ask: Builder asks: Verifier failed it?")]) == nil)
        #expect(failed([at(5, "Dispatcher | Sergio ask: Verifier failed it 3 times. Decide what the builder should do in one last round, or escalate.\nDecider escalated: it needs a permission.")]) == nil)
    }

    @Test("C5 counts failed reviews from the dispatcher's own comments") func count() {
        let comments = [
            at(90, "Dispatcher | Verifier: FAIL (send-back 1/2). Findings sent to builder:\n1. **AC3.** a"),
            at(80, "Dispatcher | Verifier: FAIL (send-back 2/2). Findings sent to builder:\n1. **AC3.** b"),
            at(70, "Dispatcher | Decider started on: Verifier failed it 3 times. Decide what the builder should do in one last round, or escalate. (T3 thread t)."),
            at(69, "Dispatcher | Sergio ask: Verifier failed it 3 times. Decide what the builder should do in one last round, or escalate.\nDecider escalated: it needs a permission."),
            at(60, "Builder | Dispatcher | Verifier: FAIL (send-back 1/2)"),
            at(50, "Dispatcher | Decider started on: Builder asks: why did the Verifier failed it (T3 thread t)."),
            at(40, "Dispatcher | Verifier started"),
            asked("1. **AC5.** c", at: 30), asked("1. **AC3.** d"),
        ]
        #expect(failed(comments)?.failures == 5)
        #expect(failed(comments.reversed())?.failures == 5)
    }

    @Test("C6 says what came back, by id and then by file") func again() {
        let before = [
            at(90, "Dispatcher | Verifier: FAIL (send-back 1/2). Findings sent to builder:\n1. `cart.py:1` **AC3.** The total drops a line.\n2. `cart.py:7` **AC3.** more"),
            asked("1. `cart.py:9` (AC3, T57) other\n2. `tax.py:4` no id", at: 50),
            asked("1. `cart.py:9` AC7 other", at: 40),
        ]
        let r = failed(before + [asked("1. `new.py:3` **AC3, T57.** again\n2. `tax.py:99` a different problem\n3. **AC8.** The total drops a line.\n4. `cart.py:2` **AC9.** x\n5. plain")])
        #expect(r?.again[1]?.contains("AC3") == true && r?.again[1]?.contains("2 earlier reviews") == true) // not 3: twice in one review is once
        #expect(r?.again[2]?.contains("tax.py") == true && r?.again[2]?.contains("1 earlier review") == true)
        #expect(r?.again[3] == nil) // the same words are not the same finding
        #expect(r?.again[4]?.contains("cart.py") == true && r?.again[4]?.contains("3 earlier reviews") == true)
        #expect(r?.again[5] == nil)
    }

    @Test("C7 the reply carries the findings to fix and names the rest") func reply() throws {
        let r = try #require(failed([asked(review)]))
        let all = try #require(r.reply(fixing: [1, 2, 3], rest: .leaveOut))
        for f in r.findings { #expect(all.contains(f.text)) }
        #expect(!all.contains("CARD NOTE") && !all.contains("logger"))
        #expect(r.reply(fixing: [1, 2, 3], rest: .newTask) == all) // there is no rest
        let some = try #require(r.reply(fixing: [1], rest: .leaveOut))
        #expect(some.contains(r.findings[0].text) && !some.contains(r.findings[1].text) && !some.contains("CARD NOTE"))
        for mark in ["AC2", "TAX-18.b", "R10.j", "T57"] { #expect(seen(some).contains(mark), "\(mark)") }
        let moved = try #require(r.reply(fixing: [1], rest: .newTask))
        #expect(moved.contains("CARD NOTE:") && moved.contains(r.findings[0].text) && seen(moved).contains("AC2"))
    }

    @Test("C8 the reply is one the dispatcher and the next reviewer understand") func understood() throws {
        let r = try #require(failed([asked(review)])), open = AnswerWindow(askAt: noon, resumeTo: "building")
        for rest in [FailedReview.Rest.leaveOut, .newTask] {
            for fix in [[1], [2, 3], [1, 2, 3]] as [Set<Int>] {
                let text = try #require(r.reply(fixing: fix, rest: rest))
                #expect(answerProblem(text, open) == nil && r.notes(fixing: fix, rest: rest).isEmpty)
                #expect(!text.lowercased().contains(/^\s*(re-run|retry|go\b)/))
            }
            #expect(r.reply(fixing: [], rest: rest) == nil && r.reply(fixing: [9], rest: rest) == nil)
        }
        let many = (1...14).map { "\($0). **AC\($0).** A fairly long description of what is wrong in this place of the code" }.joined(separator: "\n")
        let big = try #require(failed([asked(many)]))
        #expect(big.notes(fixing: [1], rest: .leaveOut).contains { $0.contains("700") })
        #expect(big.notes(fixing: Set(1...14), rest: .leaveOut).isEmpty)
    }
}
