import Testing
@testable import CherryCore

// Step 12d (2026-12-14): a helper wrote `CARD: <title>` on one line; the card was dropped and no fix card was created.

@Suite struct FixCardLineTests {
    @Test("the title on the CARD: line itself is read, as the PT-BR helper wrote it") func titleOnTheLine() {
        let answer = """
        S3 and S4 failed because the stage app was opened with `--sample`.

        **Assumptions, not confirmed:**
        - The real interviewer path was not run.

        CARD: [Cherry Flow] The sample feature interview and plan follow the feature's language (S3, S4 failed on local)

        Topic: Cherry Flow in Brazilian Portuguese (PT-BR)
        Type: build

        ## Goal
        Questions in PT-BR.
        """
        #expect(parseFixCard(answer) == "[Cherry Flow] The sample feature interview and plan follow the feature's language (S3, S4 failed on local)\n\nTopic: Cherry Flow in Brazilian Portuguese (PT-BR)\nType: build\n\n## Goal\nQuestions in PT-BR.")
    }

    @Test("bold and spacing around CARD: on the same line") func bold() {
        #expect(parseFixCard("**CARD:** [Shop] Fix the bar\n\n## Goal\nFull") == "[Shop] Fix the bar\n\n## Goal\nFull")
        #expect(parseFixCard("  CARD:   [Shop] Fix it  \nBody") == "[Shop] Fix it\nBody")
    }

    @Test("CARD: inside a sentence is not a card") func midSentence() {
        #expect(parseFixCard("I could not write the CARD: the code was missing.") == nil)
    }

    @Test("the last CARD: wins, in either form") func last() {
        #expect(parseFixCard("CARD: [Shop] First\nA\n\nCARD:\n[Shop] Second\nB") == "[Shop] Second\nB")
    }
}
