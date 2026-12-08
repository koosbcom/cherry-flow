import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct TrelloWriter: Sendable {
    let key, token: String
    public init(key: String, token: String) { self.key = key; self.token = token }
    public func comment(card: String, text: String) -> URLRequest { URLRequest(url: URL(string: "https://api.trello.com/")!) }
}

public enum SendResult: Equatable, Sendable { case sent(AnswerWindow), notSent(String), unsure(String) }

public struct AnswerSender: Sendable {
    public typealias Web = @Sendable (URLRequest) async -> (status: Int?, data: Data)
    let reader: TrelloReader, writer: TrelloWriter
    let dispatcher: @Sendable () async -> DispatcherData?
    let web: Web
    let pause: @Sendable (TimeInterval) async -> Void
    public init(reader: TrelloReader, writer: TrelloWriter, dispatcher: @escaping @Sendable () async -> DispatcherData?, web: @escaping Web, pause: @escaping @Sendable (TimeInterval) async -> Void) {
        self.reader = reader; self.writer = writer; self.dispatcher = dispatcher; self.web = web; self.pause = pause
    }
    public func send(_ answer: PendingAnswer) async -> SendResult { .notSent("") }
}
