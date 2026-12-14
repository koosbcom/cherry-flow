import CherryCore
import Foundation

/// 200 invented tasks for `--sample`: screenshots, and checking that the board scrolls smoothly.
enum SampleBoard {
    static func make(now: Date) -> (lists: [TrelloList], dispatcher: DispatcherData, t3: T3Activity, comments: [String: [TrelloComment]]) {
        let topics = [("Storefront", "Checkout"), ("Billing", "Invoices"), ("Mobile", "Offline mode"), ("Storefront", "Search"), ("Billing", "Tax rules"), ("Mobile", "Push alerts"), ("Storefront", "Accessibility")]
        let titles = ["Remember the last delivery address", "Download a year of invoices as one file", "Queue edits made without signal", "Typos still find the right product", "Show which tax rule was applied", "Quiet hours follow the phone time zone", "Cart works with a screen reader"]
        let asks = ["Builder asks: should tax be rounded per line or per invoice?\nDecider escalated: both are in use. Recommendation: Round per line.",
                    "approve to ship. Verifier PASS on 1a2b3c4; all checks: pass. Level B.",
                    "Stopped after 3 blocks. Builder is blocked (agent-error): error",
                    "Verifier run failed: the model did not answer. Reply anything to re-run verification.",
                    "No green required CI on https://github.com/acme/mobile/pull/7 after 60 min (state: none).",
                    "Verifier failed it 3 times, after a decider round. Latest findings:\n1. `src/sync/queue.swift:88` **AC3.** Two edits made at the same second lose one of them. -> Keep both, in the order they were made.\n2. `src/sync/queue.swift:120` **AC3.** An edit made while the queue is being sent is sent twice. -> Mark it before sending.\n3. `src/sync/clock.swift:14` **AC5.** The order depends on the clock of the phone. -> Use the order of the queue."]
        let plan: [(String, Int, Phase?)] = [("Backlog", 30, nil), ("To Do", 60, nil), ("Ready", 40, nil), ("Building", 5, .building), ("Verifying", 3, .verifying), ("Needs Sergio", 10, .asking), ("Done", 50, .done), ("Discarded", 2, nil)]
        var lists: [TrelloList] = [], states: [String: CardState] = [:], events: [PhaseEvent] = [], threads: [T3Thread] = [], comments: [String: [TrelloComment]] = [:], n = 0
        func ago(_ minutes: Int) -> Date { now.addingTimeInterval(-Double(minutes) * 60) }
        for (name, count, planned) in plan {
            var cards: [TrelloCard] = []
            for i in 0..<count {
                n += 1
                let link = String(format: "SMPL%04d", n), id = "sample-\(n)", (project, topic) = topics[n % topics.count]
                cards.append(TrelloCard(id: id, shortLink: link, name: "[\(project)] \(titles[n % titles.count])", desc: "Topic: \(topic)", lastActivity: ago(i * 90 + 10)))
                guard let planned else { continue }
                let ask = asks[i % asks.count], phase = planned == .asking && ask.hasPrefix("approve") ? Phase.approval : planned
                let pr = URL(string: "https://github.com/acme/\(project.lowercased())/pull/\(n)")
                states[id] = CardState(shortLink: link, repo: "acme/\(project.lowercased())", phase: phase, phaseAt: ago(i * 7 + 4), askAt: name == "Needs Sergio" ? ago(i * 47 + 19) : nil, doneAt: phase == .done ? ago(i * 90 + 10) : nil, builder: id, verifier: id, pr: pr)
                threads.append(T3Thread(id: id, updatedAt: ago(phase == .building && i == 4 ? 44 : 1), active: true))
                if phase == .done {
                    let end = i * 90 + 10
                    events += [PhaseEvent(at: ago(end + 150 + i * 3), card: link, to: .building), PhaseEvent(at: ago(end + 100), card: link, to: .approval), PhaseEvent(at: ago(end), card: link, to: .done)]
                }
                if name == "Needs Sergio" { comments[id] = (ask.hasPrefix("Verifier failed") ? [1, 2].map { TrelloComment(at: ago(i * 47 + 20 + $0 * 60), text: "Dispatcher | Verifier: FAIL (send-back \(3 - $0)/2). Findings sent to builder:\n1. `src/sync/queue.swift:40` **AC3.** Edits are sent in the wrong order.") } : []) + [TrelloComment(at: ago(i * 47 + 20), text: "Dispatcher | Sergio ask: \(ask)")] }
            }
            lists.append(TrelloList(name: name, cards: cards))
        }
        // Small features, one for each status a deliverable can have.
        for (feature, project, cards) in small {
            for (i, (title, list)) in cards.enumerated() {
                let link = "S\(feature.prefix(3).uppercased())\(i)000".prefix(8), id = "sample-\(feature)-\(i)"
                guard let at = lists.firstIndex(where: { $0.name == list }) else { continue }
                lists[at].cards.append(TrelloCard(id: id, shortLink: String(link), name: "[\(project)] \(title)", desc: "Topic: \(feature)\nRepo: acme/\(project.lowercased())", lastActivity: ago(300 + i)))
                if list == "Needs Sergio" {
                    states[id] = CardState(shortLink: String(link), repo: "acme/\(project.lowercased())", phase: .approval, phaseAt: ago(90), askAt: ago(90), pr: URL(string: "https://github.com/acme/\(project.lowercased())/pull/9\(i)"))
                    comments[id] = [TrelloComment(at: ago(91), text: "Dispatcher | Sergio ask: approve to ship. Verifier PASS on 4d5e6f7; all checks: pass. Level B.")]
                    if feature == "Wish list" { comments[id]?.append(TrelloComment(at: ago(92), text: wishListNote)) }
                }
            }
        }
        return (lists, DispatcherData(cards: states, events: events), T3Activity(threads), comments)
    }

    private static let small: [(String, String, [(String, String)])] = [
        ("Gift cards", "Storefront", [("Buy a gift card", "Done"), ("Pay with a gift card", "Done"), ("Gift cards in production", "Done")]),
        ("Refunds", "Billing", [("Refund part of an order", "Done"), ("Refunds in production", "Backlog")]),
        ("Dark mode", "Mobile", [("Dark colors", "Done"), ("Dark mode in production", "Done")]),
        ("Wish list", "Storefront", [("Save a product for later", "Needs Sergio"), ("Wish list in production", "Backlog")]),
        ("Subscriptions", "Billing", [("Pay every month", "Backlog"), ("Subscriptions in production", "Backlog")]),
    ]

    static func book(lists: [TrelloList], dispatcher: DispatcherData, now: Date) -> DeliverableBook {
        let board = featureCards(lists, dispatcher: dispatcher)
        let promises = ["Gift cards": "Buy a gift card and pay an order with it", "Refunds": "Give back part of an order without a new invoice", "Dark mode": "Use the app at night without a bright screen",
                        "Wish list": "Save products and find them again on another device", "Subscriptions": "Get a product every month and stop it with one tap", "Checkout": "Pay without typing your address again"]
        var book = DeliverableBook()
        for (feature, project) in small.map({ ($0.0, $0.1) }) + [("Checkout", "Storefront")] {
            let cards = board.of(project: project, feature: feature)
            let d = Deliverable(id: feature, project: project, feature: feature, name: feature, promise: promises[feature] ?? "", steps: feature == "Gift cards" ? "1. Open the shop and choose a gift card of 10.\n2. Pay with the test card. You get a code by e-mail.\n3. Use the code in a new order. The total goes down by 10." : "",
                                link: feature == "Gift cards" ? "https://example.com/gift-cards" : "", rollout: (cards.first { $0.seen.title.hasSuffix("in production") } ?? cards.last)?.id)
            _ = book.save(d, board: board, dispatcher: dispatcher)
        }
        book.accept("Dark mode", now: now.addingTimeInterval(-86_400))
        testPanel(&book, board: board, dispatcher: dispatcher)
        return book
    }
}

extension SampleBoard {
    /// Step 12: the stage note of Wish list's local stage, in the new format (Needs, Try, Expect, Proof).
    static let wishListNote = """
        Builder | CARD NOTE:
        Link: http://localhost:3000/wish-list
        Needs: A test account that is signed in on two browsers
        Steps:
        1. Run `npm run dev` in the storefront folder.
        2. Sign in as shopper@example.com in both browsers.
        Pinned: acme/storefront@4d5e6f7a1b2c
        Try: S1: Open any product and press Save for later.
        Expect: S1: The heart fills in and the product is in Wish list.
        Proof: S1: npm test -- wish-list → 6 passed, 0 failed
        Evidence: S1: saved a product and found it in the list
        Try: S2: Open Wish list in the other browser.
        Expect: S2: The same product is there, with today's price.
        Proof: S2: GET /api/wish-list → 200 [{"sku":"TEA-01"}]
        Evidence: S2: the list came back from the server
        RESULT: STAGE READY
        """

    /// `--sample` shows the whole test panel: Wish list waits on its local stage with a new note and wording,
    /// Subscriptions shows its scenarios in preview, and Gift cards (described by hand) has suggested ones.
    fileprivate static func testPanel(_ book: inout DeliverableBook, board: [FeatureCard], dispatcher: DispatcherData) {
        let wish = [AcceptanceScenario(id: "S1", text: "I save a product for later, I see it in my wish list"),
                    AcceptanceScenario(id: "S2", text: "I open the shop in another browser, I see the same wish list")]
        book.change("Wish list") { d in
            d.scenarios = wish
            d.stages = [Stage(kind: .local, card: "sample-Wish list-0"), Stage(kind: .prod, environment: "production", card: d.rollout)]
        }
        _ = book.look(board, dispatcher: dispatcher)
        if let d = book.deliverables.first(where: { $0.id == "Wish list" }) {
            let note = parseStageNote(wishListNote)
            book.setWording(d.id, TestWording(key: wordingKey(d, note: note), needs: ["Two browsers, or a browser and a private window"],
                                              lookFor: ["S1": "The heart stays filled after a reload.", "S2": "The price is today's, not the one from when you saved it."]))
        }
        book.change("Subscriptions") { d in
            d.scenarios = [AcceptanceScenario(id: "S1", text: "I subscribe to a product, I get it again a month later"),
                           AcceptanceScenario(id: "S2", text: "I stop a subscription with one tap, nothing more is charged")]
        }
        book.suggestScenarios("Gift cards", [AcceptanceScenario(id: "S1", text: "I buy a gift card of 10, I get a code by e-mail"),
                                             AcceptanceScenario(id: "S2", text: "I pay an order with the code, the total goes down by 10")])
    }
}

/// Canned helper replies, so the New feature flow can be tried on the sample board without T3 (R76.f).
/// The first plan leaves one scenario out of the end-to-end card, so the check has something to change.
enum SampleFeature {
    static let feature = "Saved carts"

    private static let questions: [FeatureQuestion] = [
        FeatureQuestion(id: "q1", text: "What does a saved cart promise?", why: "Every card is checked against this one sentence.", checked: "Read the cart code: carts live only in the browser today.", field: .promise,
                        recommended: .init(label: "Pick up the cart on any device", detail: "Signed-in shoppers find their cart where they left it"),
                        alternatives: [.init(label: "Keep the cart after closing the browser", detail: "Same device only"), .init(label: "Share a cart with a link", detail: "Someone else can open it")]),
        FeatureQuestion(id: "q2", text: "Which of these must work before you accept it?", why: "Each one becomes an end-to-end test.", field: .scenarios,
                        recommended: .init(label: "I add a product on my phone, open the shop on my laptop, I see it in the cart"),
                        alternatives: [.init(label: "I sign out and back in, I see the same cart"), .init(label: "A cart untouched for 30 days is empty when I come back")], multiSelect: true),
        FeatureQuestion(id: "q3", text: "Where should it run when it is done?", why: "The rollout card goes there.", checked: "config.json lists a staging environment for acme/storefront.", field: .runsIn,
                        recommended: .init(label: "Production", detail: "Shoppers get it"), alternatives: [.init(label: "Staging", detail: "Only you try it first")]),
        FeatureQuestion(id: "q4", text: "What is out of scope?", why: "So no card grows into it.", field: .outOfScope,
                        recommended: .init(label: "Carts of guests who never sign in"), alternatives: [.init(label: "Merging two carts"), .init(label: "Nothing")], multiSelect: true),
    ]

    static func reply(_ role: FeatureRole, draft: FeatureDraft, expecting: Set<String>, reopened: DeliverableField?, repo: String) -> FeatureReply {
        switch role {
        case .interviewer:
            if expecting.contains("started") { return .started(feature: feature, size: .small) }
            if let field = reopened, var q = questions.first(where: { $0.field == field }) { q.id += "-again\(draft.revision)"; return .question(q) }
            let answered = Set(draft.answers.map { $0.question.components(separatedBy: "-").first ?? $0.question })
            if let q = questions.first(where: { !answered.contains($0.id) }) { return .question(q) }
            return .proposeLock(deliverable(draft))
        case .researcher:
            return .research([ResearchNote(text: "Keep the cart on the server keyed by the account, and merge the guest cart in at sign-in.", source: "web.dev, 2026-10"),
                              ResearchNote(text: "Expire carts on a schedule rather than on read, or old carts reappear for a moment.", source: "Shopify engineering blog, 2026-06"),
                              ResearchNote(text: "Whether prices in a saved cart update to today's: unconfirmed, ask the shop owner.")])
        case .planner:
            return .plan(plan(draft, repo: repo, fixed: !(draft.plan?.cards.isEmpty ?? true)))
        case .refuter:
            let all = Set((draft.deliverable.scenarios.isEmpty ? deliverable(draft).scenarios : draft.deliverable.scenarios).map(\.id))
            let e2e = draft.plan?.cards.first(where: \.isEndToEnd)
            let missing = all.subtracting(e2e?.scenarios ?? []).sorted()
            return .verdict(missing.isEmpty ? RefuterVerdict(passed: true, findings: [])
                            : RefuterVerdict(passed: false, findings: missing.map { .init(card: e2e?.ref, problem: "\($0) is not turned into an end-to-end test") }))
        }
    }

    /// The files a sample helper "could not open": Pages, Numbers and Keynote files, which its tools can't read either.
    static func couldNotRead(_ files: [FeatureFile]) -> [String] {
        files.filter { ["pages", "numbers", "key"].contains(($0.name as NSString).pathExtension.lowercased()) }.map(\.path)
    }

    private static func deliverable(_ draft: FeatureDraft) -> DeliverableDraft {
        DeliverableDraft(feature: draft.deliverable.feature.isEmpty ? feature : draft.deliverable.feature, name: "Saved carts", promise: "Pick up the cart on any device",
                         scenarios: [AcceptanceScenario(id: "S1", text: "I add a product on my phone, open the shop on my laptop, I see it in the cart"),
                                     AcceptanceScenario(id: "S2", text: "I sign out and back in, I see the same cart"),
                                     AcceptanceScenario(id: "S3", text: "A cart untouched for 30 days is empty when I come back")],
                         runsIn: .production, outOfScope: ["Carts of guests who never sign in"])
    }

    private static func plan(_ draft: FeatureDraft, repo: String, fixed: Bool) -> FeaturePlan {
        let p = draft.project, topic = draft.deliverable.feature.isEmpty ? feature : draft.deliverable.feature
        // Attached documents are named and summarised, never given by path: the builders can't open the copies.
        let readable = draft.files.filter { f in !couldNotRead([f]).contains(f.path) }
        let context = readable.isEmpty ? "" : "## Context\n" + readable.map { "- From \($0.name) (attached): the parts about saved carts, in short." }.joined(separator: "\n") + "\n\n"
        func card(_ n: Int, _ title: String, deps: [Int], scenarios: [String], e2e: Bool = false, rollout: Bool = false, size: FeatureSize = .medium, acs: [String]) -> CardDraft {
            let depends = deps.isEmpty ? "none" : deps.map { "D\($0) {{D\($0)}}" }.joined(separator: ", ")
            let desc = "Topic: \(topic)\nRepo: \(repo)\nType: feature\nDepends on: \(depends)\n\n## Goal\n\(title).\n\n" + context
                + "## Acceptance criteria\n" + acs.map { "- \($0)" }.joined(separator: "\n")
            return CardDraft(ref: "D\(n)", title: "[\(p)] \(title)", repo: repo, desc: desc, dependsOn: deps.map { "D\($0)" }, scenarios: scenarios, isEndToEnd: e2e, isRollout: rollout, size: size, lookAlikes: ["SMPL0140", "SMPL0147"])
        }
        // The draft's own scenario ids. Every one is served by a card before the end-to-end card; the first plan leaves the last one off
        // the end-to-end card, so the check finds it and the fixed plan shows what the check changed.
        let ids = (draft.deliverable.scenarios.isEmpty ? deliverable(draft).scenarios : draft.deliverable.scenarios).map(\.id)
        let early = ids.count > 1 ? Array(ids.dropLast()) : ids, late = ids.last.map { [$0] } ?? []
        let cards = [
            card(1, "Keep the cart on the server", deps: [], scenarios: early, acs: ["A unit test saves and reads a cart by account", "The migration adds the carts table"]),
            card(2, "Load the saved cart at sign-in", deps: [1], scenarios: early, size: .small, acs: ["A test signs in on a second session and finds the cart"]),
            card(3, "Empty carts untouched for 30 days", deps: [1], scenarios: late, size: .small, acs: ["A test with a clock 31 days ahead finds the cart empty"]),
            card(4, "End-to-end tests for saved carts", deps: [1, 2, 3], scenarios: fixed ? ids : Array(ids.dropLast()), e2e: true, acs: ["Every scenario of the deliverable is an end-to-end test that passes in CI"]),
            card(5, "Saved carts in production", deps: [4], scenarios: [], rollout: true, size: .small, acs: ["The deploy log shows the release", "The carts table exists in production"]),
        ]
        return FeaturePlan(cards: cards, research: [], checkChanges: [])
    }
}

/// Canned briefs and helper answers, so `--sample` shows the Decisions screen without T3. Invented and plain.
enum SampleTalk {
    /// What each choice on the sample board leads to, by label.
    private static let leads: [String: String] = [
        "round per line.": "Each line is rounded, so totals match the invoices sent last year.",
        "check again": "It goes back to the checks. With no required check it asks you again.",
        "try again": "The builder starts from where it stopped. Nothing it did is lost.",
        "start it again": "A new builder thread starts. Look in T3 first for an old one.",
        "review and merge on github": "You read the pull request and merge it. The card moves to Done.",
        "look at the pull request": "Opens the pull request, so you can read the change first.",
        "open the card": "Opens the card with every comment the agents wrote.",
    ]

    static func brief(_ decision: Decision, options: [String]) -> DecisionBrief {
        let task = decision.card?.title ?? "this task"
        let notes = options.map { OptionNote(label: $0, leadsTo: leads[$0.lowercased()] ?? "The dispatcher passes this on and the task goes on.") }
        switch decision.kind {
        case .question:
            return DecisionBrief(context: "Invoices show the tax for each order.", problem: "The builder found two ways to round the tax and both are in use. It stopped so the totals do not change by mistake.",
                                 ask: "Round the tax per line or once per invoice?", options: notes,
                                 blocks: [.steps([Step("Tax is worked out for each line", .done), Step("Pick how to round it", .now), Step("The builder finishes the invoice view", .next)]),
                                          .compare([OptionCompare(name: options.first ?? "Round per line", leadsTo: "Totals match last year's invoices.", good: ["No change for customers"], bad: ["Totals can be off by one cent"], recommended: true),
                                                    OptionCompare(name: options.dropFirst().first ?? "Look at the pull request", leadsTo: "You read the change first and decide after.", good: ["You see the code"], bad: ["The task waits longer"])])])
        case .checkAgain:
            return DecisionBrief(context: "\(task) is built and waits for its checks.", problem: "The repo has no required check, so the checks never turn green. So the dispatcher waits for something that never comes.",
                                 ask: "Wait again, or change the repo first?", options: notes,
                                 blocks: [.fact(label: "Required checks", value: "none", source: "the branch rules on GitHub"),
                                          .steps([Step("The pull request is open", .done), Step("Waiting for a required check", .blocked), Step("The review starts", .next)])])
        case .merge:
            return DecisionBrief(context: "\(task) passed its review.", problem: "Nothing is blocked. It waits for you to merge.", ask: "Merge it?", options: notes,
                                 blocks: [.checklist([Check("The review passed", .pass), Check("All checks are green", .pass), Check("Tried by hand", .unknown)])])
        default:
            return DecisionBrief(context: "\(task) is part of the sample board.", problem: "The agent stopped and needs a word from you to go on.", ask: decision.question, options: notes,
                                 blocks: [.steps([Step("The agent worked on it", .done), Step("It stopped", .blocked), Step("Your answer lets it go on", .next)])])
        }
    }

    static func answer(_ question: String) -> HelperTalk.Turn {
        let text = "This is the sample board, so no agent was started. On your own board a helper reads the card, the code and the pull request, and answers here."
        let blocks: [ExplainBlock] = [.verdict(.neutral, "This is the sample board, so no helper was started."),
                                      .note("On your own board a helper reads the card, the code and the pull request. It answers here with a few pictures like these."),
                                      .sources(checked: ["The card"], assumed: ["The code, which a sample board does not have"])]
        return HelperTalk.Turn(question: question, answer: text, blocks: blocks)
    }
}

/// A canned chat reply for `--sample`, so the chat shows an answer and one proposal without a model. Invented and plain.
enum SampleChat {
    /// One answer, and one edit of the card's text when a card is given (`snapshot` from `cardSnapshot`).
    static func turn(question: String, context: ChatScreenContext, snapshot: CardSnapshot?) -> ChatTurn {
        let subject = snapshot.map { "\"\($0.title)\"" } ?? "this project"
        let answer = "This is the sample board, so no agent was asked. On your own board the agent reads \(subject), its comments, the vault and the code, then answers here."
        guard let snapshot else { return ChatTurn(question: question, context: context, answer: answer) }
        let proposal = ChatProposal(id: "sample-edit-\(UUID().uuidString.prefix(8).lowercased())", kind: .editText, card: snapshot.card, before: snapshot.desc,
                                    after: snapshot.desc + "\n\n## Goal\nSay in one line what the user can do when this card is done.",
                                    why: "The card has no goal yet, so the builder can't tell when it is done.")
        return ChatTurn(question: question, context: context, answer: answer,
                        proposals: [ChatProposalItem(checked: CheckedProposal(proposal: proposal, snapshot: snapshot))])
    }
}
