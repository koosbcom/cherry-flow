import Foundation
import CherryCore

// Routes under remote/ for the iPad (CF-210). The listener lets them through after the token check; the socket serves them too.
// Helpers, vaults and the dispatcher stay on the Mac: these only read what the Mac already computes.

extension Router {
    /// GET remote/snapshot: the columns, running and stuck flags, and the decisions waiting for the user,
    /// built by `buildSnapshot` like the Mac does, without T3. Example: Tests/CherryStoreTests/Fixtures/remote-snapshot.json.
    func remoteSnapshot() throws -> HTTPResponse {
        let data = dispatcher()
        // The iPad is the user's, so it sees renamed businesses under their new names, like the app.
        let lists = try decodeLists(store.lists(shown: true))
        // Only questions need comments, and only cards waiting for the user carry one. As many as the Mac reads from Trello,
        // so a run of newer comments hides the question from neither.
        var comments: [String: [TrelloComment]] = [:], unread: Set<String> = []
        for list in lists where ListKind(listName: list.name) == .needsYou {
            for card in list.cards {
                if let read = try? decodeComments(store.comments(card.id, limit: Router.commentsRead)) { comments[card.id] = read } else { unread.insert(card.id) }
            }
        }
        let snapshot = buildSnapshot(trello: lists, dispatcher: data ?? DispatcherData(), t3: nil, comments: comments, unread: unread, now: now())

        let columns: [[String: Any]] = snapshot.columns().map { column in
            ["kind": column.kind.rawValue, "cards": column.tasks.map { t -> [String: Any] in
                ["id": t.id, "title": t.title, "project": t.project, "topic": t.topic ?? NSNull(), "running": t.running, "stuck": t.stuck ?? NSNull()]
            }]
        }
        // Without state.json nobody can tell whether a question is still open, so there are none to show.
        let decisions: [[String: Any]] = data == nil ? [] : snapshot.decisions.compactMap { d in
            guard let card = d.card else { return nil }
            // The options the Mac shows: a reply nobody would read, or that would be misread, is left out.
            let recommended = d.recommended.flatMap { d.offers($0) ? $0 : nil }
            let options = (recommended.map { [Router.option($0, recommended: true)] } ?? []) + d.alternatives.filter(d.offers).map { Router.option($0, recommended: false) }
            var window: Any = NSNull()
            if case .yes(let w) = d.answer { window = Router.window(w) }
            return ["card": card.id, "title": card.title, "project": card.project, "question": d.question, "options": options, "answerWindow": window]
        }
        let body: [String: Any] = ["columns": columns, "decisions": decisions, "dispatcher": data == nil ? "unreadable" : "ok"]
        return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
    }

    /// What the iPad can do with one option. A reply is sent as the user's comment, which D3 already lets through.
    private static func option(_ o: DecisionOption, recommended: Bool) -> [String: Any] {
        var out: [String: Any] = ["label": o.label, "detail": o.detail, "recommended": recommended]
        switch o.action {
        case .copyAndOpen(let text): out["action"] = "reply"; out["text"] = text
        case .openPR(let url): out["action"] = "openPR"; out["url"] = url.absoluteString
        case .openCard: out["action"] = "openCard"
        }
        return out
    }

    /// The Mac's limit when it reads a card's comments from Trello (`TrelloReader.comments`).
    static let commentsRead = 200

    /// With milliseconds, like the dispatcher's own times, so the iPad's window is the dispatcher's.
    private static func window(_ w: AnswerWindow) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["askAt": iso.string(from: w.askAt), "phaseAt": w.phaseAt.map(iso.string) ?? NSNull(), "resumeTo": w.resumeTo ?? NSNull(), "questions": w.questions]
    }
}
