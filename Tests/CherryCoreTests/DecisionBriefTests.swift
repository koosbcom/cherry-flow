import Foundation
import Testing
@testable import CherryCore

// Part A of step 6: the brief that retells a decision for someone who comes to it cold. Every sample is invented.

private let options = ["Check again", "Look at the pull request", "Open the card"]
private func context() -> HelperContext {
    HelperContext(title: "Garden API: water schedule", link: "CF-12", desc: "Repo: acme/garden\nTopic: Watering", ask: "No green required CI on https://github.com/acme/garden/pull/7 after 60 min (state: none).",
                  repo: "acme/garden", folder: "/src/garden", pr: URL(string: "https://github.com/acme/garden/pull/7"),
                  comments: [TrelloComment(at: Date(timeIntervalSince1970: 1), text: "Builder | pushed the branch")], review: nil)
}
private let facts = DecisionFacts(project: "Garden", feature: "Watering", deliverable: "Water on a schedule", task: "Garden API: water schedule", frees: 2,
                                  pr: URL(string: "https://github.com/acme/garden/pull/7"), repo: "acme/garden")
private func reply(_ json: String) -> String { "I read the checks tab.\n=== REPLY ===\n\(json)\n=== END ===" }
private let good = #"""
{"context":"Lets gardeners set watering times","problem":"The repo has no required check, so the dispatcher waited 60 minutes for a result that never comes.","ask":"Should it look at the checks again?",
 "options":[{"label":"check again","leadsTo":"Same question again in 60 minutes, since no check will run."},{"label":"Look at the pull request","leadsTo":"You see the branch and can update it on GitHub."}],
 "blocks":[{"type":"steps","steps":[{"text":"Builder pushed","state":"done"},{"text":"Waiting for checks","state":"blocked"}]},{"type":"fact","label":"Required checks","value":"none","source":"branch protection on main"}]}
"""#

@Suite struct DecisionBriefTests {
    @Test("R93 the prompt starts with the marker and carries options, facts, rules, catalog and markers") func prompt() {
        let p = briefPrompt(context(), facts: facts, options: options)
        #expect(p.hasPrefix(briefMarker + "\n"))
        for o in options { #expect(p.contains(o)) }
        for f in ["Garden", "Watering", "Water on a schedule", "acme/garden", "pull/7"] { #expect(p.contains(f), "\(f)") }
        #expect(p.contains(plainWritingRules) && p.contains(explainCatalog))
        #expect(p.contains("=== REPLY ===") && p.contains("=== END ==="))
        #expect(p.contains(readOnly))
        #expect(p.contains("No green required CI")) // what the task waits for
        let ours = p.components(separatedBy: "=== What the task is waiting for").first ?? p
        #expect(!ours.replacingOccurrences(of: plainWritingRules, with: "").contains("\u{2014}"))
    }

    @Test("R94 a good reply becomes a brief, options keep the screen's labels") func parsesGood() {
        let r = parseBrief(reply(good), options: options)
        #expect(r.problems.isEmpty, "\(r.problems)")
        let b = try? #require(r.brief)
        #expect(b?.context == "Lets gardeners set watering times")
        #expect(b?.options.map(\.label) == ["Check again", "Look at the pull request"])
        #expect(b?.blocks.count == 2)
    }

    @Test("R94 an invented option is dropped and named; duplicates go") func unknownOption() {
        let json = #"{"context":"c","problem":"p","ask":"a?","options":[{"label":"Merge it","leadsTo":"x"},{"label":"Open the card","leadsTo":"Opens it."},{"label":"open the card","leadsTo":"Again."}]}"#
        let r = parseBrief(reply(json), options: options)
        #expect(r.brief?.options == [OptionNote(label: "Open the card", leadsTo: "Opens it.")])
        #expect(r.problems.contains { $0.contains("Merge it") })
    }

    @Test("R95 missing fields or bad JSON give no brief and say why") func missing() {
        let r = parseBrief(reply(#"{"context":"c","ask":"a?"}"#), options: options)
        #expect(r.brief == nil && r.problems.contains { $0.contains("problem") })
        let bad = parseBrief(reply(#"{"context":"c", "problem": tru}"#), options: options)
        #expect(bad.brief == nil && bad.problems.first?.contains("line") == true)
        #expect(parseBrief("no markers at all", options: options).brief == nil)
    }

    @Test("R95 long fields are cut and named, slop and extra blocks are named, the brief still shows") func limits() {
        let long = String(repeating: "x", count: 400)
        let blocks = (1...4).map { #"{"type":"note","text":"n\#($0)"}"# }.joined(separator: ",")
        let json = #"{"context":"c","problem":"\#(long)","ask":"Is this crucial?","options":[],"blocks":[\#(blocks)]}"#
        let r = parseBrief(reply(json), options: options)
        #expect(r.brief?.problem.count == 320)
        #expect(r.brief?.blocks.count == 3)
        #expect(r.problems.contains { $0.contains("problem") && $0.contains("320") })
        #expect(r.problems.contains { $0.contains("crucial") })
        #expect(r.problems.contains { $0.contains("3 blocks") })
    }

    @Test("R96 the facts name the deliverable of the card's feature, or none") func factsDeliverable() {
        var card = TaskItem(id: "CF-12", shortLink: "CF-12", url: URL(string: "cherryflow://card/CF-12")!, project: "Garden", title: "Water schedule", topic: "watering",
                            list: .needsYou, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: "acme/garden", pr: nil)
        var d = Decision(kind: .checkAgain, question: "q", frees: 3, askedAt: Date(timeIntervalSince1970: 5))
        d.card = card
        let deliverables = [Deliverable(project: "garden", feature: "Watering", name: "Water on a schedule"), Deliverable(project: "Blog", feature: "Watering", name: "Other")]
        let f = decisionFacts(d, deliverables: deliverables, repo: "acme/garden")
        #expect(f.deliverable == "Water on a schedule" && f.feature == "watering" && f.frees == 3 && f.waitingSince == Date(timeIntervalSince1970: 5) && f.project == "Garden")
        card.topic = "Pruning"; d.card = card
        #expect(decisionFacts(d, deliverables: deliverables, repo: nil).deliverable == nil)
    }
}
