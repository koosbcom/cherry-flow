import CherryCore
import Foundation

// Step 13b (2026-12-14): a stuck deliverable says why and offers the way out.

extension AppModel {
    /// Why this deliverable is not moving, from the dispatcher's files. Changes nothing, so views may call it.
    func stall(_ d: Deliverable, now: Date = Date()) -> Stall? {
        guard let data = files.value else { return nil }
        return d.stall(dispatcher: data, now: now)
    }

    /// "Ask a helper what to do": the helper reads the chain and the stuck card's comments, then suggests one fix.
    func askUnstick(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), case .quiet(_, let chain, let card)? = stall(d) else { return }
        edit { $0.keepUnstick(id, nil) }
        let comments = cardTexts(card)
        if comments.isEmpty, details[card] == nil { loadDetails(card) }
        startUnstickJob(d) { unstickPrompt(d, chain: chain, card: card, comments: comments, cards: self.helperCards(d.project, d.feature)) }
    }

    /// Step 13c: the PR a merge ask waits for, when the dispatcher asks him to merge it.
    func mergeAsk(_ card: String) -> URL? {
        guard let st = files.value?.cards[card], st.phase == .asking, st.resumeTo == "merge" else { return nil }
        return st.wait?.pr
    }

    /// Step 13c: "Reject": with conflicts, the dispatcher makes a card that merges main into the feature branch.
    func rejectMerge(_ card: String, why: String) {
        Task {
            guard await postComment(card, rejectMergeAnswer(why)) else { return }
            say("Sent. With conflicts, the dispatcher makes a card to merge main into the feature branch.")
            hurryTrello()
        }
    }

    /// "Snooze for a day".
    func snoozeStuck(_ id: String) {
        edit { $0.snooze(id, until: Date().addingTimeInterval(86400)); $0.keepUnstick(id, nil) }
        say("Snoozed for a day.")
    }

    /// Does what the helper suggested, once he confirmed it.
    func doUnstick(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), let action = d.unstick?.action else { return }
        switch action {
        case .mergePR(let url): open(url)
        case .moveToReady(let card):
            if let t = task(card) { move(t, to: .ready) } else { say("\(card) is not on the board.") }
        case .createCard(let text):
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let title = lines.first?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { return }
            var desc = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if desc.range(of: "(?m)^Topic:", options: .regularExpression) == nil { desc = "Topic: \(d.feature)\n" + desc }
            Task {
                if await createTask(title: title, desc: desc, in: .toDo) { edit { $0.keepUnstick(id, nil) }; say("Created in To Do: \(title)") }
            }
        }
    }
}
