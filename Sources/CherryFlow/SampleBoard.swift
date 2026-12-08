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
        return (lists, DispatcherData(cards: states, events: events), T3Activity(threads), comments)
    }
}
