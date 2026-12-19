import Foundation
import Testing
@testable import CherryCore

/// CF-479: the question limit he picks when he starts a feature.
@Suite struct QuestionLimitTests {
    private func prompt(_ limit: Int?) -> String {
        interviewerPrompt(project: "Garden", description: "Raised beds", attachments: [], repos: ["acme/garden"], history: "", questionLimit: limit)
    }

    @Test("CF-479 no limit keeps the interviewer prompt as it is today") func noLimitIsUnchanged() throws {
        // The golden file was written before the limit existed.
        let golden = try String(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/prompts-en/interviewer.txt"), encoding: .utf8)
        let p = interviewerPrompt(project: "Shop", description: "Keep the cart after a restart", attachments: ["https://example.com/spec"], repos: ["acme/shop-api"],
                                  history: "Gift cards: shipped", files: [PromptSamples.file], budget: 5, language: .en, questionLimit: nil)
        #expect(p == golden)
        #expect(prompt(nil) == interviewerPrompt(project: "Garden", description: "Raised beds", attachments: [], repos: ["acme/garden"], history: ""))
        #expect(!prompt(nil).contains("Limit:"))
    }

    @Test("CF-479 a limit of N puts N and the rule to stop and propose the lock in the prompt") func limitInPrompt() {
        let p = prompt(5)
        #expect(p.contains("at most 5 questions"))
        #expect(p.contains("propose the lock by question 5 at the latest; never ask more than 5"))
        #expect(p.contains("Ask the most important questions first"))
        #expect(p.contains("[NEEDS CLARIFICATION: <what is open>"))
        #expect(prompt(1).contains("at most 1 question in this interview"))
        // Only the limit line is added.
        #expect(p.replacingOccurrences(of: "\n- " + limitRule(5), with: "") == prompt(nil))
    }

    @Test("CF-479 the turn caps the budget at the limit and asks for the lock once it is reached") func turnAtLimit() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.size = .large
        #expect(interviewerTurn(draft: d) == { var e = d; e.questionLimit = nil; return interviewerTurn(draft: e) }())
        d.questionLimit = 3
        #expect(interviewerTurn(draft: d).contains("first question of about 3 for a large feature. He allows at most 3."))
        let q = { (i: Int) in FeatureQuestion(id: "Q\(i)", text: "q\(i)", why: "", recommended: .init(label: "a"), alternatives: []) }
        d.asked = [q(1), q(2), q(3)]
        let a = FeatureAnswer(question: "Q3", chosen: ["a"], typed: nil, tookRecommendation: true, at: noon)
        let t = interviewerTurn(answer: a, draft: d)
        #expect(t.contains("reached his limit: reply with `proposeLock` now and ask nothing more"))
        #expect(t.contains("[NEEDS CLARIFICATION"))
    }

    @Test("CF-479 the form refuses zero, negatives and text, and takes empty as no limit") func parsing() {
        #expect(parseQuestionLimit("") == .none)
        #expect(parseQuestionLimit("  ") == .none)
        #expect(parseQuestionLimit("No limit") == .none)
        #expect(parseQuestionLimit("sem limite") == .none)
        #expect(parseQuestionLimit("5") == .limit(5))
        #expect(parseQuestionLimit(" 12 ") == .limit(12))
        for bad in ["0", "-3", "abc", "3.5", "+4", "٣", "99999999999999999999999"] { #expect(parseQuestionLimit(bad) == .invalid, "\(bad)") }
        var form = FeatureStartForm(project: "Garden", text: "Raised beds")
        #expect(form.ready && form.limit == .none && form.limit.value == nil)
        form.limitText = "0"
        #expect(!form.ready)
        form.limitText = "4"
        #expect(form.ready && form.limit.value == 4)
    }

    @Test("CF-479 the limit is saved with the draft and read back after a restart") func persisted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf479-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = featureDraftsFile(folder: folder, board: "Garden")
        var book = FeatureDrafts()
        var d = FeatureDraft(id: "a", project: "Garden", description: "d", at: noon)
        d.questionLimit = 6
        book.save(d)
        book.save(FeatureDraft(id: "b", project: "Garden", description: "d", at: noon))
        try saveFeatureDrafts(book, to: file)
        let loaded = try loadFeatureDrafts(from: file, now: noon).drafts
        #expect(loaded.draft("a")?.questionLimit == 6)
        #expect(loaded.draft("b")?.questionLimit == nil)
        // A draft saved before the limit existed loads with none.
        var o = try JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as! [String: Any]
        o["questionLimit"] = nil
        let old = try JSONDecoder().decode(FeatureDraft.self, from: JSONSerialization.data(withJSONObject: o))
        #expect(old.questionLimit == nil)
    }

    @Test("CF-479 the progress line never counts past the limit") func progress() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        #expect(questionCount(d) == (1, nil, true))
        d.size = .medium
        #expect(questionCount(d) == (1, 7, true))
        d.questionLimit = 10 // above the budget: the budget still shows
        #expect(questionCount(d) == (1, 7, true))
        d.questionLimit = 3
        #expect(questionCount(d) == (1, 3, false))
        d.answers = (1...5).map { FeatureAnswer(question: "Q\($0)", chosen: ["a"], typed: nil, tookRecommendation: true, at: noon) }
        let c = questionCount(d)
        #expect(c.n == 3 && c.of == 3 && !c.about)
        d.size = nil
        #expect(questionCount(d).of == 3)
    }
}
