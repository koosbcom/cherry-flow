import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The iPad's Decisions screen and New idea sheet (CF-212). CherryAgent's GET remote/snapshot (CF-210) gives the columns with
// their running and stuck flags and the decisions waiting for the user; an answer is the user's comment, checked and delayed
// exactly as on the Mac (`answerProblem`, `Outbox`), and posted as `CherryWriter().comment`.

/// GET remote/snapshot as CherryAgent serves it. Example: Tests/CherryStoreTests/Fixtures/remote-snapshot.json.
public struct RemoteSnapshot: Decodable, Equatable, Sendable {
    public struct Card: Decodable, Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var project: String
        public var topic: String?
        /// An agent is working on it now.
        public var running: Bool
        /// Why it is stuck, in the Mac's words, or nil.
        public var stuck: String?
    }

    public struct Column: Decodable, Equatable, Sendable {
        public var kind: ListKind
        public var cards: [Card]

        enum CodingKeys: String, CodingKey { case kind, cards }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let name = try c.decode(String.self, forKey: .kind)
            guard let kind = ListKind(listName: name) else {
                throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown column \(name)")
            }
            self.kind = kind
            cards = try c.decode([Card].self, forKey: .cards)
        }
    }

    public struct Option: Decodable, Equatable, Sendable {
        public enum Action: String, Decodable, Sendable { case reply, openPR, openCard, other }
        public var action: Action
        public var label: String
        public var detail: String
        public var recommended: Bool
        /// The answer a reply sends.
        public var text: String?
        public var url: URL?

        enum CodingKeys: String, CodingKey { case action, label, detail, recommended, text, url }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // An option a newer Mac adds is kept as one the iPad cannot act on, rather than losing the whole snapshot.
            action = Action(rawValue: try c.decode(String.self, forKey: .action)) ?? .other
            label = try c.decode(String.self, forKey: .label)
            detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
            recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
            text = try c.decodeIfPresent(String.self, forKey: .text)
            url = try c.decodeIfPresent(String.self, forKey: .url).flatMap(URL.init(string:))
        }
    }

    public struct Decision: Decodable, Equatable, Sendable, Identifiable {
        /// The card's id, which is also what an answer is posted to.
        public var card: String
        public var title: String
        public var project: String
        public var question: String
        public var options: [Option]
        /// The open question as the dispatcher has it, or nil when nobody would read an answer now.
        public var answerWindow: AnswerWindow?

        public var id: String { card }
        /// The options that send an answer. With none, the screen asks for typed text.
        public var replies: [Option] { options.filter { $0.action == .reply && $0.text != nil } }

        /// Why this text must not be sent: the Mac's `answerProblem`, or nil.
        public func answerProblem(_ text: String) -> String? {
            guard let answerWindow else { return RemoteSnapshot.notWaiting }
            return CherryCore.answerProblem(text, answerWindow)
        }

        /// The question as the outbox records it, so the Mac and the iPad keep the same kind of pending answer.
        var ask: TrelloComment { TrelloComment(at: answerWindow?.askAt ?? .distantPast, text: question) }
    }

    public var columns: [Column]
    public var decisions: [Decision]
    /// "ok", or "unreadable" when the Mac could not read the dispatcher's state (then there are no decisions).
    public var dispatcher: String

    public var dispatcherReadable: Bool { dispatcher == "ok" }

    public func card(_ id: String) -> Card? { columns.lazy.flatMap(\.cards).first { $0.id == id } }

    static let notWaiting = "The dispatcher is not waiting for an answer right now."

    /// Throws when the reply is not a snapshot. Times carry milliseconds, like the dispatcher's own.
    public init(data: Data) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { d in
            let c = try d.singleValueContainer()
            let s = try c.decode(String.self)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: s) { return date }
            iso.formatOptions = [.withInternetDateTime]
            if let date = iso.date(from: s) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not a date: \(s)")
        }
        self = try decoder.decode(RemoteSnapshot.self, from: data)
    }

    // MARK: Requests

    private static let readHeaders = ["Accept": "application/json", "X-Cherry-Client": cherryFlowStoreMarker]

    /// Read together with the board each time the app comes to the front.
    public static let request = AgentRequest(method: "GET", target: "/remote/snapshot", headers: readHeaders, body: Data())

    /// The Mac's answer request, unchanged: `CherryWriter().comment` with the text as it was given.
    public static func answerRequest(card: String, text: String) -> AgentRequest? {
        agentRoute(CherryWriter().comment(card: card, text: text))
    }

    /// POST remote/feature-ideas {project?, title, idea}. The Mac turns it into a New feature draft.
    public static func ideaRequest(project: String?, title: String, idea: String) -> AgentRequest {
        var body = ["title": title, "idea": idea]
        if let project, !project.isEmpty { body["project"] = project }
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        return AgentRequest(method: "POST", target: "/remote/feature-ideas",
                            headers: readHeaders.merging(["Content-Type": "application/json"]) { $1 }, body: data)
    }

    /// Why the Mac would refuse this idea, in its own words, or nil.
    public static func ideaProblem(title: String, idea: String) -> String? {
        var inbox = FeatureIdeas()
        do { try inbox.add(project: nil, title: title, idea: idea, device: "ipad", at: Date()); return nil } catch let e as FeatureIdeaError { return e.message } catch { return nil }
    }

    /// What the iPad says after sending an idea.
    public static func ideaMessage(status: Int?, data: Data) -> String {
        switch status {
        case 200?: "Sent to your Mac. Open New feature there to go on."
        // Nothing came back in time, so the Mac may have kept it: sending again could make a second draft.
        case nil: "Your Mac did not confirm this idea. It may have arrived, so look in New feature on your Mac before you send it again."
        default: "Not sent. \(RemoteBoard.problem(status: status, data: data))"
        }
    }

    /// What the iPad says after an answer was posted.
    public static func answerMessage(status: Int?, data: Data) -> String {
        switch status {
        case 200?: "Answer sent. The dispatcher reads it within a minute."
        // Nothing came back in time, so it may be on the card all the same.
        case nil: "Your Mac did not confirm this answer. It may have arrived. Check the card's comments before answering again."
        default: "This answer was not sent. \(RemoteBoard.problem(status: status, data: data))"
        }
    }
}

/// The iPad's answers: the Mac's `Outbox` unchanged, in memory only, plus the questions already answered from here so they
/// leave the list.
public struct RemoteAnswers: Sendable {
    public private(set) var outbox = Outbox()
    /// Card → the question's askAt that an answer was posted to.
    private var sent: [String: Date] = [:]
    public init() {}

    /// Starts the 5 seconds, or says why not: the Mac's `answerProblem` first, then one answer per card.
    public mutating func add(_ text: String, typed: Bool, to d: RemoteSnapshot.Decision, now: Date) -> String? {
        if answered(d) { return "You already answered this. The dispatcher has not picked it up yet." }
        if let problem = d.answerProblem(text) { return problem }
        guard outbox.add(card: d.card, title: d.title, text: text, typed: typed, ask: d.ask, now: now) else { return "An answer to this card is already on its way." }
        return nil
    }

    public func pending(_ card: String) -> PendingAnswer? { outbox.items.first { $0.id == card } }

    /// An answer to this very question came back 200, so another would be a second answer, whether or not a refresh worked since.
    public func answered(_ d: RemoteSnapshot.Decision) -> Bool {
        guard let at = sent[d.card] else { return false }
        return d.answerWindow.map { $0.askAt == at } ?? true
    }

    /// Why a due answer must not be posted, judged on a snapshot read just before, or nil: the question must still be open and
    /// the same one it was written to, and the Mac's `answerProblem` must still take the text.
    public func problem(_ item: PendingAnswer, now snapshot: RemoteSnapshot) -> String? {
        guard let d = snapshot.decisions.first(where: { $0.card == item.id }) else { return "The question was answered or closed, so nobody would read this answer." }
        guard let window = d.answerWindow else { return RemoteSnapshot.notWaiting }
        if window.askAt != item.ask.at { return "The question on the card changed." }
        return answerProblem(item.text, window)
    }

    /// The answer taken back, or nil when it is already being sent.
    public mutating func undo(_ card: String) -> PendingAnswer? { outbox.undo(card) }

    /// The answer to post now, once.
    public mutating func begin(_ card: String, now: Date) -> PendingAnswer? { outbox.begin(card, now: now) }

    /// After the post: the answer leaves the outbox, and when it was sent its question leaves the list.
    public mutating func finished(_ card: String, sent ok: Bool, window: AnswerWindow?) {
        outbox.finish(card)
        if ok { sent[card] = window?.askAt ?? .distantPast }
    }

    /// Why a due answer must not be posted. The read made just before sending always decides; a cached snapshot from a newer
    /// read can add a refusal (it saw the question close), but never lift one the send-time read shows.
    public func sendProblem(_ item: PendingAnswer, fresh: RemoteSnapshot, freshIsNewest: Bool, cached: RemoteSnapshot?) -> String? {
        problem(item, now: fresh) ?? (freshIsNewest ? nil : cached.flatMap { problem(item, now: $0) })
    }

    /// Every answer not handed over yet, taken back: the app is leaving the front and may not run again for a while.
    public mutating func takeBackAll() -> [PendingAnswer] {
        outbox.items.filter { !$0.sending }.compactMap { outbox.undo($0.id) }
    }

    /// The decisions still waiting: one answered from here is gone until the dispatcher asks something new on that card.
    public func waiting(_ snapshot: RemoteSnapshot) -> [RemoteSnapshot.Decision] {
        snapshot.decisions.filter { d in
            guard let at = sent[d.card] else { return true }
            guard let window = d.answerWindow else { return false }
            return window.askAt != at
        }
    }

    /// Forgets answers to questions the snapshot no longer has.
    public mutating func seen(_ snapshot: RemoteSnapshot) {
        let open = Set(snapshot.decisions.map(\.card))
        sent = sent.filter { open.contains($0.key) }
    }
}

/// Snapshot reads in the order they were sent. A reply is shown only when no read sent after it was shown already, so a slow
/// older reply never brings back a question a newer one showed closed.
public struct SnapshotReads: Sendable {
    private var started = 0, shown = 0
    public init() {}
    /// Call when a read is sent; pass the number to `take` with its reply.
    public mutating func start() -> Int { started += 1; return started }
    /// Whether this reply is the newest seen, and so the one to show.
    public mutating func take(_ read: Int) -> Bool {
        guard read > shown else { return false }
        shown = read
        return true
    }
}
