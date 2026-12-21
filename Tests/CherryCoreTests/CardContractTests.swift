import Foundation
import Testing
import CherryCore

private let validTitle = "[Storefront] Add a field"
private let validDesc = """
Repo: acme/storefront
Depends on: D1 CF-10 merged

## Acceptance criteria
- tests pass
"""

@Suite struct CardContractTests {
    @Test("passing To Do card") func passingCard() {
        #expect(toDoProblems(title: validTitle, desc: validDesc, cardExists: { $0 == "CF-10" }) == nil)

        let withNone = """
        Repo: acme/storefront
        Depends on: None

        ## Acceptance criteria
        - tests pass
        """
        #expect(toDoProblems(title: validTitle, desc: withNone, cardExists: { _ in false }) == nil)

        let withShortLink = """
        Repo: acme/storefront
        Depends on: D2 Aaaa1111 merged

        ## Acceptance criteria
        - tests pass
        """
        #expect(toDoProblems(title: validTitle, desc: withShortLink, cardExists: { $0 == "Aaaa1111" }) == nil)

        let atLimit = validDesc + String(repeating: "x", count: 8_000 - validDesc.utf16.count)
        #expect(atLimit.utf16.count == 8_000)
        #expect(toDoProblems(title: validTitle, desc: atLimit, cardExists: { $0 == "CF-10" }) == nil)
    }

    @Test("missing [Project] prefix in title") func missingTitlePrefix() {
        #expect(
            toDoProblems(title: "Add a field", desc: validDesc, cardExists: { $0 == "CF-10" })
                == "A task in To Do needs a title that starts with [Project]."
        )
        #expect(
            toDoProblems(title: "[Storefront]", desc: validDesc, cardExists: { $0 == "CF-10" })
                == "A task in To Do needs a title that starts with [Project]."
        )
    }

    @Test("missing Repo: line") func missingRepo() {
        let desc = """
        Depends on: none

        ## Acceptance criteria
        - tests pass
        """
        #expect(
            toDoProblems(title: validTitle, desc: desc, cardExists: { _ in true })
                == "A task in To Do needs a Repo: line."
        )
    }

    @Test("missing ## Acceptance criteria section") func missingAcceptanceCriteria() {
        let desc = """
        Repo: acme/storefront
        Depends on: none
        """
        #expect(
            toDoProblems(title: validTitle, desc: desc, cardExists: { _ in true })
                == "A task in To Do needs an ## Acceptance criteria section."
        )
    }

    @Test("missing Depends on: line") func missingDependsOn() {
        let desc = """
        Repo: acme/storefront

        ## Acceptance criteria
        - tests pass
        """
        #expect(
            toDoProblems(title: validTitle, desc: desc, cardExists: { _ in true })
                == "A task in To Do needs a Depends on: line (or Depends on: none)."
        )
    }

    @Test("dependency naming an unknown card") func unknownDependency() {
        let desc = """
        Repo: acme/storefront
        Depends on: D1 Zzzz9999 merged

        ## Acceptance criteria
        - tests pass
        """
        #expect(
            toDoProblems(title: validTitle, desc: desc, cardExists: { $0 == "CF-10" })
                == "A task in To Do needs a Depends on: line naming real cards (Zzzz9999 is not one)."
        )

        let unknownCF = """
        Repo: acme/storefront
        Depends on: D1 CF-99 merged

        ## Acceptance criteria
        - tests pass
        """
        #expect(
            toDoProblems(title: validTitle, desc: unknownCF, cardExists: { $0 == "CF-10" })
                == "A task in To Do needs a Depends on: line naming real cards (CF-99 is not one)."
        )

        enum LookupFailure: Error { case unavailable }
        #expect(throws: LookupFailure.self) {
            _ = try toDoProblems(title: validTitle, desc: validDesc, cardExists: { _ in throw LookupFailure.unavailable })
        }
    }

    @Test("description over 8,000 characters") func descriptionTooLong() {
        let overLimit = validDesc + String(repeating: "x", count: 8_001 - validDesc.utf16.count)
        #expect(overLimit.utf16.count == 8_001)
        #expect(
            toDoProblems(title: validTitle, desc: overLimit, cardExists: { $0 == "CF-10" })
                == "A task in To Do needs a description of at most 8,000 characters."
        )
    }

    @Test("multiple missing parts are reported together") func multipleProblems() {
        #expect(
            toDoProblems(title: "No project", desc: "", cardExists: { _ in false })
                == "A task in To Do needs a title that starts with [Project]; a Repo: line; an ## Acceptance criteria section; a Depends on: line (or Depends on: none)."
        )
    }

    @Test("S5 toDoContractRules names every To Do contract rule") func rulesText() {
        #expect(toDoContractRules.contains("[Project]"))
        #expect(toDoContractRules.contains("Repo:"))
        #expect(toDoContractRules.contains("## Acceptance criteria"))
        #expect(toDoContractRules.contains("Depends on:"))
        #expect(toDoContractRules.contains("Depends on: none"))
        #expect(toDoContractRules.contains("real cards"))
        #expect(toDoContractRules.contains("8,000"))
    }

    @Test("T2 regras do contrato: toDoContractRules holds the credential line") func credentialRule() {
        #expect(toDoContractRules.contains(#""$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow" run --card <card id> -- <command>"#))
        #expect(toDoContractRules.contains(#""$NAME""#))
        #expect(toDoContractRules.contains("never pasted, echoed or written to the card"))
        #expect(toDoContractRules.contains("••••"))
        // F1: the variable is read by the wrapped command, not expanded by the outer shell.
        #expect(toDoContractRules.contains(#"-- sh -c 'printf "Authorization: Bearer %s" "$NAME" | curl -H @- https://example.com'"#))
        #expect(toDoContractRules.contains("Never put the expanded value in a command's arguments, where `ps` shows it"))
        // F5: the agent puts its own card id in place of <card id>.
        #expect(toDoContractRules.contains("replace `<card id>` with the id of the card you are working on"))
        #expect(toDoContractRules.contains("which your own shell expands to nothing before the wrapper runs"))
        // F2: the bare-name rule is in the short contract too.
        #expect(toDoContractRules.contains("`Needs access:` lists Cherry Flow credentials by bare NAME (such as `API_TESTE`)"))
    }

    @Test("T3 card válido continua válido: a card with Needs access: API_TESTE passes") func needsAccessName() {
        let desc = validDesc.replacingOccurrences(of: "Depends on: D1 CF-10 merged", with: "Depends on: D1 CF-10 merged\nNeeds access: API_TESTE")
        #expect(desc.contains("Needs access: API_TESTE"))
        #expect(toDoProblems(title: validTitle, desc: desc, cardExists: { $0 == "CF-10" }) == nil)
    }

    @Test("CF-501 chatCreateMetadataProblems checks Repo: and Depends on: without requiring To Do sections")
    func chatCreateMetadataValidation() {
        #expect(chatCreateMetadataProblems(desc: "Repo: acme/storefront\nDepends on: none\n\nRough idea.", cardExists: { _ in false }) == nil)
        #expect(chatCreateMetadataProblems(desc: "Repo: acme/storefront · Path: Sources\nDepends on: D1 CF-10\n\nRough idea.", cardExists: { $0 == "CF-10" }) == nil)
        #expect(chatCreateMetadataProblems(desc: "Repo: acme/storefront\nDepends on: D1 Aaaa1111 merged", cardExists: { $0 == "Aaaa1111" }) == nil)

        // Blank Repo: followed by newline, Repo: none, and placeholder Repo: are rejected.
        for badRepo in ["Depends on: none", "Repo:\nDepends on: none", "Repo:   \nDepends on: none", "Repo: none\nDepends on: none", "Repo: <owner/repo>\nDepends on: none", "Repo: TBD\nDepends on: none"] {
            let problem = chatCreateMetadataProblems(desc: badRepo, cardExists: { _ in true })
            #expect(problem?.contains("Repo:") == true, "Expected Repo: failure for: \(badRepo)")
            #expect(toDoProblems(title: validTitle, desc: badRepo + "\n\n## Acceptance criteria\n- ok", cardExists: { _ in true })?.contains("Repo:") == true)
        }

        // Missing, blank, translated, unformatted, and unknown Depends on: values are rejected.
        for badDep in ["Repo: acme/storefront", "Repo: acme/storefront\nDepends on:", "Repo: acme/storefront\nDepends on:   ", "Repo: acme/storefront\nDepends on: nenhuma", "Repo: acme/storefront\nDepends on: TBD", "Repo: acme/storefront\nDepends on: CF-10"] {
            let problem = chatCreateMetadataProblems(desc: badDep, cardExists: { $0 == "CF-10" })
            #expect(problem?.contains("Depends on:") == true, "Expected Depends on: failure for: \(badDep)")
            #expect(toDoProblems(title: validTitle, desc: badDep + "\n\n## Acceptance criteria\n- ok", cardExists: { $0 == "CF-10" })?.contains("Depends on:") == true)
        }

        let unknown = chatCreateMetadataProblems(desc: "Repo: acme/storefront\nDepends on: D1 CF-99", cardExists: { $0 == "CF-10" })
        #expect(unknown == "A new card needs a Depends on: line naming real cards (CF-99 is not one).")

        let missingBoth = chatCreateMetadataProblems(desc: "Rough idea.", cardExists: { _ in false })
        #expect(missingBoth == "A new card needs a Repo: line; a Depends on: line (or Depends on: none).")
    }
}
