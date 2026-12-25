import Foundation
import Testing
@testable import CherryCore

// CF-312: "Mark as delivered" on the Decisions screen. Every sample is invented.

private func task(_ list: ListKind, id: String = "CF-9") -> TaskItem {
    TaskItem(id: id, shortLink: id, url: URL(string: "cherryflow://card/\(id)")!, project: "Garden", title: "Water schedule", list: list, status: "", running: false, repo: "acme/garden")
}

private func decision(_ list: ListKind?) -> Decision {
    var d = classify(ask: "Builder asks: the work is already on main. Close it as a no-op?", pr: nil)
    d.card = list.map { task($0) }
    d.ask = TrelloComment(at: ago(30), text: "Builder asks: the work is already on main. Close it as a no-op?", id: "c41")
    return d
}

private let utc = TimeZone(identifier: "UTC")!

/// Records each step in order, as CherryAgent would see them.
private actor World {
    var log: [String] = []
    func add(_ s: String) { log.append(s) }
}

private let shownAsk = TrelloComment(at: ago(30), text: "Dispatcher | Sergio ask: Builder asks: the work is already on main. Close it as a no-op?", id: "c41")

private func steps(_ w: World, comments: [TrelloComment]? = [shownAsk], status: Int? = 200, stop: SendBackProblem? = nil, logStop: Bool = false) -> DeliveredSteps {
    DeliveredSteps(
        readComments: { await w.add("read"); return comments },
        stopBuilder: { if logStop { await w.add("stop builder") }; return stop },
        deliver: { since, text in await w.add("deliver since=\(since ?? "-") " + text); return (status, status == 200 ? "" : "refused") })
}

@Suite struct MarkDeliveredTests {
    @Test("S5 AC1 the action is offered for a card in Needs you, and for no other card") func onlyNeedsYou() {
        #expect(decision(.needsYou).canMarkDelivered)
        for list in ListKind.allCases where list != .needsYou { #expect(!decision(list).canMarkDelivered, "\(list)") }
        #expect(!decision(nil).canMarkDelivered) // a decision with no card, such as the access digest
    }

    @Test("S1 AC2 F3 marking reads the comments, then moves the card and posts one comment in a single write") func oneWrite() async throws {
        let w = World()
        let text = try await performMarkDelivered(decision(.needsYou), reason: "", now: noon, timeZone: utc, steps: steps(w)).get()
        let log = await w.log
        #expect(log == ["read", "deliver since=c41 " + text] && text.hasPrefix("Marked delivered |"))
    }

    @Test("S2 the comment carries the date and the reason, when one was typed") func commentText() {
        let plain = deliveredComment(reason: "  ", at: noon, timeZone: utc)
        #expect(plain == "Marked delivered | Sergio marked this card delivered from Decisions on 2026-12-08 at 12:00 (+00:00). The work is already done; nothing more is built on this card.")
        let why = deliveredComment(reason: "Already on main since CF-200.\r\nAccepted twice.", at: noon, timeZone: utc)
        #expect(why == plain + "\nReason:\n> Already on main since CF-200.\n> Accepted twice.")
    }

    @Test("S3 AC3 the dispatcher never reads the comment as an answer or an override") func dispatcherIgnoresIt() {
        for reason in ["", "retry", "override: build it again", "go"] {
            let text = deliveredComment(reason: reason, at: noon, timeZone: utc)
            // The dispatcher's own rule: /^\s*[^|\n]{2,40} \|/ is a bot's comment, skipped by humanComments.
            #expect(looksSigned(text) && text.firstMatch(of: /^\s*[^|\n]{2,40} \|/) != nil)
            #expect(!text.lowercased().hasPrefix("override:") && !text.hasPrefix("Dispatcher |"))
            #expect(latestAsk([TrelloComment(at: noon, text: text)]) == nil) // not taken for a new ask either
        }
    }

    @Test("F2 a dispatcher status comment after the ask does not block; the write waits only on comments after the read") func statusComment() async throws {
        let status = TrelloComment(at: ago(10), text: "Dispatcher | Dispatcher error 3x while waiting: timeout. Still retrying.", id: "c44")
        let bot = TrelloComment(at: ago(5), text: "Trello Desk | synced", id: "c45")
        #expect(deliveryCheck(comments: [bot, status, shownAsk], shown: decision(.needsYou).ask) == .go(since: "c45"))
        let w = World()
        let text = try await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w, comments: [status, shownAsk])).get()
        #expect(await w.log == ["read", "deliver since=c44 " + text])
    }

    @Test("F2 S3 a newer question, or an answer the dispatcher already passed on, refuses before any write") func refusedOnFreshRead() async {
        let newer = TrelloComment(at: ago(2), text: "Dispatcher | Sergio ask: Verifier asks: which branch?", id: "c50")
        let resumed = TrelloComment(at: ago(3), text: "Dispatcher | Got Sergio's answer; resuming building.", id: "c49")
        guard case .refuse(let a) = deliveryCheck(comments: [newer, shownAsk], shown: shownAsk), case .refuse(let b) = deliveryCheck(comments: [resumed, shownAsk], shown: shownAsk) else {
            Issue.record("expected refusals"); return
        }
        #expect(a == "The dispatcher asked something new on this card, so nothing was done. Look at it again.")
        #expect(b == "The dispatcher already passed an answer on and resumed the card, so nothing was done.")
        for comments in [[newer, shownAsk], [resumed, shownAsk], nil] {
            let w = World()
            if case .success = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w, comments: comments)) { Issue.record("should refuse") }
            #expect(await w.log == ["read"])
        }
    }

    @Test("F6 a reply the dispatcher has not taken yet refuses the delivery, except where replies are ignored") func pendingReply() async {
        let reply = TrelloComment(at: ago(5), text: "Looks done to me, close it.", id: "c45")
        guard case .refuse(let why) = deliveryCheck(comments: [reply, shownAsk], shown: shownAsk) else { Issue.record("expected a refusal"); return }
        #expect(why == "A reply on this card still waits for the dispatcher, and it would resume the card. Mark it delivered once the dispatcher has taken it.")
        #expect(deliveryCheck(comments: [reply, shownAsk], shown: shownAsk, readsReplies: false) == .go(since: "c45"))
        // Through the whole flow: an asking card is refused before any write, an approval goes ahead.
        var asking = decision(.needsYou); asking.card?.phase = .asking
        let w = World()
        if case .success = await performMarkDelivered(asking, reason: "", now: noon, steps: steps(w, comments: [reply, shownAsk])) { Issue.record("should refuse") }
        #expect(await w.log == ["read"])
        var approval = decision(.needsYou); approval.card?.phase = .approval
        let w2 = World()
        if case .failure = await performMarkDelivered(approval, reason: "", now: noon, steps: steps(w2, comments: [reply, shownAsk])) { Issue.record("should go ahead") }
        #expect(await w2.log.count == 2)
    }

    @Test("F1 a stopped card with an old reply is delivered") func stoppedOldReply() async {
        let reply = TrelloComment(at: ago(5), text: "Looks done to me, close it.", id: "c45")
        var stopped = decision(.needsYou); stopped.card?.phase = .stopped
        let w = World()
        let r = await performMarkDelivered(stopped, reason: "", now: noon, steps: steps(w, comments: [reply, shownAsk]))
        if case .failure(let p) = r { Issue.record("a stopped card must go ahead: \(p.message)") }
        let log = await w.log
        #expect(log.first == "read" && (log.last ?? "").hasPrefix("deliver since=c45 "))
        // The check itself goes ahead for it, and still refuses the same reply on a card that is not stopped.
        #expect(deliveryCheck(comments: [reply, shownAsk], shown: shownAsk, readsReplies: false) == .go(since: "c45"))
        var asking = decision(.needsYou); asking.card?.phase = .asking
        let w2 = World()
        if case .success = await performMarkDelivered(asking, reason: "", now: noon, steps: steps(w2, comments: [reply, shownAsk])) { Issue.record("must refuse") }
        #expect(await w2.log == ["read"])
    }

    @Test("F1 a stopped card whose last answer the dispatcher took is delivered") func stoppedAfterReceipt() async {
        let reply = TrelloComment(at: ago(6), text: "Accepted, the work is on main.", id: "c45")
        let receipt = TrelloComment(at: ago(5), text: "Dispatcher | Got Sergio's answer; resuming building.", id: "c46")
        var stopped = decision(.needsYou); stopped.card?.phase = .stopped
        let w = World()
        if case .failure(let p) = await performMarkDelivered(stopped, reason: "", now: noon, steps: steps(w, comments: [receipt, reply, shownAsk])) { Issue.record("must go ahead: \(p.message)") }
        let log = await w.log
        #expect(log.count == 2 && log[1].hasPrefix("deliver since=c46 "))
        // On a card the dispatcher still follows, the receipt still means an agent was resumed.
        var asking = decision(.needsYou); asking.card?.phase = .asking
        guard case .refuse(let why) = deliveryCheck(comments: [receipt, shownAsk], shown: asking.ask) else { Issue.record("expected a refusal"); return }
        #expect(why == "The dispatcher already passed an answer on and resumed the card, so nothing was done.")
    }

    @Test("F8 the builder is stopped and confirmed stopped before the card is Done; unconfirmed, nothing is written") func builderStoppedFirst() async throws {
        // The send-back's ledger entry is gone (the dispatcher saw a new head) and T3 could not be read: the stop still runs.
        let w = World()
        let text = try await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w, logStop: true)).get()
        #expect(await w.log == ["read", "stop builder", "deliver since=c41 " + text])
        // The stop failed, or T3 never confirmed it: the card is not moved.
        let w2 = World()
        let r = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w2, stop: SendBackProblem(message: "The builder did not confirm it stopped, so nothing was done. Try again in a moment."), logStop: true))
        if case .failure(let p) = r { #expect(p.message.hasPrefix("The builder did not confirm it stopped")) } else { Issue.record("must not deliver") }
        #expect(await w2.log == ["read", "stop builder"])
        // A refused check never stops anything.
        let w3 = World()
        _ = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w3, comments: nil, logStop: true))
        #expect(await w3.log == ["read"])
        // What counts as stopped, from `t3ctl status --json` after `t3ctl stop` (which holds the queue).
        #expect(builderStopped(statusJSON: #"{"state":"idle","queued":0,"queueHeld":false}"#))
        #expect(builderStopped(statusJSON: #"{"state":"asked-you","queued":1,"queueHeld":true}"#))
        #expect(!builderStopped(statusJSON: #"{"state":"running","queued":0}"#))
        #expect(!builderStopped(statusJSON: #"{"state":"idle","queued":1,"queueHeld":false}"#))
        #expect(!builderStopped(statusJSON: "t3ctl: no such thread"))
        #expect(builderStopArgs(t3ctl: "/t/t3ctl", thread: "thread-build-7") == ["/t/t3ctl", "stop", "--thread", "thread-build-7", "--reason", "Cherry Flow: card marked delivered"])
        #expect(builderStatusArgs(t3ctl: "/t/t3ctl", thread: "thread-build-7") == ["/t/t3ctl", "status", "--thread", "thread-build-7", "--json"])
        let glue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(glue.contains("guard case .success(let state) = read else { return failed("))
        #expect(glue.contains("if try await stopAndConfirmThread(builder, native: commands.native, runner: commands.runner, t3: commands.t3) { return nil }"))
        #expect(!glue.contains("deliveryWaitForBuilder"))
    }

    @Test("F8 a builder with an open question or approval has no run going, so it counts as stopped") func waitingBuilderIsStopped() {
        // t3ctl says "waiting" only when the thread has no active run; with one it says "running", whatever else is open.
        #expect(builderStopped(statusJSON: #"{"state":"waiting","pendingRequests":1,"queued":0,"queueHeld":false}"#))
        #expect(builderStopped(statusJSON: #"{"state":"waiting","pendingRequests":1,"queued":1,"queueHeld":true}"#))
        // Queued work that is not held can still start by itself, and a run that is going is never stopped.
        #expect(!builderStopped(statusJSON: #"{"state":"waiting","pendingRequests":1,"queued":1,"queueHeld":false}"#))
        #expect(!builderStopped(statusJSON: #"{"state":"running","pendingRequests":1,"queued":0}"#))
    }

    @Test("F9 a send-back made on another board with the same card id does not block this board's delivery") func sendBackOtherBoard() throws {
        let plan = SendBackPlan(route: .builder(thread: "thread-a"), cardComment: "Sent back", builderMessage: "fix", head: "fb83cc2")
        var ledger = SendBackLedger()
        ledger.followed["CF-1"] = SentBack(plan: plan, progress: SendBackProgress(told: true), at: ago(1), board: "board-a")
        // On board B it never blocks, whatever builder the app holds, even A's own left over after a failed refresh.
        for builder in [nil, "thread-b", "thread-a"] { #expect(deliveryWaitForSendBack(ledger, card: "CF-1", board: "board-b", builder: builder) == nil) }
        #expect(deliveryWaitForSendBack(ledger, card: "CF-1", board: "board-a", builder: nil) != nil)
        // A send-back saved before boards were recorded counts only for the board whose dispatcher has its builder.
        var old = SendBackLedger(); old.followed["CF-1"] = SentBack(plan: plan, progress: SendBackProgress(told: true), at: ago(1))
        #expect(deliveryWaitForSendBack(old, card: "CF-1", board: "board-b", builder: "thread-b") == nil)
        #expect(deliveryWaitForSendBack(old, card: "CF-1", board: "board-b", builder: nil) == nil)
        #expect(deliveryWaitForSendBack(old, card: "CF-1", board: "board-a", builder: "thread-a") != nil)
        // The builder comes only from the current folder's dispatcher files, never a stale read of another folder.
        let glue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(glue.contains("filesFolder == folder && files.problem == nil ? files.value?.cards[card]?.builder : nil"))
        #expect(glue.contains("deliveryWaitForSendBack(sendBack15.ledger, card: id, board: \"\\(store)\", builder: currentBuilder(id))"))
        // Send-backs record the board they were made on.
        let sb = try sourceLines("Sources/CherryFlow/AppModel+SendBack15.swift").joined(separator: "\n")
        #expect(sb.contains("HeldSendBack(note: note, ask: ask, board: board)") && sb.components(separatedBy: "board: $0.followed[id]?.board ?? board)").count == 3)
    }

    @Test("F10 delivering board B's card leaves board A's held send-back and handled ask, even when their comment ids match") func clearOnlyOwnBoard() throws {
        let plan = SendBackPlan(route: .builder(thread: "thread-a"), cardComment: "Sent back", builderMessage: "fix", head: "fb83cc2")
        let askA = TrelloComment(at: ago(9), text: "approve to ship.", id: "c1") // board B also has a c1 on its CF-1
        var ledger = SendBackLedger()
        ledger.followed["CF-1"] = SentBack(plan: plan, progress: SendBackProgress(told: true), at: ago(1), board: "board-a")
        ledger.held["CF-1"] = HeldSendBack(note: "n", ask: askA, board: "board-a"); ledger.handled["CF-1"] = askA
        var afterB = ledger
        afterB.delivered("CF-1", board: "board-b", builder: "thread-a")
        #expect(afterB == ledger)
        // A held one saved before boards were recorded is left too: it drops by itself once the card is no longer followed.
        var old = SendBackLedger(); old.held["CF-1"] = HeldSendBack(note: "n", ask: askA); old.handled["CF-1"] = askA
        var oldAfter = old; oldAfter.delivered("CF-1", board: "board-b", builder: nil)
        #expect(oldAfter == old)
        #expect(followHeld(old.held["CF-1"]!, state: CardState(shortLink: "CF-1", repo: "acme/garden", phase: .stopped), latestAsk: nil) == .drop)
        // Delivering A's own card clears A's entries.
        var afterA = ledger
        afterA.delivered("CF-1", board: "board-a", builder: nil)
        #expect(afterA.followed.isEmpty && afterA.held.isEmpty && afterA.handled.isEmpty)
    }

    @Test("F10 a refresh of board B neither drops nor sends board A's held send-back") func refreshLeavesOtherBoard() throws {
        let askA = TrelloComment(at: ago(9), text: "approve to ship.", id: "c1")
        var ledger = SendBackLedger()
        ledger.held["CF-1"] = HeldSendBack(note: "keep the old API", ask: askA, board: "board-a"); ledger.handled["CF-1"] = askA
        // B's CF-1 is stopped after its delivery: on board A that would drop the held send-back, on board B it is not looked at.
        #expect(followHeld(ledger.held["CF-1"]!, state: CardState(shortLink: "CF-1", repo: "acme/garden", phase: .stopped), latestAsk: nil) == .drop)
        #expect(!sendBackEntryHere("board-a", current: "board-b"))
        #expect(sendBackEntryHere("board-a", current: "board-a") && sendBackEntryHere(nil, current: "board-b"))
        // Both refresh loops check it before acting, so A's entry, note and draft stay as they were.
        let sb = try sourceLines("Sources/CherryFlow/AppModel+SendBack15.swift").joined(separator: "\n")
        #expect(sb.contains("for (id, h) in sendBack15.ledger.held where due(id, now) && sendBackEntryHere(h.board, current: here) {"))
        #expect(sb.contains("for (id, s) in sendBack15.ledger.followed where due(id, now) && sendBackEntryHere(s.board, current: here) {"))
        let followHeldBody = try #require(sb.components(separatedBy: "private func followHeld(_ data: DispatcherData, _ now: Date) {").dropFirst().first)
        let firstLines = followHeldBody.split(separator: "\n").prefix(3).joined(separator: "\n")
        #expect(firstLines.contains("let here = \"\\(store)\"") && firstLines.contains("sendBackEntryHere(h.board, current: here)"))
    }

    @Test("F8 the builder stopped is the one of the board receiving the Done write") func stopOnSameBoard() throws {
        let glue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        // The click needs the board on screen read from the current folder and store; the folder is pinned with the store.
        #expect(glue.contains("sample || (snapshotStore == store && snapshotFolder == folder && boardReadBegun != nil)"))
        #expect(glue.contains("guard case .cherry = pinned, snapshotStore == pinned, snapshotFolder == folder,"))
        #expect(glue.contains("let id = card.id, folder = folder, helper = helper"))
        // The stop reads that pinned folder's state; the write goes to that pinned store.
        #expect(glue.contains("Result { try readDispatcherState(folder) }") && glue.contains("since: since, comment: text), store: pinned)"))
        #expect(glue.contains("AppThreadCommands(thread: builder, store: pinned, helper: helper, dispatcher: folder)"))
        let model = try sourceLines("Sources/CherryFlow/AppModel.swift").joined(separator: "\n")
        #expect(model.contains("readBegun = begun; readFolder = from") && model.contains("if files.problem == nil { filesFolder = folder }"))
    }

    @Test("F4 a reason or a marking flag on one store is not seen on another store with the same card id") func keyedByStore() throws {
        let glue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(glue.contains("func deliveredKey(_ card: String, on store: CardStore) -> String { \"\\(store)|\\(card)\" }"))
        // The same key, built for two stores holding CF-1, differs, so a reason or flag stored under one is absent on the other.
        func key(_ card: String, _ store: CardStore) -> String { "\(store)|\(card)" }
        var state = (reasons: [String: String](), marking: Set<String>())
        let a = CardStore.cherry(socket: "/tmp/a.sock"), b = CardStore.cherry(socket: "/tmp/b.sock")
        state.reasons[key("CF-1", a)] = "done on a"; state.marking.insert(key("CF-1", a))
        #expect(state.reasons[key("CF-1", b)] == nil && !state.marking.contains(key("CF-1", b)) && key("CF-1", a) != key("CF-1", b))
        // Every read and write of the two uses that key: the current store, or the pinned one inside the delivery.
        for use in ["delivered16.marking.contains(deliveredKey(card, on: store))", "delivered16.marking.contains(deliveredKey(card.id, on: store))",
                    "delivered16.reasons[deliveredKey(card.id, on: store)] ?? \"\"", "delivered16.marking.insert(deliveredKey(id, on: pinned))",
                    "defer { delivered16.marking.remove(deliveredKey(id, on: pinned)) }", "let key = deliveredKey(id, on: pinned)", "delivered16.reasons[key] = nil",
                    "var deliveringHere: Set<String> { onThisStore(delivered16.marking) }"] {
            #expect(glue.contains(use), "\(use)")
        }
        let bare = glue.split(separator: "\n").filter { $0.contains("delivered16.reasons[") || $0.contains("delivered16.marking.") }
            .filter { !$0.contains("deliveredKey(") && !$0.contains("reasons[key]") && !$0.contains("onThisStore(") }
        #expect(bare.isEmpty, "\(bare)")
        let view = try sourceLines("Sources/CherryFlow/DecisionsView.swift").joined(separator: "\n")
        #expect(view.contains("let key = model.deliveredKey(id, on: model.store)") && view.contains("model.delivered16.marking.contains(key)") && !view.contains("delivered16.reasons[id]"))
    }

    @Test("F8 a send-back that told the builder, then got a 409 on the move, refuses the delivery and leaves all as it was") func sendBackTold() async throws {
        let head = "fb83cc2a1b2c3d4e5f60718293a4b5c6d7e8f901", pr = URL(string: "https://github.com/acme/garden/pull/59")!
        let state = CardState(shortLink: "CF-9", repo: "acme/garden", phase: .approval, builder: "thread-build-7", pr: pr, head: head)
        let w = World()
        let sb = SendBackSteps(
            readPR: { .success(PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: head)) },
            readState: { state },
            tellBuilder: { thread, _ in await w.add("builder " + thread); return nil },
            comment: { _ in await w.add("comment"); return nil },
            // CherryAgent answered 409 on the move to Building: the app's step reports the dispatcher moved on.
            moveToBuilding: { await w.add("move Building 409"); return sendBackMove(status: 409) == .failed ? SendBackProblem(message: "x") : nil })
        let out = try await performSendBack(ask: "approve to ship. Verifier PASS on fb83cc2; all checks: pass.", note: "", steps: sb).get()
        let log = await w.log
        #expect(out.progress.told && log.contains("move Building 409"))
        var ledger = SendBackLedger()
        ledger.followed["CF-9"] = SentBack(plan: out.plan, progress: out.progress, at: ago(1))
        let before = ledger, writes = await w.log.count
        // The delivery is refused before anything is read or written; the ledger and the card stay as they were.
        #expect(deliveryWaitForSendBack(ledger, card: "CF-9", board: "board-a", builder: "thread-build-7") == "This card was already sent back to the builder. Wait until the send-back is done, or cancel it.")
        let after = await w.log.count
        #expect(ledger == before && after == writes)
        // Not yet told, or no send-back: nothing to wait for.
        var untold = SendBackLedger(); untold.followed["CF-9"] = SentBack(plan: out.plan, progress: SendBackProgress(), at: ago(1))
        #expect(deliveryWaitForSendBack(untold, card: "CF-9", board: "board-a", builder: "thread-build-7") == nil && deliveryWaitForSendBack(SendBackLedger(), card: "CF-9", board: "board-a", builder: "thread-build-7") == nil)
        let glue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(glue.contains("if let told = deliveryWaitForSendBack(sendBack15.ledger, card: id, board: \"\\(store)\", builder: currentBuilder(id)) { return told }"))
        #expect(glue.contains("if let wait = deliveryWait(decision) { say(wait); return }"))
    }

    @Test("F5 a delivery with no answer is settled only by a board read begun after it") func reconcile() async {
        #expect(deliveryReconciled(list: .done, readBegun: ago(2), triedAt: ago(1)) == nil)
        #expect(deliveryReconciled(list: .done, readBegun: nil, triedAt: ago(1)) == nil)
        #expect(deliveryReconciled(list: .done, readBegun: noon, triedAt: ago(1)) == true)
        #expect(deliveryReconciled(list: .needsYou, readBegun: noon, triedAt: ago(1)) == false)
        #expect(deliveryReconciled(list: nil, readBegun: noon, triedAt: ago(1)) == false)
        let w = World()
        if case .failure(let p) = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w, status: nil)) { #expect(p.unknownOutcome) }
        if case .failure(let p) = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w, status: 409)) { #expect(!p.unknownOutcome) }
    }

    @Test("S3 AC3 once Done, no decision is shown for the card and its send-backs stop") func noResume() {
        #expect(!decision(.done).canMarkDelivered)
        var l = SendBackLedger()
        let plan = SendBackPlan(route: .builder(thread: "thread-build-7"), cardComment: "Sent back", builderMessage: "fix", head: "fb83cc2")
        l.followed["CF-9"] = SentBack(plan: plan, progress: SendBackProgress(told: true, commented: true, moved: true), at: ago(5))
        l.held["CF-8"] = HeldSendBack(note: "n", ask: TrelloComment(at: ago(9), text: "approve to ship.", id: "c8"), board: "board-a")
        l.handled["CF-8"] = TrelloComment(at: ago(9), text: "approve to ship.", id: "c8")
        l.delivered("CF-9", board: "board-a", builder: "thread-build-7")
        l.delivered("CF-8", board: "board-a", builder: nil)
        #expect(l.followed.isEmpty && l.held.isEmpty && l.handled.isEmpty)
    }

    @Test("F3 a card the dispatcher moved on, or no answer, changes nothing and is never retried by itself") func noRetry() async {
        let w = World()
        let r = await performMarkDelivered(decision(.needsYou), reason: "done", now: noon, steps: steps(w, status: 409))
        guard case .failure(let p) = r else { Issue.record("expected a refusal"); return }
        #expect(p.message == "The card changed since this decision was shown, so nothing was done. Look at it again.")
        #expect(await w.log.count == 2)
        let w2 = World()
        let lost = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w2, status: nil))
        #expect(await w2.log.count == 2) // one write, no second comment
        if case .failure(let p2) = lost { #expect(p2.message.hasPrefix("CherryAgent did not answer")) } else { Issue.record("expected a failure") }
        let w3 = World()
        if case .failure(let p3) = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w3, status: 500)) { #expect(p3.message == "The card was not moved to Done: refused") }
    }

    @Test("S5 a card outside Needs you, or a reason too long, changes nothing") func refusedBeforeAnything() async {
        let w = World()
        let wrong = await performMarkDelivered(decision(.verifying), reason: "", now: noon, steps: steps(w))
        let long = await performMarkDelivered(decision(.needsYou), reason: String(repeating: "a", count: deliveredReasonLimit + 1), now: noon, steps: steps(w))
        #expect(await w.log.isEmpty)
        if case .failure(let p) = wrong { #expect(p.message == "Only a card that waits in Needs you can be marked delivered.") } else { Issue.record("expected a refusal") }
        if case .failure(let p) = long { #expect(p.message == "The reason is 501 characters long; the most is 500.") } else { Issue.record("expected a refusal") }
        #expect(deliveredReasonProblem(String(repeating: "a", count: deliveredReasonLimit)) == nil)
    }

    @Test("F5 a send-back cannot start on a card being marked delivered, or marked") func sendBackSerialized() async throws {
        #expect(sendBackBlocked("CF-9", delivering: ["CF-9"], delivered: []))
        #expect(sendBackBlocked("CF-9", delivering: [], delivered: ["CF-9"]))
        #expect(!sendBackBlocked("CF-9", delivering: ["CF-8"], delivered: ["CF-7"]))
        // Both send-back entries (a click or a held one, and a retry of missing steps) check it before telling the builder.
        let glue = try sourceLines("Sources/CherryFlow/AppModel+SendBack15.swift").joined(separator: "\n")
        let guardLine = "guard !sendBack15.sending.contains(id), !sendBackBlocked(id, delivering: deliveringHere, delivered: deliveryHolds) else { return }"
        for entry in ["private func sendBack(card id: String, title: String, pr: URL, ask: TrelloComment, note: String) async {", "private func finishSendBack(card id: String, pr: URL, sent: SentBack) async {"] {
            let body = try #require(glue.components(separatedBy: entry).dropFirst().first)
            #expect(body.split(separator: "\n").prefix(3).contains { $0.contains(guardLine) }, "\(entry)")
        }
        // And the delivery waits while a send-back is under way.
        let delivered = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(delivered.contains("if sendBack15.sending.contains(id) { return String(localized: \"A send-back of this card is under way."))
        // A delivery with no answer keeps send-backs away until a board read settles it (F5, round 2).
        #expect(delivered.contains("if p.unknownOutcome { delivered16.unsure[key] = Date() }"))
        #expect(delivered.contains("var deliveryHolds: Set<String> { markedDelivered.union(onThisStore(delivered16.unsure.keys)) }"))
        let model = try sourceLines("Sources/CherryFlow/AppModel.swift").joined(separator: "\n")
        let published = try #require(model.range(of: "snapshotStore = trelloStore; boardReadBegun = readBegun; snapshotFolder = readFolder"))
        let reconciled = try #require(model.range(of: "if !initialReadsPending {\n            reconcileDeliveries()"))
        #expect(published.upperBound < reconciled.lowerBound)
    }

    @Test("F1 F4 the action stays reachable for answered cards, waits for an answer in flight, and is pinned to one store") func appGlue() throws {
        let view = try sourceLines("Sources/CherryFlow/DecisionsView.swift").joined(separator: "\n")
        #expect(view.contains("if model.canMarkDelivered(decision) { DeliveredField(decision: decision) }"))
        #expect(view.contains("if !waiting.isEmpty { AnsweredStillWaiting(decisions: waiting) }"))
        let glue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(glue.contains("return onCherry && boardOnScreenIsCurrent && !markedDelivered.contains(id)") && !glue.contains("!answered(id)"))
        // F1 round 2: every card in Needs you, a held send-back's too, and no reply starts during a delivery.
        #expect(glue.contains("snapshot.decisions.filter { d in") && !glue.contains("withoutSentBack("))
        let model = try sourceLines("Sources/CherryFlow/AppModel.swift").joined(separator: "\n")
        #expect(model.contains("if let busy = deliveryBusy(card.id) { return busy }") && model.contains("deliveryBusy($0.id) == nil") && model.contains("if let busy = deliveryBusy(card) { say(busy); return }"))
        // F4 round 2: the decision on screen must come from the store the requests go to.
        #expect(glue.contains("guard case .cherry = pinned, snapshotStore == pinned, snapshotFolder == folder, let done = lists[.done], let needs = lists[.needsYou] else {"))
        #expect(glue.contains("if outbox.items.contains(where: { $0.id == id })"))
        #expect(glue.contains("CherryWriter().comments(card: id), store: pinned") && glue.contains("since: since, comment: text), store: pinned"))
        #expect(glue.contains("if store == pinned { forgetSendBacks(id, board: \"\\(pinned)\", builder: currentBuilder(id)); forgetAnswer(id) }"))
        #expect(!glue.contains("CherryWriter().comment(card:") && !glue.contains("toList: done)"))
        #expect(!(try sourceLines("Sources/CherryStore/MCP.swift").joined().lowercased().contains("deliver")))
    }

    @Test("AC6 the action's text is in English and pt-BR (Decisions and MarkDelivered tables); the comment stays English") func localized() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/MarkDelivered.xcstrings"))
        #expect(catalogProblems(data).isEmpty)
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        #expect(strings["probe"] != nil)
        let decisions = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Decisions.xcstrings"))) as? [String: Any])?["strings"] as? [String: Any])
        let portuguese = (((decisions["Mark as delivered"] as? [String: Any])?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(portuguese?["value"] as? String == "Marcar como entregue")
        let core = try sourceLines("Sources/CherryCore/MarkDelivered.swift")
        let keys = sourceLiterals(core).filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        #expect(keys.count >= 4)
        for key in keys { #expect(strings[key] != nil, "\(key) is not in MarkDelivered.xcstrings") }
        #expect(untranslatedSentences(in: core, allow: "MarkDelivered") == [])
        for file in ["Sources/CherryFlow/AppModel+Delivered16.swift", "Sources/CherryFlow/DecisionsView.swift"] {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
        }
        #expect(untranslatedSentences(in: try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift"), allow: "MarkDelivered") == [])
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/MarkDelivered.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
