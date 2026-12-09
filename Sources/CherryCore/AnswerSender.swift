import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The only thing in Cherry Flow that can change Trello. It can add a comment, and nothing else.
public struct TrelloWriter: Sendable {
    let key, token: String
    public init(key: String, token: String) { self.key = key; self.token = token }

    public func comment(card: String, text: String) -> URLRequest {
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

public let trelloBusy = "Trello is asking for fewer requests. Try again in a few minutes."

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

    public func send(_ answer: PendingAnswer) async -> SendResult {
        struct Place: Decodable { struct L: Decodable { var name: String }; var closed: Bool; var list: L }
        let card = await web(reader.card(answer.id))
        if card.status == 429 { return .notSent(trelloBusy) }
        guard card.status == 200, let place = try? JSONDecoder().decode(Place.self, from: card.data) else { return .notSent("Trello did not show the card\(code(card.status)).") }
        if place.closed { return .notSent("The card was archived.") }
        if [.done, .discarded].contains(ListKind(listName: place.list.name)) { return .notSent("The card was moved to \(place.list.name).") }
        let read = await web(reader.comments(card: answer.id))
        if read.status == 429 { return .notSent(trelloBusy) }
        guard let before = found(read) else { return .notSent("Trello did not show the comments on the card.") }
        guard let data = await dispatcher() else { return .notSent("The dispatcher's files could not be read.") }

        let window: AnswerWindow
        switch answerable(card: answer.id, dispatcher: data, comments: before) {
        case .yes(let w): window = w
        case .no(let why): return .notSent(why)
        }
        guard latestAsk(before) == answer.ask else { return .notSent("The question on the card changed.") }
        if let problem = answerProblem(answer.text, window) { return .notSent(problem) }

        let status = await web(writer.comment(card: answer.id, text: answer.text)).status
        switch status {
        case 200?: return .sent(window)
        case 429?: return .notSent(trelloBusy)
        case let s? where (400..<500).contains(s): return .notSent("Trello refused the comment\(code(s)).")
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
        return known ? .notSent("Trello did not confirm it\(code(status)), and the answer is not on the card.") : .unsure("Trello did not confirm it\(code(status)). It may have arrived, so look at the card first." + (busy ? " \(trelloBusy)" : ""))
    }

    private func found(_ r: (status: Int?, data: Data)) -> [TrelloComment]? { r.status == 200 ? try? decodeComments(r.data) : nil }
    private func code(_ status: Int?) -> String { status.map { " (error \($0))" } ?? "" }
    private func words(_ s: String) -> [Substring] { s.split(whereSeparator: \.isWhitespace) }
}
