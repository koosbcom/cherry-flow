import Foundation
import Testing
@testable import CherryCore

// Step 12b: the commands in a step, so he can copy them instead of selecting text.

@Suite struct StepCommandsTests {
    let open = #"open -n "/Users/sergio/dev/cherry-flow-stage-CF-230/.build/stage/Cherry Flow.app" --args --sample -AppleLanguages '(pt-BR)'"#

    @Test("a command in backticks comes out whole, and the words say where it went") func oneCommand() {
        let step = "Open the stage app in PT-BR on local sample data: `\(open)` (or set Cherry Flow to Português (Brasil) in System Settings)."
        let parts = stepParts(step)
        #expect(parts.commands == [open])
        #expect(parts.words == "Open the stage app in PT-BR on local sample data: run the command below (or set Cherry Flow to Português (Brasil) in System Settings).")
    }

    @Test("a key or a short name in backticks stays in the words") func notCommands() {
        let step = "Inspect every tab, the Go menu and Settings (`⌘,`) and the `New Feature` sheet."
        let parts = stepParts(step)
        #expect(parts.commands.isEmpty)
        #expect(parts.words == "Inspect every tab, the Go menu and Settings (⌘,) and the New Feature sheet.")
    }

    @Test("a script path is a command, and two commands keep their order") func twoCommands() {
        let step = "Optional: `/Users/sergio/dev/cherry-flow-stage-CF-230/scripts/l10n-smoke.sh`, then `swift test --filter L10n`."
        let parts = stepParts(step)
        #expect(parts.commands == ["/Users/sergio/dev/cherry-flow-stage-CF-230/scripts/l10n-smoke.sh", "swift test --filter L10n"])
        #expect(parts.words == "Optional: run the commands below.")
    }

    @Test("common command words count; a sentence in backticks does not") func words() {
        #expect(isCommand("cd ~/dev/shop && npm run dev"))
        #expect(isCommand("tailscale status"))
        #expect(isCommand("./scripts/smoke.sh --fast"))
        #expect(isCommand("defaults write com.example.app Debug -bool YES"))
        #expect(!isCommand("Saved"))
        #expect(!isCommand("Open the cart and you see two items"))
        #expect(!isCommand("⌘,"))
        #expect(!isCommand("http://localhost:3000/cart"))
    }

    @Test("a step without backticks is only words; an unclosed backtick stays as typed") func plain() {
        #expect(stepParts("Close the app.") == StepParts(words: "Close the app.", commands: []))
        #expect(stepParts("Type `open -a Safari and wait") == StepParts(words: "Type `open -a Safari and wait", commands: []))
    }

    @Test("a step that is only a command has no words left") func onlyCommand() {
        let parts = stepParts("`bash scripts/start.sh`")
        #expect(parts.commands == ["bash scripts/start.sh"])
        #expect(parts.words.isEmpty)
    }

    @Test("the plan's commands, in step order, for the box at the top") func planCommands() {
        let plan = TestPlan(phase: .testing, steps: ["Start it: `\(open)`", "Look at the menus (`⌘,`).", "Then `swift test --filter L10n`."])
        #expect(startCommands(plan) == [open, "swift test --filter L10n"])
    }
}
