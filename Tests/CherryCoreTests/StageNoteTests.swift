import Foundation
import Testing
@testable import CherryCore

// Step 12, part A: reading the stage agent's CARD NOTE, old and new formats (decision 3).

@Suite struct StageNoteTests {
    @Test("an old note: link, numbered steps on the lines below, pins, one evidence line per scenario") func oldNote() {
        let text = """
        CARD NOTE:
        Link: http://localhost:3000/cart
        Steps:
        1. Open the shop and add two things to the cart.
        2. Close the tab and open it again.
        Pinned: acme/storefront@abc1234def
        Pinned: acme/shop-api@9f8e7d6
        Evidence: S1: added 2 items, reopened, the cart showed 2 items (log: cart restored id=42)
        Evidence: S2: signed in on another browser, the cart was there
        RESULT: STAGE READY
        """
        let n = parseStageNote(text)
        #expect(n.link == "http://localhost:3000/cart")
        #expect(n.steps == ["Open the shop and add two things to the cart.", "Close the tab and open it again."])
        #expect(n.pins == ["acme/storefront@abc1234def", "acme/shop-api@9f8e7d6"])
        #expect(n.scenarios["S1"]?.evidence == "added 2 items, reopened, the cart showed 2 items (log: cart restored id=42)")
        #expect(n.scenarios["S2"]?.evidence == "signed in on another browser, the cart was there")
        #expect(n.needs.isEmpty && n.rollback == nil)
        #expect(n.scenarios["S1"]?.tryText == nil && n.scenarios["S1"]?.proof == [])
    }

    @Test("a new note: needs, try, expect, a fenced proof kept as text, a screenshot proof, rollback") func newNote() {
        let text = """
        CARD NOTE:
        Link: https://staging.example.com/cart
        Needs: Tailscale on
        Needs: a test account (shop-test@example.com)
        Steps: 1. Open the cart. 2. Add a lamp. 3. Reload.
        Pinned: acme/storefront@abc1234
        Try: S1: add a lamp, then reload the page
        Expect: S1: the lamp is still in the cart
        Proof: S1: curl -s https://staging.example.com/api/cart
        ```
        {"items":[{"name":"lamp"}]}
        HTTP 200
        ```
        Proof: S1: screenshot /Users/sam/Library/Application Support/Cherry Flow/proof/CF-12/s1.png
        Proof: S2: screenshot ~/Desktop/s2.png
        Proof: S2: screenshot /tmp/notes.txt
        Evidence: S1: reloaded, the lamp stayed
        Rollback: acme/storefront@0011223
        """
        let n = parseStageNote(text)
        #expect(n.needs == ["Tailscale on", "a test account (shop-test@example.com)"])
        #expect(n.steps == ["Open the cart.", "Add a lamp.", "Reload."])
        #expect(n.scenarios["S1"]?.tryText == "add a lamp, then reload the page")
        #expect(n.scenarios["S1"]?.expect == "the lamp is still in the cart")
        #expect(n.scenarios["S1"]?.proof == [
            .text("curl -s https://staging.example.com/api/cart\n{\"items\":[{\"name\":\"lamp\"}]}\nHTTP 200"),
            .screenshot(path: "/Users/sam/Library/Application Support/Cherry Flow/proof/CF-12/s1.png"),
        ])
        // Not absolute, or not an image: text.
        #expect(n.scenarios["S2"]?.proof == [.text("screenshot ~/Desktop/s2.png"), .text("screenshot /tmp/notes.txt")])
        #expect(n.scenarios["S1"]?.evidence == "reloaded, the lamp stayed")
        #expect(n.rollback == "acme/storefront@0011223")
    }

    @Test("Builder | prefixes, bullets, bold labels and lower-case labels") func decorated() {
        let text = """
        Builder | **CARD NOTE:**
        Builder | - **Link:** http://localhost:5173
        Builder | * **needs**: the iPad on the same network
        Builder | - **Steps:**
        Builder |   1) Open the app on the iPad
        Builder |   2) Tap Cart
        Builder | - **Pinned:** acme/storefront@abc1234
        Builder | - **TRY:** (S1) tap Cart twice
        Builder | - **Expect:** s1 - one cart, not two
        Builder | - **Evidence:** S1 - tapped twice, one cart
        """
        let n = parseStageNote(text)
        #expect(n.link == "http://localhost:5173")
        #expect(n.needs == ["the iPad on the same network"])
        #expect(n.steps == ["Open the app on the iPad", "Tap Cart"])
        #expect(n.pins == ["acme/storefront@abc1234"])
        #expect(n.scenarios["S1"]?.tryText == "tap Cart twice")
        #expect(n.scenarios["S1"]?.expect == "one cart, not two")
        #expect(n.scenarios["S1"]?.evidence == "tapped twice, one cart")
    }

    @Test("junk around the note is left out; unknown labels are ignored; steps stop at a blank line before other text") func junk() {
        let text = """
        I checked out acme/storefront at the pinned commit and ran the dev server.
        Everything looked fine.

        CARD NOTE:
        Link: http://localhost:3000
        Owner: the shop team
        Steps:
        1. Open the shop.

        2. Add a lamp.

        That was all I could check. Pinned: not a pin line
        Pinned: acme/storefront@nothex
        Evidence: S1: works
        Evidence: no scenario id here
        RESULT: STAGE READY
        """
        let n = parseStageNote(text)
        #expect(n.link == "http://localhost:3000")
        #expect(n.steps == ["Open the shop.", "Add a lamp."])
        #expect(n.pins.isEmpty)
        #expect(Array(n.scenarios.keys) == ["S1"])
        #expect(n.scenarios["S1"]?.evidence == "works")
    }

    @Test("steps end at the next known label even without a blank line") func stepsEndAtLabel() {
        let n = parseStageNote("Steps:\n1. Open it\n2. Look\nPinned: acme/a@abc1234\nRESULT: STAGE READY")
        #expect(n.steps == ["Open it", "Look"])
        #expect(n.pins == ["acme/a@abc1234"])
        // A number inside a step is not a new step.
        #expect(parseStageNote("Steps: 1. Open port 8080. 2. Wait 5 s").steps == ["Open port 8080.", "Wait 5 s"])
    }

    @Test("two CARD NOTE blocks: the last value wins for single fields") func twoBlocks() {
        let text = """
        CARD NOTE:
        Link: http://localhost:3000
        Steps: 1. Old step
        Pinned: acme/storefront@abc1234
        Evidence: S1: first try failed
        Expect: S1: one cart

        Fixed the port and ran again.

        CARD NOTE:
        Link: http://localhost:3001
        Steps: 1. New step
        Pinned: acme/storefront@def5678
        Evidence: S1: works now
        """
        let n = parseStageNote(text)
        #expect(n.link == "http://localhost:3001")
        #expect(n.steps == ["New step"])
        #expect(n.pins == ["acme/storefront@def5678"])
        #expect(n.scenarios["S1"]?.evidence == "works now")
        #expect(n.scenarios["S1"]?.expect == "one cart")
    }

    @Test("a fenced proof is capped at 40 lines") func longProof() {
        let body = (1...60).map { "line \($0)" }.joined(separator: "\n")
        let n = parseStageNote("Proof: S3: npm test\n```\n\(body)\n```\nEvidence: S3: green")
        guard case .text(let t)? = n.scenarios["S3"]?.proof.first else { Issue.record("no proof"); return }
        let lines = t.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.first == "npm test" && lines.count == 41 && lines.last == "line 40")
        #expect(n.scenarios["S3"]?.evidence == "green")
    }

    @Test("an empty or unrelated text gives an empty note") func empty() {
        #expect(parseStageNote("") == StageNote())
        #expect(parseStageNote("Looks good to me.\nRESULT: STAGE READY") == StageNote())
    }

    @Test("Needs: none (or n/a, -) means no need; Proof: none (why) stays as text") func noneValues() {
        let n = parseStageNote("Needs: none\nNeeds: None.\nNeeds: n/a\nNeeds: -\nNeeds: the iPad\nProof: S1: none (nothing to show on a CLI change)")
        #expect(n.needs == ["the iPad"])
        #expect(n.scenarios["S1"]?.proof == [.text("none (nothing to show on a CLI change)")])
        #expect(parseStageNote("Needs: none").needs.isEmpty)
    }
}
