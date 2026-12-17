import Foundation
import Testing
@testable import CherryCore

/// CF-408: the interviewer, planner, card draft and chat prompts carry the project's free-text rules.
@Suite struct ProjectRulesPromptTests {
    let block = projectRulesBlock(project: "Storefront", rules: ProjectRules(text: "Write every commit message in English\nKeep the checkout flow under 3 screens"))!

    func material(rules: String? = nil) -> ChatMaterial {
        ChatMaterial(project: "Storefront", cards: [], claude: URL(fileURLWithPath: "/usr/bin/true"),
                     support: URL(fileURLWithPath: "/tmp/support"), projectRules: rules)
    }

    func chat(_ material: ChatMaterial) -> String {
        chatPrompt(material: material, context: ChatScreenContext(screen: "Board", project: "Storefront"),
                   filesFolder: URL(fileURLWithPath: "/tmp/files"), question: "What are the project's rules?")
    }

    func planner(rules: String? = nil) -> String {
        let deliverable = DeliverableDraft(feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart")
        guard let rules else {
            return plannerPrompt(project: "Storefront", deliverable: deliverable, research: [], repos: ["acme/shop-api"], existing: [], history: [])
        }
        return plannerPrompt(project: "Storefront", deliverable: deliverable, research: [], repos: ["acme/shop-api"], existing: [], history: [], projectRules: rules)
    }

    @Test("S5 chat prompt carries the rules and says to quote them") func chatCarriesRules() {
        let prompt = chat(material(rules: block))
        #expect(prompt.contains("Project rules\n"))
        #expect(prompt.contains(block))
        #expect(prompt.contains("When asked what the project's rules are, quote these lines."))
        #expect(prompt.contains("- Write every commit message in English"))
        // The rules sit before where to read and the question, after the rules of the chat itself.
        let rules = prompt.range(of: block)!.lowerBound
        #expect(rules > prompt.range(of: "Rules (hold on every turn):")!.lowerBound)
        #expect(rules < prompt.range(of: "=== The question ===")!.lowerBound)
    }

    @Test("S5 planner prompt carries the rules for the cards it writes") func plannerCarriesRules() {
        let prompt = planner(rules: block)
        #expect(prompt.contains("Project rules\nEvery card you write follows the project's rules below"))
        #expect(prompt.contains(block))
        #expect(prompt.range(of: block)!.lowerBound < prompt.range(of: "=== The deliverable ===")!.lowerBound)
    }

    @Test("S5 interviewer prompt carries the rules") func interviewerCarriesRules() {
        let prompt = interviewerPrompt(project: "Storefront", description: "Saved carts", attachments: [], repos: ["acme/shop-api"], history: "", projectRules: block)
        #expect(prompt.contains("Project rules\nWhat you ask, recommend and propose follows the project's rules below.\n" + block))
        #expect(prompt.range(of: block)!.lowerBound < prompt.range(of: "Project: Storefront")!.lowerBound)
    }

    @Test("S5 task draft prompt carries the rules") func taskDraftCarriesRules() {
        let prompt = taskDraftPrompt(project: "Storefront", repo: "acme/shop-api", request: "Add saved carts", cards: [], projectRules: block)
        #expect(prompt.contains("Project rules\nThe card you draft follows the project's rules below"))
        #expect(prompt.contains(block))
        #expect(prompt.range(of: block)!.lowerBound < prompt.range(of: "Open cards in this project:")!.lowerBound)
    }

    @Test("no rules leaves every prompt unchanged") func noRulesUnchanged() {
        #expect(chat(material(rules: nil)) == chatPrompt(
            material: ChatMaterial(project: "Storefront", cards: [], claude: URL(fileURLWithPath: "/usr/bin/true"), support: URL(fileURLWithPath: "/tmp/support")),
            context: ChatScreenContext(screen: "Board", project: "Storefront"), filesFolder: URL(fileURLWithPath: "/tmp/files"), question: "What are the project's rules?"))
        #expect(!chat(material(rules: nil)).contains("Project rules"))
        #expect(planner(rules: nil) == plannerPrompt(project: "Storefront", deliverable: DeliverableDraft(feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart"),
                                                    research: [], repos: ["acme/shop-api"], existing: [], history: [], projectRules: nil))
        #expect(!planner(rules: nil).contains("Project rules"))
        let interviewer = interviewerPrompt(project: "Storefront", description: "Saved carts", attachments: [], repos: [], history: "")
        #expect(interviewer == interviewerPrompt(project: "Storefront", description: "Saved carts", attachments: [], repos: [], history: "", projectRules: nil))
        #expect(!interviewer.contains("Project rules"))
        let draft = taskDraftPrompt(project: "Storefront", repo: "acme/shop-api", request: "Add saved carts", cards: [])
        #expect(draft == taskDraftPrompt(project: "Storefront", repo: "acme/shop-api", request: "Add saved carts", cards: [], projectRules: nil))
        #expect(!draft.contains("Project rules"))
        // A project with no free text gives no block, so the app passes nil.
        #expect(projectRulesBlock(project: "Storefront", rules: ProjectRules(release: true)) == nil)
    }
}
