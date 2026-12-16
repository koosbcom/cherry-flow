import CherryCore
import Foundation

// Converts a running deliverable, locked with one PR per task, to the single PR mode: the new production stage card first,
// then the deliverable, then the old card goes and the unfinished tasks get their Base line. The rules are in
// CherryCore/SinglePRConvert.swift.

extension AppModel {
    /// The board's descriptions by card id, or nil before the board was read.
    private var boardDescs: [String: String]? {
        trello.value.map { lists in Dictionary(lists.flatMap(\.cards).map { ($0.id, $0.desc) }, uniquingKeysWith: { a, _ in a }) }
    }

    /// What converting `d` would change, or why it can't; nil while the board is unread, in the sample, or off CherryAgent.
    func singlePRConversionPreview(_ d: Deliverable) -> Result<SinglePRConversion, SinglePRConversionProblem>? {
        guard onCherry, !sample, let descs = boardDescs else { return nil }
        return singlePRConversion(d, descs: descs, settings: projectBook.projects[d.project])
    }

    /// The confirmation's lines for `c`.
    func singlePRConversionSummary(_ c: SinglePRConversion) -> String {
        singlePRConvertSummary(c, titles: Dictionary(boardCards.map { ($0.id, $0.seen.title) }, uniquingKeysWith: { a, _ in a }))
    }

    func convertToSinglePR(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), !singlePRConverting.contains(id),
              case .success(let c)? = singlePRConversionPreview(d) else { return }
        singlePRConverting.insert(id)
        Task {
            defer { singlePRConverting.remove(id) }
            // The new card first: if it can't be made, nothing has changed.
            let made = await Web.load(CherryWriter().createFeature(cards: [NewFeatureCard(ref: c.prod.ref, title: c.prod.title, desc: c.prod.desc, list: .toDo)]))
            guard made.status == 200, case .created(let ids) = decodeFeatureCreation(made.data), let prod = ids[c.prod.ref] else {
                say(singlePRConvertFailed(agentError(made))); return
            }
            edit { $0.change(id) { $0.convertToSinglePR(prodCard: prod) } }
            let gone = await Web.load(CherryWriter().discard(cards: [c.discard]))
            var left: [String] = gone.status == 200 ? [] : [c.discard]
            for (card, desc) in c.descs.sorted(by: { $0.key < $1.key }) {
                let r = await Web.load(CherryWriter().edit(card: card, desc: desc))
                if r.status != 200 { left.append(card) }
            }
            if let after = book.deliverables.first(where: { $0.id == id }) {
                vaultAdd(VaultEvent(id: "single-pr/\(id)/convert", project: after.project, message: "\(after.feature): converted to one PR per repo on \(c.branch)",
                                    changes: [.feature(featureFacts(after, cards: after.cardOrder))], at: Date()))
            }
            say(left.isEmpty ? singlePRConvertDone(d.name) : singlePRConvertPartial(left))
            hurryTrello()
        }
    }
}
