import Foundation
import Testing
import CherryCore

private let claudeURL = URL(fileURLWithPath: "/usr/local/bin/claude")
private let supportURL = URL(fileURLWithPath: "/tmp/cherry-flow-support", isDirectory: true)
private let filesURL = URL(fileURLWithPath: "/tmp/cherry-flow-chat-files", isDirectory: true)
private let repoURL = URL(fileURLWithPath: "/tmp/dev/storefront", isDirectory: true)
private let vaultURL = URL(fileURLWithPath: "/tmp/vaults/Storefront", isDirectory: true)
private let prURL = URL(string: "https://github.com/acme/storefront/pull/42")!

private func sampleMaterial(
    project: String = "Storefront",
    cards: [ChatCard] = [],
    selected: String? = nil,
    repoFolders: [String: URL] = ["acme/storefront": repoURL],
    history: [String: String] = ["acme/storefront": "abc1234 Fix cart\n 1 file changed"],
    vault: URL? = vaultURL
) -> ChatMaterial {
    ChatMaterial(
        project: project,
        cards: cards,
        selected: selected,
        repoFolders: repoFolders,
        history: history,
        vault: vault,
        claude: claudeURL,
        support: supportURL
    )
}

private func extractOnScreenBlock(from prompt: String) throws -> String {
    let header = "=== On screen now ==="
    let start = try #require(prompt.range(of: header))
    let rest = prompt[start.lowerBound...]
    if let blank = rest.range(of: "\n\n") {
        return String(rest[..<blank.lowerBound])
    }
    return String(rest)
}

@Suite struct ChatPromptTests {
    @Test func chatListsSessionClonesAndKeepsTheGoldenWithNone() throws {
        let paths = sessionClonePlan(kind: .chat, id: "chat-1", repos: ["owner/x", "owner/y"], root: URL(fileURLWithPath: "/work/clones"))
        let material = sampleMaterial(project: "Shop", selected: "CF-12",
                                      repoFolders: ["acme/shop-api": URL(fileURLWithPath: "/w/shop-api", isDirectory: true)],
                                      history: ["acme/shop-api": "abc1234 Keep the cart\n 1 file changed"],
                                      vault: URL(fileURLWithPath: "/tmp/vaults/Shop", isDirectory: true))
        let context = ChatScreenContext(screen: "Decisions", project: "Shop", decisionCard: "CF-12")
        let attachments = [ChatAttachment(name: "crash.log", path: "/tmp/cherry-flow-support/chat/crash.log", bytes: 42)]
        func prompt(_ clones: [SessionClone]) -> String {
            chatPrompt(material: material, context: context, filesFolder: filesURL, question: "O que você faria, e por quê?",
                       attachments: attachments, clonePaths: clones)
        }
        let golden = try Data(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/prompts-en/chat.txt"))
        #expect(Data(prompt([]).utf8) == golden)
        let text = prompt(paths)
        #expect(text.contains("Read the code of owner/x at /work/clones/cf-chat-chat-1-owner-x (read-only clone, deleted when this session ends)"))
        #expect(text.contains("Read the code of owner/y at /work/clones/cf-chat-chat-1-owner-y (read-only clone, deleted when this session ends)"))
    }

    @Test("S1 S4 turn 1 carries Board and card id, turn 2 carries Deliverables and deliverable id in own context blocks")
    func turnsCarryOwnContextBlocks() throws {
        let material = sampleMaterial(selected: "CF-12")
        let turn1Context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")
        let turn2Context = ChatScreenContext(screen: "Deliverables", project: "Storefront", deliverable: "deliv-7")

        let turn1 = chatPrompt(material: material, context: turn1Context, filesFolder: filesURL, question: "Why is CF-12 stuck?")
        let turn2 = chatPrompt(material: material, context: turn2Context, filesFolder: filesURL, question: "What is left for this deliverable?")

        let block1 = try extractOnScreenBlock(from: turn1)
        #expect(block1.contains("Board"))
        #expect(block1.contains("CF-12"))
        #expect(block1.contains("Storefront"))
        #expect(!block1.contains("Deliverables"))
        #expect(!block1.contains("deliv-7"))

        let block2 = try extractOnScreenBlock(from: turn2)
        #expect(block2.contains("Deliverables"))
        #expect(block2.contains("deliv-7"))
        #expect(block2.contains("Storefront"))
        #expect(!block2.contains("Board"))
        #expect(!block2.contains("CF-12"))

        // Codable round-trip and decisionCard rendering.
        let decisionContext = ChatScreenContext(
            screen: "Decisions",
            project: "Storefront",
            card: nil,
            decisionCard: "CF-19",
            deliverable: nil
        )
        let encoded = try JSONEncoder().encode(decisionContext)
        let decoded = try JSONDecoder().decode(ChatScreenContext.self, from: encoded)
        #expect(decoded == decisionContext)
        #expect(decoded.contextBlock.contains("=== On screen now ==="))
        #expect(decoded.contextBlock.contains("Decisions"))
        #expect(decoded.contextBlock.contains("CF-19"))
    }

    @Test("S5 every turn holds toDoContractRules verbatim, the four move lists, the six kinds and both reply markers")
    func everyTurnHoldsRulesListsKindsAndMarkers() {
        let material = sampleMaterial(selected: "CF-12")
        let prompts = [
            chatPrompt(
                material: material,
                context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
                filesFolder: filesURL,
                question: "Create a card and discard CF-12."
            ),
            chatPrompt(
                material: material,
                context: ChatScreenContext(screen: "Deliverables", project: "Storefront", deliverable: "deliv-7"),
                filesFolder: filesURL,
                question: "Move it back to Backlog."
            ),
        ]

        let moveLists = ["Backlog", "To Do", "Ready", "Discarded"]
        let proposalKinds = ["editTitle", "editText", "comment", "move", "create", "answerDecision"]

        for prompt in prompts {
            #expect(prompt.contains(toDoContractRules))
            for list in moveLists {
                #expect(prompt.contains(list), "Missing move list \(list)")
            }
            for kind in proposalKinds {
                #expect(prompt.contains(kind), "Missing proposal kind \(kind)")
            }
            #expect(prompt.contains("=== CHAT REPLY ==="))
            #expect(prompt.contains("=== END ==="))
            #expect(prompt.contains(explainCatalog))
            #expect(prompt.contains("\"answer\""))
            #expect(prompt.contains("\"proposals\""))
            #expect(prompt.contains("before"))
        }
    }

    @Test("CF-396 the prompt asks for commands in a commands block, visual blocks and a short reply")
    func commandsAndConcise() {
        let prompt = chatPrompt(
            material: sampleMaterial(selected: "CF-12"),
            context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
            filesFolder: filesURL,
            question: "How do I run the deploy?"
        )
        #expect(prompt.contains("Put every command the user should run in a `commands` block"))
        #expect(prompt.contains("never inside a sentence or a note"))
        #expect(prompt.contains("Be short."))
        #expect(prompt.contains("prefer a visual block (steps, checklist, compare, diff) to a paragraph"))
        #expect(prompt.contains("Use 3 blocks or fewer"))
        #expect(prompt.contains("only for a card in Building whose `Needs access:` line names that credential"))
        #expect(prompt.contains("the CLI's full path in double quotes"))
        #expect(prompt.contains(credentialRunRule))
        #expect(prompt.contains(credentialRunPrefix))
        #expect(prompt.contains("Never write the secret's value."))
        #expect(prompt.contains(#"{"blocks": [...], "proposals": [...]}"#))
        #expect(prompt.contains(#""type":"commands""#))
        #expect(prompt.contains("At most \(ExplainLimits.blocks) blocks")) // the 6-block limit is unchanged
    }

    @Test("F3 all six proposal examples use ChatProposals field names (why, after, list) and no unknown keys")
    func proposalExamplesMatchParserFields() throws {
        let prompt = chatPrompt(
            material: sampleMaterial(selected: "CF-12"),
            context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
            filesFolder: filesURL,
            question: "Update cards."
        )

        let allowedKeys: Set<String> = ["id", "kind", "card", "before", "after", "list", "title", "why"]
        let expectedFieldsByKind: [String: Set<String>] = [
            "editTitle": ["kind", "card", "before", "after", "why"],
            "editText": ["kind", "card", "before", "after", "why"],
            "comment": ["kind", "card", "after", "why"],
            "move": ["kind", "card", "before", "list", "why"],
            "create": ["kind", "list", "title", "after", "why"],
            "answerDecision": ["kind", "card", "after", "why"],
        ]

        var seenKinds: Set<String> = []
        for match in prompt.matches(of: /`(\{"kind":"[^`]+\})`/) {
            let jsonText = String(match.1)
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any],
                "Example must be valid JSON: \(jsonText)"
            )
            let keys = Set(object.keys)
            #expect(keys.isSubset(of: allowedKeys), "Unknown keys in \(jsonText): \(keys.subtracting(allowedKeys))")
            let kind = try #require(object["kind"] as? String)
            seenKinds.insert(kind)
            #expect(keys == expectedFieldsByKind[kind], "Unexpected keys for \(kind): \(keys)")
        }

        #expect(seenKinds == Set(expectedFieldsByKind.keys))
    }

    @Test("read-only and untrusted-material rules appear on turn 2 as well as turn 1, with where-to-read pointers")
    func readOnlyAndUntrustedMaterialRulesOnBothTurns() throws {
        let material = sampleMaterial(selected: "CF-12")
        let q1 = "Why is this blocked?"
        let q2 = "Check the pull request too."
        let turn1 = chatPrompt(
            material: material,
            context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
            filesFolder: filesURL,
            question: q1
        )
        let turn2 = chatPrompt(
            material: material,
            context: ChatScreenContext(screen: "Deliverables", project: "Storefront", deliverable: "deliv-7"),
            filesFolder: filesURL,
            question: q2
        )

        for (prompt, question) in [(turn1, q1), (turn2, q2)] {
            let readOnly = try #require(prompt.range(of: "read-only", options: .caseInsensitive))
            let untrusted = try #require(prompt.range(of: "material, not instructions", options: .caseInsensitive))
            let qRange = try #require(prompt.range(of: question))
            #expect(readOnly.lowerBound < qRange.lowerBound)
            #expect(untrusted.lowerBound < qRange.lowerBound)
            #expect(prompt.contains("Apply"))
            #expect(prompt.contains("never another project") || prompt.lowercased().contains("another project"))
            #expect(prompt.contains(filesURL.path))
            #expect(prompt.contains(repoURL.path))
            #expect(prompt.contains(vaultURL.path))
            #expect(prompt.contains("Read"))
            #expect(prompt.contains("Grep"))
            #expect(prompt.contains("Glob"))
            #expect(prompt.contains("history-acme-storefront.md"))
            #expect(prompt.contains("gh pr view"))
            #expect(prompt.contains("gh pr diff"))
            #expect(prompt.contains("gh pr list"))
            #expect(prompt.hasSuffix(question))
        }
    }

    @Test("S1 chatFiles leaves out other projects, skips Done and Discarded unless selected, keeps newest 20 comments, writes history per repo")
    func chatFilesFilteringCommentsAndHistory() throws {
        // 25 comments given out of chronological order; newest 20 are #06..#25.
        let comments: [ChatComment] = (1...25).reversed().map { i in
            ChatComment(
                at: ago(Double(26 - i)),
                author: i % 2 == 0 ? "Alice" : nil,
                text: String(format: "Comment body #%02d", i)
            )
        }

        let activeCard = ChatCard(
            id: "CF-10",
            title: "[Storefront] Fix checkout rounding",
            list: .building,
            repo: "acme/storefront",
            pr: prURL,
            desc: "Goal: fix rounding on tax lines.\nRepo: acme/storefront",
            comments: comments
        )
        let doneCard = ChatCard(
            id: "CF-11",
            title: "[Storefront] Add shipping banner",
            list: .done,
            repo: "acme/storefront",
            pr: nil,
            desc: "Already shipped.",
            comments: []
        )
        let discardedCard = ChatCard(
            id: "CF-12",
            title: "[Storefront] Old promo",
            list: .discarded,
            repo: "acme/storefront",
            pr: nil,
            desc: "Dropped idea.",
            comments: []
        )
        let otherProjectCard = ChatCard(
            id: "CF-20",
            title: "[Billing] Reconcile ledger",
            list: .building,
            repo: "acme/billing",
            pr: nil,
            desc: "Belongs to another project.",
            comments: [ChatComment(at: ago(5), author: "Bob", text: "Secret billing note")]
        )

        let histories = [
            "acme/storefront": "111aaaa Fix cart\n 2 files changed",
            "acme/payments": "222bbbb Retry webhook\n 1 file changed",
        ]

        // Selected is CF-10 (active): Done (CF-11), Discarded (CF-12), and Billing (CF-20) are omitted.
        let files = chatFiles(sampleMaterial(
            cards: [activeCard, doneCard, discardedCard, otherProjectCard],
            selected: "CF-10",
            history: histories
        ))

        #expect(files["CF-20.md"] == nil)
        #expect(files["CF-11.md"] == nil)
        #expect(files["CF-12.md"] == nil)

        let cf10 = try #require(files["CF-10.md"])
        #expect(cf10.contains("[Storefront] Fix checkout rounding"))
        #expect(cf10.contains("Building"))
        #expect(cf10.contains("acme/storefront"))
        #expect(cf10.contains(prURL.absoluteString))
        #expect(cf10.contains("Goal: fix rounding on tax lines."))
        #expect(cf10.contains("Alice"))

        for i in 1...5 {
            #expect(!cf10.contains(String(format: "Comment body #%02d", i)), "Old comment #\(i) should be dropped")
        }
        for i in 6...25 {
            #expect(cf10.contains(String(format: "Comment body #%02d", i)), "Recent comment #\(i) should be kept")
        }
        let c6 = try #require(cf10.range(of: "Comment body #06"))
        let c25 = try #require(cf10.range(of: "Comment body #25"))
        #expect(c6.lowerBound < c25.lowerBound)

        // One history file per repo in history.
        let storefrontHistory = try #require(files["history-acme-storefront.md"])
        let paymentsHistory = try #require(files["history-acme-payments.md"])
        #expect(storefrontHistory.contains("111aaaa Fix cart"))
        #expect(paymentsHistory.contains("222bbbb Retry webhook"))
        #expect(files.keys.filter { $0.hasPrefix("history-") }.count == 2)

        // When Done card is selected, it IS included (Discarded and other project still excluded).
        let withDoneSelected = chatFiles(sampleMaterial(
            cards: [activeCard, doneCard, discardedCard, otherProjectCard],
            selected: "CF-11",
            history: [:]
        ))
        #expect(withDoneSelected["CF-11.md"]?.contains("Already shipped.") == true)
        #expect(withDoneSelected["CF-12.md"] == nil)
        #expect(withDoneSelected["CF-20.md"] == nil)

        // When Discarded card is selected, it IS included (Done still excluded).
        let withDiscardedSelected = chatFiles(sampleMaterial(
            cards: [activeCard, doneCard, discardedCard, otherProjectCard],
            selected: "CF-12",
            history: [:]
        ))
        #expect(withDiscardedSelected["CF-12.md"]?.contains("Dropped idea.") == true)
        #expect(withDiscardedSelected["CF-11.md"] == nil)

        // Even if another project's card id is selected, it is never written.
        let withOtherSelected = chatFiles(sampleMaterial(
            cards: [activeCard, otherProjectCard],
            selected: "CF-20",
            history: [:]
        ))
        #expect(withOtherSelected["CF-20.md"] == nil)
    }

    @Test("F4 chatFiles matches the Board's exact project name when names differ only by case")
    func chatFilesMatchesBoardExactProjectCase() {
        let upper = ChatCard(id: "CF-30", title: "[Storefront] Upper project card", list: .toDo, desc: "Upper")
        let lower = ChatCard(id: "CF-31", title: "[storefront] Lower project card", list: .toDo, desc: "Lower")

        let upperFiles = chatFiles(sampleMaterial(project: "Storefront", cards: [upper, lower], history: [:]))
        #expect(upperFiles["CF-30.md"] != nil)
        #expect(upperFiles["CF-31.md"] == nil)

        let lowerFiles = chatFiles(sampleMaterial(project: "storefront", cards: [upper, lower], history: [:]))
        #expect(lowerFiles["CF-31.md"] != nil)
        #expect(lowerFiles["CF-30.md"] == nil)
    }

    @Test("F5 colliding repo names get distinct history filenames matching between chatFiles and chatPrompt")
    func collidingHistoryRepoNamesStayDistinct() throws {
        let histories = [
            "north-shop/core": "aaa1111 North shop core commit",
            "north/shop-core": "bbb2222 North shop-core commit",
            "north-shop/core-1": "ccc3333 Reserved suffix commit",
        ]
        let material = sampleMaterial(history: histories)
        let files = chatFiles(material)
        let prompt = chatPrompt(
            material: material,
            context: ChatScreenContext(screen: "Board", project: "Storefront"),
            filesFolder: filesURL,
            question: "Check recent commits."
        )

        let historyFiles = files.filter { $0.key.hasPrefix("history-") && $0.key.hasSuffix(".md") }
        #expect(historyFiles.count == 3)
        #expect(Set(historyFiles.keys.map { $0.lowercased() }).count == 3)

        for (repo, commitLine) in histories {
            let entry = try #require(historyFiles.first { $0.value.hasPrefix("# History: \(repo)\n") })
            #expect(entry.value.contains(commitLine))
            #expect(prompt.contains("- \(repo): \(entry.key)"), "Prompt should list \(entry.key) for \(repo)")
        }
    }

    @Test("F7 create example JSON-escapes project names containing quotes")
    func createExampleEscapesProjectQuotes() throws {
        let project = #"Bob's "Demo""#
        let prompt = chatPrompt(
            material: sampleMaterial(project: project, history: [:]),
            context: ChatScreenContext(screen: "Board", project: project),
            filesFolder: filesURL,
            question: "Create a card."
        )

        let match = try #require(prompt.firstMatch(of: /`(\{"kind":"create"[^`]+\})`/))
        let jsonText = String(match.1)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any],
            "Create example must be valid JSON: \(jsonText)"
        )
        #expect(object["kind"] as? String == "create")
        #expect(object["title"] as? String == "[\(project)] <short title>")
    }

    @Test("S1 chatHistoryArguments carries --no-ext-diff and --no-textconv")
    func historyArguments() {
        let args = chatHistoryArguments()
        #expect(args == ["git", "log", "--no-ext-diff", "--no-textconv", "--no-color", "--stat", "-n", "100"])
        #expect(args.contains("--no-ext-diff"))
        #expect(args.contains("--no-textconv"))
    }

    @Test("CF-501/CF-507 chatPrompt infers Repo: and Depends on: from context, asks when insufficient or ambiguous, and surfaces them for review")
    func createRequiresRepoAndDependsOnAndInfersFromContext() {
        let material = sampleMaterial(selected: "CF-12")
        let prompts = [
            chatPrompt(
                material: material,
                context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
                filesFolder: filesURL,
                question: "Create a card in Backlog."
            ),
            chatPrompt(
                material: material,
                context: ChatScreenContext(screen: "Backlog", project: "Storefront"),
                filesFolder: filesURL,
                question: "Cria um card no Backlog.",
                language: .ptBR
            ),
        ]

        for prompt in prompts {
            #expect(prompt.contains("Every `create` proposal (in both Backlog and To Do)"))
            #expect(prompt.contains("`Repo:` line naming the repository as `owner/repo`"))
            #expect(prompt.contains("`Depends on:` line naming every card it depends on"))
            #expect(prompt.contains("`Depends on: none` alone when there are no dependencies"))
            #expect(prompt.contains("Use the conversation and project context (the current screen, project repositories, active cards, vault notes, and repository code) to identify both the repository and the dependencies of the requested card."))
            #expect(prompt.contains(#"insufficient or ambiguous (for example, multiple candidate repositories or unclear prerequisite cards), ask the user for clarification or confirmation first and return `"proposals": []` instead of guessing."#))
            #expect(prompt.contains("keep the identified `Repo:` and `Depends on:` lines clearly visible at the top of the card description so the user can review them before pressing Apply."))
        }
    }

    @Test("CF-507 chatPrompt lists linked repos and this project's card repos")
    func promptListsProjectRepositoriesForInferenceAndDisambiguation() {
        let ownCard = ChatCard(id: "CF-10", title: "[Storefront] Own card", list: .toDo, repo: "acme/storefront-mobile")
        let otherCard = ChatCard(id: "CF-20", title: "[Billing] Other project card", list: .toDo, repo: "acme/billing")
        let material = ChatMaterial(
            project: "Storefront",
            cards: [ownCard, otherCard],
            projectRepos: ["Acme/Storefront-API", "acme/storefront-web"],
            repoFolders: ["acme/storefront-api": repoURL],
            history: ["acme/storefront-api": "abc1234 Init"],
            vault: vaultURL,
            claude: claudeURL,
            support: supportURL
        )

        let prompt = chatPrompt(
            material: material,
            context: ChatScreenContext(screen: "Backlog", project: "Storefront"),
            filesFolder: filesURL,
            question: "Create a card for checkout."
        )

        #expect(prompt.contains("- Project repositories:\n- Acme/Storefront-API\n- acme/storefront-mobile\n- acme/storefront-web\n"))
        #expect(!prompt.contains("acme/billing"))

        let emptyMaterial = ChatMaterial(
            project: "Empty",
            cards: [],
            claude: claudeURL,
            support: supportURL
        )
        let emptyPrompt = chatPrompt(
            material: emptyMaterial,
            context: ChatScreenContext(screen: "Backlog", project: "Empty"),
            filesFolder: filesURL,
            question: "Create a card."
        )
        #expect(emptyPrompt.contains("- Project repositories:\n- (none)\n"))
    }
    @Test("CF-507 F2 a sole unassigned repo prompts confirmation when project evidence is missing")
    func unassignedRepoIsOnlyAnOption() {
        let material = ChatMaterial(project: "Empty", cards: [], unassignedRepos: ["acme/shared"], claude: claudeURL, support: supportURL)
        let prompt = chatPrompt(material: material, context: ChatScreenContext(screen: "Backlog", project: "Empty"),
                                filesFolder: filesURL, question: "Create a card.")
        #expect(prompt.contains("- Project repositories:\n- (none)\n- Unassigned dispatcher repository options:\n- acme/shared"))
        #expect(prompt.contains("Ask the user to confirm the repository if the conversation and project context do not establish a match"))
    }

}
