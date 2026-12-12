import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CherryCore

// The iPad's Decisions screen (CF-212): GET remote/snapshot as CherryAgent serves it, and answers sent like the Mac's.
// Every sample is invented.

/// D7's own example, kept up to date by RemoteSnapshotRouteTests.
private let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../CherryStoreTests/Fixtures/remote-snapshot.json").standardizedFileURL

@Suite struct RemoteSnapshotTests {
    private func snapshot() throws -> RemoteSnapshot { try RemoteSnapshot(data: Data(contentsOf: fixture)) }
    private func decision() throws -> RemoteSnapshot.Decision { try #require(try snapshot().decisions.first) }

    @Test("Decoding D7's fixture gives its columns, decisions and running/stuck flags")
    func decodesFixture() throws {
        let s = try snapshot()
        #expect(s.dispatcherReadable)
        #expect(s.columns.map(\.kind) == [.toDo, .ready, .building, .verifying, .needsYou, .done])
        #expect(s.columns.map(\.cards.count) == [1, 0, 2, 0, 1, 0])

        #expect(s.card("CF-2")?.running == true)
        #expect(s.card("CF-2")?.stuck == nil)
        #expect(s.card("CF-3")?.running == false)
        #expect(s.card("CF-3")?.stuck == "Blocked 2 times")
        #expect(s.card("CF-4")?.stuck == "Depends on a card that was not found")
        #expect(s.card("CF-9") == nil)

        #expect(s.decisions.count == 1)
        let d = try decision()
        #expect(d.card == "CF-1")
        #expect(d.title == "Pick a payment provider")
        #expect(d.project == "Shop")
        #expect(d.question == "Builder asks: Stripe or Adyen for card payments?")
        #expect(d.options.map(\.label) == ["Look at the pull request", "Open the card"])
        #expect(d.options.map(\.action) == [.openPR, .openCard])
        #expect(d.options.first?.url == URL(string: "https://github.com/acme/shop/pull/7"))
        #expect(d.replies.isEmpty) // no reply options, so the screen shows a text field

        let w = try #require(d.answerWindow)
        #expect(abs(w.askAt.timeIntervalSince1970 - 1_796_730_600.123) < 0.0005) // milliseconds kept, like the dispatcher's
        #expect(abs((w.phaseAt?.timeIntervalSince1970 ?? 0) - 1_796_730_600.456) < 0.0005)
        #expect(w.resumeTo == "building")
        #expect(w.questions == 0)
    }

    @Test("A reply option and a decision nobody can answer decode too")
    func replyOptionsAndClosedWindow() throws {
        let s = try RemoteSnapshot(data: json("""
        {"columns":[],"dispatcher":"unreadable","decisions":[
          {"card":"CF-7","title":"Start again","project":"Garden","question":"It failed to start.","answerWindow":null,
           "options":[{"action":"reply","label":"Retry","detail":"Starts it again.","recommended":true,"text":"retry"}]}
        ]}
        """))
        #expect(!s.dispatcherReadable)
        let d = try #require(s.decisions.first)
        #expect(d.answerWindow == nil)
        #expect(d.replies.map(\.text) == ["retry"])
        #expect(d.options.first?.recommended == true)
        #expect(d.answerProblem("retry") == "The dispatcher is not waiting for an answer right now.")
    }

    @Test("Text the Mac's answerProblem refuses is refused on the iPad with the same message", arguments: [
        "", "   \n ", "Builder | done", "override: use Adyen", String(repeating: "a", count: 16_385),
    ])
    func refusedLikeTheMac(_ text: String) throws {
        let d = try decision()
        let window = try #require(d.answerWindow)
        let mac = try #require(answerProblem(text, window))
        #expect(d.answerProblem(text) == mac)

        var answers = RemoteAnswers()
        #expect(answers.add(text, typed: true, to: d, now: noon) == mac)
        #expect(answers.outbox.items.isEmpty)
    }

    @Test("Only retry is taken where the dispatcher waits to start, as on the Mac")
    func startingTakesOnlyRetry() throws {
        var d = try decision()
        d.answerWindow?.resumeTo = "starting"
        #expect(d.answerProblem("Use Adyen") == "Here the dispatcher only understands the word retry.")
        #expect(d.answerProblem(" retry ") == nil)
    }

    @Test("The answer request is CherryWriter().comment(card:text:) for the same card and text")
    func answerRequestIsTheMacsComment() throws {
        for text in ["Adyen", "  Stripe, because it is cheaper\nand we know it  ", "50% & more = yes?"] {
            let request = RemoteSnapshot.answerRequest(card: "CF-1", text: text)
            #expect(request == agentRoute(CherryWriter().comment(card: "CF-1", text: text)))
            #expect(request?.method == "POST")
            #expect(request?.target == "/1/cards/CF-1/actions/comments")
            #expect(request?.headers["X-Cherry-Author"] == "user")
        }
    }

    @Test("Send waits 5 s in the outbox; Undo gives the typed text back; when due it is handed over once and posted as the comment")
    func outboxRoundTrip() throws {
        let d = try decision()
        var answers = RemoteAnswers()
        #expect(answers.add("Use Adyen", typed: true, to: d, now: noon) == nil)
        #expect(answers.pending("CF-1")?.sendAt == noon.addingTimeInterval(Outbox.delay))
        #expect(answers.add("Stripe", typed: true, to: d, now: noon) == "An answer to this card is already on its way.")

        #expect(answers.undo("CF-1")?.text == "Use Adyen")
        #expect(answers.pending("CF-1") == nil)

        #expect(answers.add("Use Adyen", typed: true, to: d, now: noon) == nil)
        #expect(answers.begin("CF-1", now: noon.addingTimeInterval(4)) == nil) // not due yet
        let begun = answers.begin("CF-1", now: noon.addingTimeInterval(5))
        let due = try #require(begun)
        #expect(answers.begin("CF-1", now: noon.addingTimeInterval(6)) == nil) // handed over once
        #expect(answers.undo("CF-1") == nil) // too late to take back
        #expect(RemoteSnapshot.answerRequest(card: due.id, text: due.text) == agentRoute(CherryWriter().comment(card: "CF-1", text: "Use Adyen")))

        answers.finished("CF-1", sent: true, window: d.answerWindow)
        #expect(answers.pending("CF-1") == nil)
    }

    @Test("A sent decision leaves the list; it comes back when the dispatcher asks something new")
    func sentDecisionLeaves() throws {
        let s = try snapshot()
        let d = try decision()
        var answers = RemoteAnswers()
        #expect(answers.waiting(s).map(\.card) == ["CF-1"])
        answers.finished("CF-1", sent: true, window: d.answerWindow)
        #expect(answers.waiting(s).isEmpty)

        var asked = s
        asked.decisions[0].answerWindow?.askAt = noon
        #expect(answers.waiting(asked).map(\.card) == ["CF-1"])
        // A failure keeps it in the list.
        var failed = RemoteAnswers()
        failed.finished("CF-1", sent: false, window: d.answerWindow)
        #expect(failed.waiting(s).map(\.card) == ["CF-1"])
    }

    @Test("Leaving the app takes back answers not handed over yet, and keeps one already being sent")
    func leavingTakesBack() throws {
        let d = try decision()
        var other = d
        other.card = "CF-8"
        var answers = RemoteAnswers()
        #expect(answers.add("Use Adyen", typed: true, to: d, now: noon) == nil)
        #expect(answers.add("Stripe", typed: false, to: other, now: noon) == nil)
        _ = answers.begin("CF-8", now: noon.addingTimeInterval(5))
        #expect(answers.takeBackAll().map(\.id) == ["CF-1"])
        #expect(answers.outbox.items.map(\.id) == ["CF-8"])
    }

    @Test("The idea request is POST remote/feature-ideas with the project, title and idea")
    func ideaRequest() throws {
        let r = RemoteSnapshot.ideaRequest(project: "Shop", title: "Gift cards", idea: "Let people buy a gift card.")
        #expect(r.method == "POST")
        #expect(r.target == "/remote/feature-ideas")
        #expect(r.headers["Content-Type"] == "application/json")
        let body = try #require(try JSONSerialization.jsonObject(with: r.body) as? [String: String])
        #expect(body == ["project": "Shop", "title": "Gift cards", "idea": "Let people buy a gift card."])
        #expect(RemoteSnapshot.ideaProblem(title: "  ", idea: "x") == "Give the idea a title of 1 to 120 characters.")
        #expect(RemoteSnapshot.ideaProblem(title: "Gift cards", idea: String(repeating: "a", count: 8_001)) == "Keep the idea to 8000 characters.")
        #expect(RemoteSnapshot.ideaProblem(title: "Gift cards", idea: "Let people buy one.") == nil)
    }

    @Test("The snapshot is read with GET remote/snapshot")
    func snapshotRequest() {
        #expect(RemoteSnapshot.request.method == "GET")
        #expect(RemoteSnapshot.request.target == "/remote/snapshot")
    }

    @Test("F1: a due answer is posted only while its question is still the one open; otherwise it comes back with why")
    func dueAnswerChecksTheQuestion() throws {
        let s = try snapshot()
        let d = try decision()
        var answers = RemoteAnswers()
        #expect(answers.add("Use Adyen", typed: true, to: d, now: noon) == nil)
        let item = try #require(answers.pending("CF-1"))
        #expect(answers.problem(item, now: s) == nil)

        var closed = s
        closed.decisions = []
        #expect(answers.problem(item, now: closed) == "The question was answered or closed, so nobody would read this answer.")

        var notWaiting = s
        notWaiting.decisions[0].answerWindow = nil
        #expect(answers.problem(item, now: notWaiting) == "The dispatcher is not waiting for an answer right now.")

        var changed = s
        changed.decisions[0].answerWindow?.askAt = noon
        #expect(answers.problem(item, now: changed) == "The question on the card changed.")

        var starting = s
        starting.decisions[0].answerWindow?.resumeTo = "starting"
        #expect(answers.problem(item, now: starting) == "Here the dispatcher only understands the word retry.")
    }

    @Test("F2: once a POST came back 200, that question takes no second answer, even before a refresh")
    func noSecondAnswerAfterA200() throws {
        let d = try decision()
        var answers = RemoteAnswers()
        #expect(!answers.answered(d))
        #expect(answers.add("Use Adyen", typed: true, to: d, now: noon) == nil)
        _ = answers.begin("CF-1", now: noon.addingTimeInterval(5))
        answers.finished("CF-1", sent: true, window: d.answerWindow)
        #expect(answers.answered(d))
        #expect(answers.add("Use Adyen", typed: true, to: d, now: noon) == "You already answered this. The dispatcher has not picked it up yet.")
        #expect(answers.outbox.items.isEmpty)
        // A new question on the card can be answered again.
        var asked = d
        asked.answerWindow?.askAt = noon
        #expect(!answers.answered(asked))
        #expect(answers.add("Stripe", typed: true, to: asked, now: noon) == nil)
    }

    @Test("F8: an idea nobody confirmed is reported as unconfirmed, not as not sent")
    func ideaUnconfirmed() {
        #expect(RemoteSnapshot.ideaMessage(status: nil, data: Data()) == "Your Mac did not confirm this idea. It may have arrived, so look in New feature on your Mac before you send it again.")
        #expect(RemoteSnapshot.ideaMessage(status: 400, data: json(#"{"error":"Give the idea a title of 1 to 120 characters."}"#)) == "Not sent. Give the idea a title of 1 to 120 characters.")
    }

    @Test("F4: a card the board does not have is read by id, as GET 1/cards/<id> gives it")
    func cardByID() throws {
        let r = RemoteBoard.cardRequest(card: "CF-1")
        #expect(r.method == "GET")
        #expect(r.target == "/1/cards/CF-1")
        let card = try RemoteBoard.card(reply: json(#"{"closed":false,"id":"CF-1","list":{"id":"l-needs","name":"Needs Sergio"},"name":"[Shop] Pick a payment provider","shortLink":"sl1"}"#), topic: "Payments")
        #expect(card.id == "CF-1")
        #expect(card.project == "Shop")
        #expect(card.title == "Pick a payment provider")
        #expect(card.topic == "Payments")
        #expect(card.list == .needsYou)
        #expect(card.shortLink == "sl1")
        #expect(throws: (any Error).self) { try RemoteBoard.card(reply: json("[]"), topic: nil) }
    }

    @Test("F1: of the snapshot reads, only one sent later than the one shown replaces it")
    func latestSnapshotWins() throws {
        var reads = SnapshotReads()
        let early = reads.start(), late = reads.start()
        let lateShown = reads.take(late)
        let earlyShown = reads.take(early) // came back after a newer read was shown: dropped
        let next = reads.start()
        let nextShown = reads.take(next)
        #expect(lateShown)
        #expect(!earlyShown)
        #expect(nextShown)
    }

    @Test("F1: the send-time read decides; a newer refresh that failed cannot let an older open snapshot override its closure")
    func sendTimeReadDecides() throws {
        let open = try snapshot()
        let d = try decision()
        var answers = RemoteAnswers()
        #expect(answers.add("Use Adyen", typed: true, to: d, now: noon) == nil)
        let item = try #require(answers.pending("CF-1"))

        var reads = SnapshotReads()
        let cachedRead = reads.start()
        _ = reads.take(cachedRead) // the older snapshot, still showing the question open, is what the iPad shows
        let sendRead = reads.start() // 1. the send-time read: it comes back with the question closed
        var closed = open
        closed.decisions = []
        let newer = reads.start() // 2. a newer refresh fails with 503; its reply was taken, so nothing older is shown after it
        _ = reads.take(newer)
        let newest = reads.take(sendRead)
        #expect(!newest)

        // 3. The cached snapshot still shows it open. 4. No POST: the answer comes back with the closure.
        let problem = answers.sendProblem(item, fresh: closed, freshIsNewest: newest, cached: open)
        #expect(problem == "The question was answered or closed, so nobody would read this answer.")

        // A cached snapshot can add a refusal a newer read saw, but only when the send-time read is not the newest.
        #expect(answers.sendProblem(item, fresh: open, freshIsNewest: false, cached: closed) == "The question was answered or closed, so nobody would read this answer.")
        #expect(answers.sendProblem(item, fresh: open, freshIsNewest: true, cached: closed) == nil)
        #expect(answers.sendProblem(item, fresh: open, freshIsNewest: false, cached: nil) == nil)
    }

    @Test("F11: an answer POST with no response is given back as unconfirmed")
    func answerUnconfirmed() {
        #expect(RemoteSnapshot.answerMessage(status: nil, data: Data()) == "Your Mac did not confirm this answer. It may have arrived. Check the card's comments before answering again.")
    }
}
