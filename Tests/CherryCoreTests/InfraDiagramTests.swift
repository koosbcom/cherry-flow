import Foundation
import Testing
@testable import CherryCore

// CF-620: the plan's infra diagram, only what the delivery adds, changes or removes, read leniently and copied to the deliverable.

private typealias Item = InfraDiagram.Item
private typealias Link = InfraDiagram.Link
private typealias Support = InfraDiagram.Support

/// A web app calling a new service that writes to a changed database and a fake payment provider.
private func sample() -> InfraDiagram {
    InfraDiagram(items: [
        Item(id: "web", kind: .web, label: "Shop site", detail: "The storefront calls the new orders service.", change: .changed),
        Item(id: "orders", kind: .service, label: "Orders service", detail: "Takes orders and writes them.", change: .added),
        Item(id: "db", kind: .database, label: "Orders table", detail: "Gets a status column.", change: .changed),
        Item(id: "pay", kind: .external, label: "Payment provider", detail: "A stub that always says yes.", change: .added, fake: true),
    ], links: [
        Link(from: "web", to: "orders", label: "HTTPS"),
        Link(from: "orders", to: "db"),
        Link(from: "orders", to: "pay"),
    ], support: [
        Support(label: "DNS record for orders", change: .added),
        Support(label: "IAM role for the service", change: .added),
    ])
}

private func problems(_ change: (inout InfraDiagram) -> Void) -> [String] {
    var diagram = sample()
    change(&diagram)
    return diagram.validate()
}

private let cardJSON = #"{"ref":"D1","title":"[Exemplo] Orders","repo":"acme/shop","desc":"Topic: Orders","scenarios":["S1"],"size":"small"}"#

private let validDiagramJSON = """
{"items":[{"id":"web","kind":"web","label":"Shop site","detail":"Calls the new service.","change":"changed","fake":false},
 {"id":"orders","kind":"service","label":"Orders service","detail":"Takes orders.","change":"added","fake":false},
 {"id":"pay","kind":"external","label":"Payment provider","detail":"A stub.","change":"added","fake":true}],
 "links":[{"from":"web","to":"orders","label":"HTTPS"},{"from":"orders","to":"pay"}],
 "support":[{"label":"DNS record for orders","change":"added"}]}
"""

private func parsedPlan(diagram: String?) throws -> FeaturePlan {
    let extra = diagram.map { #","infraDiagram":\#($0)"# } ?? ""
    let json = #"{"kind":"plan","cards":[\#(cardJSON)],"checkChanges":[]\#(extra)}"#
    let text = "Here it is.\n\(replyStart)\n\(json)\n\(replyEnd)\n"
    switch parseFeatureReply(text, expecting: FeatureReplyKind.plan) {
    case let .success(.plan(p)): return p
    case let .failure(problem): throw problem
    default: throw ReplyProblem("not a plan")
    }
}

/// The valid diagram JSON with one text swapped, to break it in one place.
private func validJSON(replacing old: String, with new: String) -> String {
    validDiagramJSON.replacingOccurrences(of: old, with: new)
}

@Suite struct InfraDiagramTests {
    @Test("valid diagram") func validDiagram() {
        #expect(sample().validate().isEmpty)
        #expect(infraLabelMax == 32)
        #expect(infraDetailMax == 400)
        #expect(infraItemRange == 1...15)
        #expect(infraLinkRange == 0...25)
        #expect(infraSupportRange == 0...15)
        // No links and no support items is fine with one item.
        #expect(InfraDiagram(items: [Item(id: "q", kind: .queue, label: "Jobs", detail: "", change: .added)], links: [], support: []).validate().isEmpty)
    }

    @Test("removal-only diagram is valid") func removalOnly() {
        let gone = InfraDiagram(items: [
            Item(id: "cache", kind: .cache, label: "Old cache", detail: "No longer read.", change: .removed),
            Item(id: "fn", kind: .function, label: "Old cleanup job", detail: "Replaced by nothing.", change: .removed),
        ], links: [Link(from: "fn", to: "cache")], support: [Support(label: "IAM role for the job", change: .removed)])
        #expect(gone.validate().isEmpty)
    }

    @Test("duplicate id") func duplicateID() {
        #expect(problems { $0.items[2].id = "web" }.contains("duplicate item id: web"))
        #expect(problems { $0.items[2].id = "web"; $0.links.removeAll { $0.to == "db" } } == ["duplicate item id: web"])
        #expect(problems { $0.items[1].id = " " }.contains("empty item id"))
    }

    @Test("link to a missing item") func linkToMissingItem() {
        #expect(problems { $0.links.append(Link(from: "orders", to: "nowhere")) } == ["link orders -> nowhere: unknown item nowhere"])
        #expect(problems { $0.links[0].label = " " } == ["empty link label: web -> orders"])
        // F4: link labels have no length limit; only a blank one is refused.
        #expect(problems { $0.links[0].label = String(repeating: "a", count: 40) }.isEmpty)
    }

    @Test("labels and details") func labelsAndDetails() {
        #expect(problems { $0.items[0].label = "  " } == ["empty label: web"])
        #expect(problems { $0.items[0].label = String(repeating: "a", count: 33) } == ["label too long: web (33 > 32)"])
        #expect(problems { $0.items[0].label = String(repeating: "a", count: 32) }.isEmpty)
        #expect(problems { $0.items[0].detail = String(repeating: "b", count: 401) } == ["detail too long: web (401 > 400)"])
        #expect(problems { $0.support[0].label = "" } == ["empty support label"])
        // F4: support labels have no length limit either.
        #expect(problems { $0.support[0].label = String(repeating: "c", count: 500) }.isEmpty)
    }

    @Test("16 items refused") func sixteenItems() throws {
        let many = InfraDiagram(items: (1...16).map { Item(id: "i\($0)", kind: .service, label: "Service \($0)", detail: "", change: .added) },
                                links: [], support: [])
        #expect(many.validate() == ["too many items: 16 > 15"])
        #expect(InfraDiagram(items: Array(many.items.prefix(15)), links: [], support: []).validate().isEmpty)
        #expect(InfraDiagram(items: [], links: [], support: []).validate() == ["too few items: 0 < 1"])
        #expect(problems { $0.links += Array(repeating: Link(from: "web", to: "db"), count: 23) } == ["too many links: 26 > 25"])
        #expect(problems { $0.support += (1...14).map { Support(label: "Rule \($0)", change: .changed) } } == ["too many support items: 16 > 15"])

        // Read from a plan, 16 items give no diagram.
        let items = (1...16).map { #"{"id":"i\#($0)","kind":"service","label":"Service \#($0)","detail":"","change":"added","fake":false}"# }.joined(separator: ",")
        #expect(try parsedPlan(diagram: #"{"items":[\#(items)],"links":[],"support":[]}"#).infraDiagram == nil)
    }

    @Test("reads a valid diagram from the plan") func readsValid() throws {
        let diagram = try #require(try parsedPlan(diagram: validDiagramJSON).infraDiagram)
        #expect(diagram.items.map(\.id) == ["web", "orders", "pay"])
        #expect(diagram.items.map(\.kind) == [.web, .service, .external])
        #expect(diagram.items.map(\.change) == [.changed, .added, .added])
        #expect(diagram.items.map(\.fake) == [false, false, true])
        #expect(diagram.links == [Link(from: "web", to: "orders", label: "HTTPS"), Link(from: "orders", to: "pay")])
        #expect(diagram.support == [Support(label: "DNS record for orders", change: .added)])
    }

    @Test("unknown kind becomes nil") func unknownKind() throws {
        #expect(try parsedPlan(diagram: validJSON(replacing: #""kind":"service""#, with: #""kind":"mainframe""#)).infraDiagram == nil)
        #expect(try parsedPlan(diagram: validJSON(replacing: #""change":"added","fake":true"#, with: #""change":"renamed","fake":true"#)).infraDiagram == nil)
        #expect(try parsedPlan(diagram: validJSON(replacing: #""label":"DNS record for orders","change":"added""#,
                                                  with: #""label":"DNS record for orders","change":"moved""#)).infraDiagram == nil)
    }

    @Test("40-character label cut to 32") func longLabelCut() throws {
        let forty = "Orders service that takes every new one"
        let label = forty + "s"
        #expect(label.count == 40)
        let diagram = try #require(try parsedPlan(diagram: validJSON(replacing: #""label":"Orders service""#, with: #""label":"\#(label)""#)).infraDiagram)
        let cut = diagram.items[1].label
        #expect(cut.count <= 32)
        #expect(cut == shortLabel(label, max: 32))
        #expect(cut.hasSuffix("…"))
    }

    @Test("F1 fake must be a JSON boolean, links and support must be lists") func strictShapes() throws {
        let fakeVariants = [#""fake":0"#, #""fake":1"#, #""fake":null"#, #""fake":"true""#]
        for variant in fakeVariants {
            let plan = try parsedPlan(diagram: validJSON(replacing: #""fake":true"#, with: variant))
            #expect(plan.infraDiagram == nil, "fake: \(variant)")
            #expect(plan.cards.map(\.ref) == ["D1"])
        }
        // `fake` left out.
        #expect(try parsedPlan(diagram: validJSON(replacing: #","fake":true"#, with: "")).infraDiagram == nil)
        let links = #""links":[{"from":"web","to":"orders","label":"HTTPS"},{"from":"orders","to":"pay"}],"#
        let support = #""support":[{"label":"DNS record for orders","change":"added"}]"#
        for broken in [validJSON(replacing: links, with: ""), validJSON(replacing: links, with: #""links":null,"#),
                       validJSON(replacing: links, with: #""links":{},"#),
                       validJSON(replacing: support, with: #""other":[]"#), validJSON(replacing: support, with: #""support":null"#),
                       validJSON(replacing: support, with: #""support":"none""#)] {
            #expect(broken != validDiagramJSON)
            let plan = try parsedPlan(diagram: broken)
            #expect(plan.infraDiagram == nil, "diagram: \(broken)")
            #expect(plan.cards.map(\.ref) == ["D1"])
        }
        // Empty lists are fine.
        let bare = #"{"items":[{"id":"q","kind":"queue","label":"Jobs","detail":"","change":"removed","fake":false}],"links":[],"support":[]}"#
        #expect(try parsedPlan(diagram: bare).infraDiagram?.items.map(\.change) == [.removed])
    }

    @Test("F4 link and support labels are kept whole") func linkAndSupportLabelsKept() throws {
        let longLink = "Signed HTTPS calls with retries and backoff"
        let longSupport = "IAM role that lets the orders service write to the orders table and read the payment secret"
        let json = validJSON(replacing: #""label":"HTTPS""#, with: #""label":"\#(longLink)""#)
            .replacingOccurrences(of: "DNS record for orders", with: longSupport)
        let diagram = try #require(try parsedPlan(diagram: json).infraDiagram)
        #expect(diagram.links[0].label == longLink)
        #expect(diagram.support[0].label == longSupport)
        // Blank ones are still refused.
        #expect(try parsedPlan(diagram: validJSON(replacing: #""label":"HTTPS""#, with: #""label":" ""#)).infraDiagram == nil)
        #expect(try parsedPlan(diagram: validDiagramJSON.replacingOccurrences(of: "DNS record for orders", with: "")).infraDiagram == nil)
    }

    @Test("plan without infraDiagram reads as before") func planWithout() throws {
        let plan = try parsedPlan(diagram: nil)
        #expect(plan.infraDiagram == nil)
        #expect(plan.cards.map(\.ref) == ["D1"])
        #expect(plan.userFlow == nil)
    }

    @Test("invalid diagram reads as nil, no error") func invalidDiagram() throws {
        // Link to a missing item.
        let broken = validJSON(replacing: #"{"from":"orders","to":"pay"}"#, with: #"{"from":"orders","to":"ghost"}"#)
        let plan = try parsedPlan(diagram: broken)
        #expect(plan.infraDiagram == nil)
        #expect(plan.cards.map(\.ref) == ["D1"])
        // Wrong shapes.
        for shape in [#""yes""#, "[]", "null", #"{"items":"web"}"#, #"{"items":[],"links":[],"support":[]}"#,
                      validJSON(replacing: #""fake":true"#, with: #""fake":"maybe""#)] {
            let plan = try parsedPlan(diagram: shape)
            #expect(plan.infraDiagram == nil, "shape: \(shape)")
            #expect(plan.cards.map(\.ref) == ["D1"])
        }
    }

    @Test("old FeaturePlan and Deliverable decode without infraDiagram") func oldJSON() throws {
        let planJSON = """
        {"cards":[{"ref":"D1","title":"Shop","repo":"exemplo/loja","desc":"Topic: Loja","dependsOn":[],"scenarios":[],
         "isEndToEnd":false,"isRollout":false,"size":"medium","lookAlikes":[]}],"research":[],"checkChanges":[]}
        """
        let plan = try JSONDecoder().decode(FeaturePlan.self, from: Data(planJSON.utf8))
        #expect(plan.infraDiagram == nil)
        #expect(plan.cards.map(\.ref) == ["D1"])

        let deliverableJSON = """
        {"id":"d-1","project":"Exemplo","feature":"Loja","name":"Planos","promise":"He picks a plan","steps":"Open the shop",
         "link":"https://example.com","suggested":[],"cards":{},"finishTried":false,"announced":false}
        """
        let d = try JSONDecoder().decode(Deliverable.self, from: Data(deliverableJSON.utf8))
        #expect(d.infraDiagram == nil)
        #expect(d.id == "d-1")
    }

    @Test("infraDiagram round-trips") func roundTrip() throws {
        let plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "Shop", repo: "exemplo/loja", desc: "Topic: Loja")], infraDiagram: sample())
        let planBack = try JSONDecoder().decode(FeaturePlan.self, from: try JSONEncoder().encode(plan))
        #expect(planBack.infraDiagram == sample())
        var d = Deliverable(project: "Exemplo", feature: "Loja", name: "Planos")
        d.infraDiagram = sample()
        let back = try JSONDecoder().decode(Deliverable.self, from: try JSONEncoder().encode(d))
        #expect(back.infraDiagram == sample())
    }

    @Test("createdDeliverable copies infraDiagram") func createdDeliverableCopies() {
        func draft(_ diagram: InfraDiagram?, stages: [StageChoice]?) -> FeatureDraft {
            var d = FeatureDraft(id: "d1", project: "Storefront", description: "x", at: noon)
            d.apply(.started(feature: "Carts", size: .medium), revision: d.revision, now: noon)
            d.plan = FeaturePlan(infraDiagram: diagram)
            d.deliverable.stages = stages
            d.lock(now: noon)
            return d
        }
        #expect(draft(sample(), stages: nil).createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).infraDiagram == sample())
        #expect(draft(sample(), stages: [StageChoice(kind: .prod, on: true)])
            .createdDeliverable(rollout: nil, stageCards: [.prod: "CF-10"], settings: nil, at: noon).infraDiagram == sample())
        #expect(draft(nil, stages: nil).createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).infraDiagram == nil)
    }

    @Test("F3 revision without a diagram clears it, and the deliverable gets none") func revisionClears() throws {
        var d = FeatureDraft(id: "f", project: "Exemplo", description: "Orders", at: noon)
        d.deliverable = DeliverableDraft(feature: "Orders", name: "Orders", promise: "Orders work.",
                                         scenarios: [AcceptanceScenario(id: "S1", text: "I order, I see it")])
        d.lock(now: noon)
        let first = d.apply(.plan(FeaturePlan(cards: [CardDraft(ref: "D1", title: "x", repo: "acme/shop", desc: "Topic: x")], infraDiagram: sample())),
                            revision: d.revision, now: ago(10))
        #expect(first)
        let next = try parsedPlan(diagram: nil)
        let second = d.apply(.plan(next), revision: d.revision, now: ago(5))
        #expect(second)
        #expect(d.plan?.infraDiagram == nil)
        #expect(d.plan?.cards.map(\.ref) == ["D1"])
        #expect(d.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).infraDiagram == nil)
        // A later revision with a valid diagram brings one back, and it is copied.
        let third = d.apply(.plan(try parsedPlan(diagram: validDiagramJSON)), revision: d.revision, now: ago(1))
        #expect(third)
        #expect(d.plan?.infraDiagram?.items.map(\.id) == ["web", "orders", "pay"])
        #expect(d.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon).infraDiagram == d.plan?.infraDiagram)
    }

    @Test("plannerPrompt asks for infraDiagram") func plannerPromptAsks() {
        let deliverable = DeliverableDraft(feature: "Orders", name: "Orders", promise: "Orders work.",
                                           scenarios: [AcceptanceScenario(id: "S1", text: "I order, I see it")])
        let prompt = plannerPrompt(deliverable: deliverable, research: [], repos: ["acme/shop"], existing: [], history: [])
        #expect(prompt.contains("infraDiagram"))
        for word in ["\"added\"", "\"changed\"", "\"removed\"", "fake"] { #expect(prompt.contains(word), "missing \(word)") }
        #expect(prompt.contains("only removes infrastructure"))
        // The reply format, part of the prompt, carries the limits.
        #expect(prompt.contains("removal-only deliveries included"))
        #expect(prompt.contains("1 to 15 items, 0 to 25 links and 0 to 15 support items"))
    }

    @Test("correction prompts keep infraDiagram") func correctionPromptsKeep() {
        let plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "x", repo: "acme/shop", desc: "Topic: x")], infraDiagram: sample())
        let check = plannerRevision(findings: [.init(card: "D1", problem: "No test")], plan: plan)
        let request = plannerRevision(request: "Split D1", plan: plan)
        for text in [check, request] {
            #expect(text.contains("Keep the `infraDiagram` too"))
            // F2: create one when the plan now touches infrastructure, removal-only included.
            #expect(text.contains("If the plan now adds, changes or removes infrastructure and has no diagram yet, send a new one."))
            #expect(text.contains("A delivery that only removes infrastructure gets one too, with every item and every removed support item marked \"removed\""))
            #expect(text.contains("leaving it out removes the diagram"))
            #expect(text.contains("The infra diagram now"))
            #expect(text.contains("\"orders\""))
        }
        let none = plannerRevision(request: "Split D1", plan: FeaturePlan())
        #expect(!none.contains("The infra diagram now"))
        #expect(none.contains("If the plan now adds, changes or removes infrastructure and has no diagram yet, send a new one."))
    }
}
