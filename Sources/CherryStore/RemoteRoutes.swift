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
        // CF-287: an approval sent back to the builder on the Mac (send-backs.json) leaves the iPad too, as on the Mac.
        let folder = support ?? devices?.file.deletingLastPathComponent()
        let ledger = folder.flatMap { try? Data(contentsOf: sendBackLedgerFile(folder: $0)) }.flatMap { try? JSONDecoder().decode(SendBackLedger.self, from: $0) } ?? SendBackLedger()
        // CF-643: nothing of the Operator's can be used from the paired iPad, so its decisions stay on the Mac. They go before
        // the checks below, which may rebuild a decision (a question being checked) without saying where it came from.
        let shown = withoutSentBack(snapshot.decisions, ledger: ledger).filter { !$0.fromOperator }
        let decisions: [[String: Any]] = data == nil ? [] : withPendingApprovals(shown, offered: questionCheckedDecisions(conflictCheckedDecisions(
            shown,
            cards: data?.cards ?? [:],
            verified: ledger.verifiedApprovals,
            help: ledger.conflictHelp,
            baseHeads: ledger.baseHeads,
            now: now()
        ), cards: data?.cards ?? [:], ledger: ledger, now: now())).compactMap { d in
            guard let card = d.card, !d.fromOperator else { return nil }
            // The options the Mac shows: a reply nobody would read, or that would be misread, is left out.
            var recommended = d.recommended.flatMap { d.offers($0) ? $0 : nil }
            // On a question that resumes to the checks, only the Mac passes an answer's text on to the builder.
            if case .copyAndOpen(let text)? = recommended?.action, case .yes(let w) = d.answer, w.resumeTo == "ci", carriesConflict(text) { recommended = nil }
            let options = (recommended.map { [Router.option($0, recommended: true)] } ?? []) + d.alternatives.filter { d.offers($0) && !Router.macOnly($0) }.map { Router.option($0, recommended: false) }
            var window: Any = NSNull()
            if case .yes(let w) = d.answer { window = Router.window(w) }
            let escalated = d.kind == .question && ledger.conflictHelp[card.id] != nil
            return ["card": card.id, "title": card.title, "project": card.project, "question": remoteDecisionQuestion(d, escalated: escalated), "options": options, "answerWindow": window]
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
        case .openCredentials: break // CF-308: only the Mac app makes it, never from snapshot.decisions
        case .openChat: break // CF-643: left out by `macOnly`
        }
        return out
    }

    /// CF-643: the Operator's Split opens the Mac's Chat, which the paired iPad has no way to reach.
    static func macOnly(_ o: DecisionOption) -> Bool { if case .openChat = o.action { true } else { false } }

    /// The Mac's limit when it reads a card's comments from Trello (`TrelloReader.comments`).
    static let commentsRead = 200

    /// With milliseconds, like the dispatcher's own times, so the iPad's window is the dispatcher's.
    private static func window(_ w: AnswerWindow) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["askAt": iso.string(from: w.askAt), "phaseAt": w.phaseAt.map(iso.string) ?? NSNull(), "resumeTo": w.resumeTo ?? NSNull(), "questions": w.questions]
    }
}

// MARK: Feature ideas (CF-211)

extension Router {
    /// POST remote/feature-ideas {project?, title, idea}: appends the idea to `feature-ideas.json` and returns its id. The device is
    /// the one the listener named from the token (`x-cherry-device`, never the client's copy), or `mac` on the socket.
    /// The Mac app turns it into a New feature draft (`importIdeas`); the agent never writes the draft files.
    func addFeatureIdea(_ r: HTTPRequest) -> HTTPResponse {
        struct Body: Decodable { var project: String?; var title: String; var idea: String }
        guard let body = try? JSONDecoder().decode(Body.self, from: r.body) else {
            return Router.failure(400, "Send JSON with a title and an idea, and a project if you know it.")
        }
        guard let folder = support ?? devices?.file.deletingLastPathComponent() else { return Router.failure(500, "CherryAgent has no support folder to keep ideas in.") }
        let device = r.headers["x-cherry-device"] ?? "mac"
        do {
            let idea = try changeFeatureIdeas(featureIdeasFile(folder: folder)) { inbox in
                try inbox.add(project: body.project, title: body.title, idea: body.idea, device: device, at: now())
            }
            return HTTPResponse(status: 200, body: (try? JSONSerialization.data(withJSONObject: ["id": idea.id], options: [.sortedKeys])) ?? Data())
        } catch let e as FeatureIdeaError {
            return Router.failure(e.invalid ? 400 : 500, e.message)
        } catch {
            return Router.failure(500, "The idea could not be kept.")
        }
    }
}
