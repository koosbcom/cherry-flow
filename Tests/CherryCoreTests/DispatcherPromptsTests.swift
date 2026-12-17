import Foundation
import Testing
@testable import CherryCore

@Suite struct DispatcherPromptsTests {
    // Invented stand-ins only: the sample owner and business, plus made-up nicknames no default may carry.
    static let owner = "Avery Example"
    static let business = "Acme Lending"
    static let invented = [owner, business, "Avery", "Acme", "Jordan Sample", "Northwind Loans", "Quillfield", "Bluepine Bank"]

    /// One sample value for every placeholder any role uses.
    static let sample: [String: String] = [
        "owner": owner, "business": business,
        "answer": "Use the second option.", "who": "the owner", "authority": "Technical authority only.",
        "base": "main", "card_desc": "Goal: add a button.", "card_id": "CF-1", "card_title": "Add a button",
        "card_url": "cherryflow://card/CF-1", "existing_pr": "", "local_path": "/tmp/repo", "repo": "example/repo",
        "step8": "", "head": "abc1234", "pr_url": "https://github.com/example/repo/pull/1", "ask": "Which option?",
        "decisions": "None yet.", "findings": "F1 missing test", "kind": "question", "line": "Round 2.",
        "n": "1", "questions": "Q1: which colour?", "script": "/tmp/graph.sh", "worktree": "/tmp/repo-dsp-CF-1",
        "reason": "timeout", "text": "no reply", "approved_pins": "none", "feature": "Buttons", "stage": "local",
        "repo_rules": "None.", "ledger": "F1 open", "prev_head": "def5678", "replies": "F1: FIXED",
        "scope": "Earlier findings only.", "owner_answer": "Ship it.",
    ]

    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf362-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("the 21 roles of the Node dispatcher") func roles() {
        #expect(DispatcherPrompts.roles.count == 21)
        #expect(DispatcherPrompts.roles.contains("builder"))
        #expect(DispatcherPrompts.roles.contains("verifierRecheck"))
        for role in DispatcherPrompts.roles { #expect(DispatcherPrompts.defaultText(role: role)?.isEmpty == false, "\(role)") }
    }

    @Test("T21 defaults fill every placeholder") func fillsEverything() throws {
        let none = try tempDir()
        defer { try? FileManager.default.removeItem(at: none) }
        for role in DispatcherPrompts.roles {
            let text = try DispatcherPrompts.prompt(role: role, vars: Self.sample, overridesDir: none)
            #expect(!text.contains("{{"), "\(role)")
            #expect(!text.isEmpty, "\(role)")
        }
    }

    @Test("T22 an override file wins") func overrideWins() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "Custom builder for {{card_id}} by {{owner}}.".write(to: dir.appendingPathComponent("builder.md"), atomically: true, encoding: .utf8)
        let text = try DispatcherPrompts.prompt(role: "builder", vars: Self.sample, overridesDir: dir)
        #expect(text == "Custom builder for CF-1 by Avery Example.")
        // A role with no file in the folder still gets its default.
        let verifier = try DispatcherPrompts.prompt(role: "verifier", vars: Self.sample, overridesDir: dir)
        #expect(verifier.hasPrefix("You are the independent verifier"))
    }

    @Test("T23 default prompts name nobody") func namesNobody() throws {
        let none = try tempDir()
        defer { try? FileManager.default.removeItem(at: none) }
        for role in DispatcherPrompts.roles {
            let raw = try #require(DispatcherPrompts.defaultText(role: role))
            for word in Self.invented { #expect(raw.range(of: word, options: .caseInsensitive) == nil, "\(role) has \(word)") }
            // The owner and business appear only where the placeholders were.
            let filled = try DispatcherPrompts.prompt(role: role, vars: Self.sample, overridesDir: none)
            #expect(filled.components(separatedBy: Self.owner).count == raw.components(separatedBy: "{{owner}}").count, "\(role)")
            #expect(filled.components(separatedBy: Self.business).count == raw.components(separatedBy: "{{business}}").count, "\(role)")
        }
    }

    @Test("a missing variable is named in the error") func missingVariable() throws {
        let none = try tempDir()
        defer { try? FileManager.default.removeItem(at: none) }
        var vars = Self.sample
        vars["card_id"] = nil
        vars["repo"] = nil
        #expect(throws: DispatcherPromptError.missingVariables(role: "builder", names: ["card_id", "repo"])) {
            try DispatcherPrompts.prompt(role: "builder", vars: vars, overridesDir: none)
        }
        #expect(throws: DispatcherPromptError.unknownRole("nope")) {
            try DispatcherPrompts.prompt(role: "nope", vars: vars, overridesDir: none)
        }
    }

    @Test("values are filled once, so a value holding braces stays as it is") func singlePass() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "Card: {{card_desc}}".write(to: dir.appendingPathComponent("builder.md"), atomically: true, encoding: .utf8)
        var vars = Self.sample
        vars["card_desc"] = "Depends on: D1 {{D1}}"
        #expect(try DispatcherPrompts.prompt(role: "builder", vars: vars, overridesDir: dir) == "Card: Depends on: D1 {{D1}}")
    }

    @Test("an override copied from Node fills its {{sergio}} from owner_answer") func nodeAlias() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "Answer: {{sergio}}".write(to: dir.appendingPathComponent("verifierRecheck.md"), atomically: true, encoding: .utf8)
        #expect(try DispatcherPrompts.prompt(role: "verifierRecheck", vars: Self.sample, overridesDir: dir) == "Answer: Ship it.")
    }

    @Test("the override folder is prompts in Cherry Flow's data folder") func overridesFolder() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(DispatcherPrompts.overridesDir(home: home).path == "/Users/someone/Library/Application Support/Cherry Flow/prompts")
    }
}
