import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Posts the user's answer to a decision. On Trello it adds a comment and nothing else; the app uses `.agent`, which sends the
/// answer to CherryAgent's `POST agent/answer` (CF-382).
public struct TrelloWriter: Sendable {
    let key, token: String
    let forAgent: Bool
    public init(key: String, token: String) { self.key = key; self.token = token; forAgent = false }
    private init() { key = ""; token = ""; forAgent = true }

    /// Answers go to CherryAgent's own route, which checks the question and the text again before it writes the comment.
    public static let agent = TrelloWriter()

    /// The answer to `ask`, the dispatcher's latest question on the card. The agent refuses it when another question came since.
    public func answer(card: String, text: String, ask: TrelloComment?) -> URLRequest {
        guard forAgent else { return comment(card: card, text: text) }
        var c = URLComponents()
        c.scheme = "http"; c.host = agentHost; c.path = "/agent/answer"
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["card": card, "text": text]
        if let id = ask?.id { body["ask"] = id }
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func comment(card: String, text: String) -> URLRequest {
        // A free comment (an override, a stage approval) answers no open question, so it takes the agent's plain comment route.
        if forAgent { return CherryWriter().comment(card: card, text: text) }
        var c = URLComponents()
        c.scheme = "https"; c.host = "api.trello.com"; c.path = "/1/cards/\(card)/actions/comments"
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue("OAuth oauth_consumer_key=\"\(key)\", oauth_token=\"\(token)\"", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        r.httpBody = Data("text=\(text.addingPercentEncoding(withAllowedCharacters: plain) ?? "")".utf8)
        return r
    }
}

/// Shown to the user; compared only with messages built in the same run, so it may follow the app's language.
public var trelloBusy: String { coreText("Trello is asking for fewer requests. Try again in a few minutes.", table: "Decisions") }

public enum SendResult: Equatable, Sendable { case sent(AnswerWindow), notSent(String), unsure(String) }

/// Sends one answer. It reads everything again first, posts at most once, and never tries again by itself.
public struct AnswerSender: Sendable {
    /// Status is nil when nothing answered.
    public typealias Web = @Sendable (URLRequest) async -> (status: Int?, data: Data)
    let reader: TrelloReader, writer: TrelloWriter
    let dispatcher: @Sendable () async -> DispatcherData?
    let web: Web
    let pause: @Sendable (TimeInterval) async -> Void

    public init(reader: TrelloReader, writer: TrelloWriter, dispatcher: @escaping @Sendable () async -> DispatcherData?, web: @escaping Web, pause: @escaping @Sendable (TimeInterval) async -> Void) {
        self.reader = reader; self.writer = writer; self.dispatcher = dispatcher; self.web = web; self.pause = pause
    }

    /// `check` sees the comments read right before posting and returns why the answer must not go, or nil to send it.
    public func send(_ answer: PendingAnswer, check: (@Sendable ([TrelloComment]) -> String?)? = nil) async -> SendResult {
        struct Place: Decodable { struct L: Decodable { var name: String }; var closed: Bool; var list: L }
        let card = await web(reader.card(answer.id))
        if card.status == 429 { return .notSent(trelloBusy) }
        guard card.status == 200, let place = try? JSONDecoder().decode(Place.self, from: card.data) else { return .notSent(coreText("Trello did not show the card%@.", table: "Decisions", code(card.status))) }
        if place.closed { return .notSent(coreText("The card was archived.", table: "Decisions")) }
        if [.done, .discarded].contains(ListKind(listName: place.list.name)) { return .notSent(coreText("The card was moved to %@.", table: "Decisions", place.list.name)) }
        let read = await web(reader.comments(card: answer.id))
        if read.status == 429 { return .notSent(trelloBusy) }
        guard let before = found(read) else { return .notSent(coreText("Trello did not show the comments on the card.", table: "Decisions")) }
        guard let data = await dispatcher() else { return .notSent(coreText("The dispatcher's files could not be read.", table: "Decisions")) }

        let window: AnswerWindow
        switch answerable(card: answer.id, dispatcher: data, comments: before) {
        case .yes(let w): window = w
        case .no(let why): return .notSent(why)
        }
        guard latestAsk(before) == answer.ask else { return .notSent(coreText("The question on the card changed.", table: "Decisions")) }
        if let problem = answerProblem(answer.text, window) { return .notSent(problem) }
        if let check, let why = check(before) { return .notSent(why) }

        let posted = await web(writer.answer(card: answer.id, text: answer.text, ask: latestAsk(before))) // the fresh read carries the question's id
        let status = posted.status
        switch status {
        case 200?: return .sent(window)
        case 429?: return .notSent(trelloBusy)
        // CherryAgent says why it refused (the version gate's 426 included); Trello only gives a status.
        case let s? where (400..<500).contains(s): return .notSent(refusal(posted.data) ?? coreText("Trello refused the comment%@.", table: "Decisions", code(s)))
        default: break
        }
        // No clear reply, so it may be on the card. Nobody had answered a moment ago, so this text can only be ours.
        var known = false, busy = false
        for wait in [2.0, 5, 10] {
            await pause(wait)
            let reply = await web(reader.comments(card: answer.id))
            if reply.status == 429 { busy = true }
            guard let after = found(reply) else { known = false; continue }
            known = true
            if after.contains(where: { $0.at > window.askAt && words($0.text) == words(answer.text) }) { return .sent(window) }
        }
        return known ? .notSent(coreText("Trello did not confirm it%@, and the answer is not on the card.", table: "Decisions", code(status)))
            : .unsure(coreText("Trello did not confirm it%@. It may have arrived, so look at the card first.", table: "Decisions", code(status)) + (busy ? " \(trelloBusy)" : ""))
    }

    private func refusal(_ data: Data) -> String? {
        struct Reply: Decodable { var error: String }
        guard let text = (try? JSONDecoder().decode(Reply.self, from: data))?.error.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
    private func found(_ r: (status: Int?, data: Data)) -> [TrelloComment]? { r.status == 200 ? try? decodeComments(r.data) : nil }
    private func code(_ status: Int?) -> String { status.map { " " + coreText("(error %lld)", table: "Decisions", $0) } ?? "" }
    private func words(_ s: String) -> [Substring] { s.split(whereSeparator: \.isWhitespace) }
}
