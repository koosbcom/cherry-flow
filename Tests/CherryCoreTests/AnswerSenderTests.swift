import Foundation
import Testing
@testable import CherryCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let asked = ago(30)
private let askText = "Dispatcher | Sergio ask: Builder asks: per line or per invoice?"
private let reader = TrelloReader(boardID: "board123", key: "KEYKEY", token: "TOKTOK")
private let writer = TrelloWriter(key: "KEYKEY", token: "TOKTOK")
private let open = CardState(shortLink: "AAAA1111", phase: .asking, phaseAt: asked, askAt: asked, resumeTo: "building")
private let tricky = "**Use A** + B & C = 100% \u{e9} \u{1F352}\n- `x;y` [link](https://example.com/?a=1&b=2)"
private func pending(_ text: String = "per line") -> PendingAnswer {
    PendingAnswer(id: "id-1", title: "A task", text: text, typed: true, ask: TrelloComment(at: asked, text: "Builder asks: per line or per invoice?"), sendAt: noon)
}

/// Decodes the body the way a server reads a form.
private func formText(_ r: URLRequest) -> String? {
    guard let body = r.httpBody.map({ String(decoding: $0, as: UTF8.self) }), body.hasPrefix("text="), !body.dropFirst(5).contains("&") else { return nil }
    return body.dropFirst(5).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
}

/// A pretend Trello with one card.
private actor FakeTrello {
    var comments: [(Date, String)] = [(asked, askText)]
    var list = "Needs Sergio", closed = false
    var cardStatus: Int? = 200, commentsStatus: Int? = 200, postStatus: Int? = 200
    var lands = true, readableAfterPost = true
    private(set) var log: [String] = []
    private(set) var posted: [String?] = []

    func set(_ change: @Sendable (isolated FakeTrello) -> Void) { change(self) }

    func answer(_ r: URLRequest) -> (status: Int?, data: Data) {
        let path = r.url?.path ?? ""
        log.append("\(r.httpMethod ?? "") \(path)")
        if r.httpMethod == "POST" {
            posted.append(formText(r))
            if lands { comments.append((noon, formText(r) ?? "")) }
            if !readableAfterPost { commentsStatus = nil }
            return (postStatus, Data("{}".utf8))
        }
        if path.hasSuffix("/actions") {
            let all = comments.map { ["date": isoText($0.0), "data": ["text": $0.1]] as [String: Any] }
            return (commentsStatus, try! JSONSerialization.data(withJSONObject: all))
        }
        return (cardStatus, try! JSONSerialization.data(withJSONObject: ["id": "id-1", "closed": closed, "list": ["name": list]] as [String: Any]))
    }
    private func isoText(_ d: Date) -> String { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; return f.string(from: d) }
}

private func send(_ t: FakeTrello, _ answer: PendingAnswer = pending(), state: CardState? = open, readable: Bool = true) async -> SendResult {
    let data = readable ? DispatcherData(cards: state.map { ["id-1": $0] } ?? [:]) : nil
    return await AnswerSender(reader: reader, writer: writer, dispatcher: { data }, web: { await t.answer($0) }, pause: { _ in }).send(answer)
}
private func reason(_ r: SendResult) -> String? { if case .notSent(let s) = r { s } else { nil } }

@Suite struct AnswerSenderTests {
    @Test("A1 the only write is a comment") func write() {
        let r = writer.comment(card: "id-1", text: "per line")
        #expect(r.httpMethod == "POST")
        #expect(r.url?.absoluteString == "https://api.trello.com/1/cards/id-1/actions/comments")
        let auth = r.value(forHTTPHeaderField: "Authorization") ?? ""
        #expect(auth.contains("KEYKEY") && auth.contains("TOKTOK"))
        #expect(r.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("application/x-www-form-urlencoded") == true)
        let body = r.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(!body.isEmpty && !body.contains("KEYKEY") && !body.contains("TOKTOK"))
    }

    @Test("A2 the text arrives character by character") func exact() {
        for t in [tricky, "a+b", "100%25", "x&text=y"] { #expect(formText(writer.comment(card: "id-1", text: t)) == t, "\(t)") }
    }

    @Test("A3 reading one card is a GET") func readOne() {
        let r = reader.card("id-1")
        #expect(r.httpMethod == "GET" && r.httpBody == nil && r.url?.path == "/1/cards/id-1" && r.url?.host == "api.trello.com")
        #expect(r.url?.absoluteString.contains("TOKTOK") == false)
    }

    @Test("A14 reads again, then posts once") func once() async {
        let t = FakeTrello()
        let r = await send(t, pending(tricky))
        #expect(r == .sent(AnswerWindow(askAt: asked, phaseAt: asked, resumeTo: "building")))
        let log = await t.log, posted = await t.posted
        #expect(Set(log.dropLast()) == ["GET /1/cards/id-1", "GET /1/cards/id-1/actions"])
        #expect(log.last == "POST /1/cards/id-1/actions/comments")
        #expect(posted == [tricky])
    }

    @Test("A15 does not post when anything changed") func changed() async {
        func check(_ name: String, _ answer: PendingAnswer = pending(), state: CardState? = open, readable: Bool = true, _ change: @Sendable (isolated FakeTrello) -> Void = { _ in }) async {
            let t = FakeTrello()
            await t.set(change)
            let r = await send(t, answer, state: state, readable: readable)
            #expect(reason(r)?.isEmpty == false, "\(name)")
            let posted = await t.posted
            #expect(posted.isEmpty, "\(name)")
        }
        await check("new ask") { $0.comments.append((ago(1), "Dispatcher | Sergio ask: Verifier asks: something else?")) }
        await check("same words, asked again") { $0.comments.append((ago(1), askText)) }
        await check("answered meanwhile") { $0.comments.append((ago(1), "per invoice")) }
        await check("archived") { $0.closed = true }
        await check("in Done") { $0.list = "Done" }
        await check("in Discarded") { $0.list = "Discarded" }
        await check("card not readable") { $0.cardStatus = 429 }
        await check("comments not readable") { $0.commentsStatus = nil }
        await check("state not readable", readable: false)
        await check("not tracked", state: nil)
        for p in [Phase.stopped, .approval, .building] { var s = open; s.phase = p; await check("\(p)", state: s) }
        var start = open; start.resumeTo = "starting"
        await check("needs retry", state: start)
        await check("signed", pending("Sergio | per line"))
    }

    @Test("A16 a timeout never posts twice") func timeout() async {
        for status in [nil, 500, 502, 504] as [Int?] {
            let landed = FakeTrello(), lost = FakeTrello(), blind = FakeTrello()
            await landed.set { $0.postStatus = status }
            await lost.set { $0.postStatus = status; $0.lands = false }
            await blind.set { $0.postStatus = status; $0.readableAfterPost = false }
            if case .sent = await send(landed) {} else { Issue.record("landed, \(String(describing: status))") }
            #expect(reason(await send(lost))?.isEmpty == false)
            if case .unsure(let s) = await send(blind) { #expect(!s.isEmpty) } else { Issue.record("blind, \(String(describing: status))") }
            for t in [landed, lost, blind] { let n = await t.posted.count; #expect(n == 1) }
        }
        // Answering again after one that landed late is stopped by the check before sending.
        let late = FakeTrello()
        await late.set { $0.postStatus = nil; $0.readableAfterPost = false }
        _ = await send(late)
        await late.set { $0.commentsStatus = 200 }
        #expect(reason(await send(late))?.contains("answered") == true)
        let n = await late.posted.count
        #expect(n == 1)
    }

    @Test("A17 a refusal is not sent") func refused() async {
        for status in [400, 401, 403, 404, 429] {
            let t = FakeTrello()
            await t.set { $0.postStatus = status; $0.lands = false }
            #expect(reason(await send(t))?.isEmpty == false, "\(status)")
            let n = await t.posted.count
            #expect(n == 1, "\(status)")
        }
    }
}
