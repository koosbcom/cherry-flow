import Foundation

// The Decisions screen's own rules (step 6, part D): who wrote a question, which decisions get a brief written ahead, the labels a
// brief explains, and when the app asks a helper for its one fix.

/// Who wrote the question on a card. Shown as the speaker of the agent's own words.
public enum Asker: String, CaseIterable, Sendable { case builder, verifier, decider, dispatcher }

/// The agent named at the start of the ask. Anything else, including what the dispatcher reports about an agent, is the dispatcher's.
/// A builder's question stays the builder's when a decider passed it on.
public func whoAsked(_ ask: String) -> Asker {
    var start = ask.trimmingCharacters(in: .whitespacesAndNewlines)[...]
    if let m = start.prefixMatch(of: /Stopped after \d+ blocks\.\s+/) { start = start[m.range.upperBound...] }
    if start.hasPrefix("Builder asks:") || start.hasPrefix("Builder is blocked") { return .builder }
    if start.hasPrefix("Verifier asks:") { return .verifier }
    if start.hasPrefix("Decider escalated:") || start.hasPrefix("the decider escalated") { return .decider }
    return .dispatcher
}

/// The decisions whose brief is written now: the one on screen and the next in the queue, never more.
/// When the current one is not in the queue, the screen shows the first.
public func toBrief(_ queue: [String], current: String?) -> [String] {
    let at = current.flatMap { queue.firstIndex(of: $0) } ?? 0
    return Array(queue.dropFirst(at).prefix(2))
}

/// The choices the screen shows, by their English keys: the recommendation, then the alternatives it offers.
/// The brief prompt names them this way and the brief is read back with them, whatever language the screen is in.
public func optionLabels(_ d: Decision) -> [String] { offeredOptions(d).map(\.key) }

/// The options the screen offers: the recommendation when it is offered, then the alternatives that are.
func offeredOptions(_ d: Decision) -> [DecisionOption] {
    let recommended = d.recommended.flatMap { d.offers($0) ? $0 : nil }
    return [recommended].compactMap { $0 } + d.alternatives.filter(d.offers)
}

/// The turn of a helper conversation that a ready-question button sent, and which ready question it was. The screen shows that
/// turn under the button's caption; any other turn, typed text included, shows as written.
public struct PresetTurn: Equatable, Sendable {
    public var turn: Int
    public var preset: Int
    public init(turn: Int, preset: Int) { self.turn = turn; self.preset = preset }

    /// The marker once a question becomes turn `turn`: the button's when a button sent it, none for typed text at that turn.
    public static func asking(_ current: PresetTurn?, turn: Int, preset: Int?) -> PresetTurn? {
        if let preset { return PresetTurn(turn: turn, preset: preset) }
        return current?.turn == turn ? nil : current
    }

    /// The marker once turn `turn` could not be sent and was taken back: it goes with its turn.
    public static func rolledBack(_ current: PresetTurn?, turn: Int) -> PresetTurn? {
        current?.turn == turn ? nil : current
    }

    /// The ready question whose caption turn `i` shows, or nil to show the turn as written.
    public static func shown(_ current: PresetTurn?, at i: Int) -> Int? {
        current?.turn == i ? current?.preset : nil
    }
}

/// A brief as the screen shows it: the choices it names, under their labels in the app's language.
public func displayed(_ brief: DecisionBrief, for d: Decision) -> DecisionBrief {
    let options = offeredOptions(d)
    func shown(_ key: String) -> String { options.first { sameChoice($0.key, key) }?.label ?? key }
    var b = brief
    b.options = b.options.map { var n = $0; n.label = shown(n.label); return n }
    b.blocks = b.blocks.map { block in
        guard case .compare(let compared) = block else { return block }
        return .compare(compared.map { var c = $0; c.name = shown(c.name); return c })
    }
    return b
}

/// Runs `body` with `coreText` giving English, for text an agent or the dispatcher reads.
func inEnglish<T>(_ body: () -> T) -> T { withCoreText({ key, _ in key }, body) }

/// One catalog key with plural forms in English and pt-BR, its numbers in the user's format. With no hook (tests, Linux) or
/// inside `inEnglish` the key comes back as is: then the English `one` form is used for 1, and numbers are formatted with
/// `en_US_POSIX` for prompts and tests.
func countText(_ key: String, one: String, table: String, count: Int, locale: Locale = .current, _ args: CVarArg...) -> String {
    let found = CoreText.current?(key, table) ?? key
    if found == key { return String(format: count == 1 ? one : key, locale: Locale(identifier: "en_US_POSIX"), arguments: args) }
    return String(format: found, locale: locale, arguments: args)
}

/// What the brief says this choice leads to, matched by its label whatever the case, spacing or trailing period. Nil when it says nothing.
public func leadsTo(_ label: String, in brief: DecisionBrief?) -> String? {
    guard let note = brief?.options.first(where: { sameChoice($0.label, label) }) else { return nil }
    let text = note.leadsTo.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
}

/// The problems to send in the thread's one fix request, once the run is over: the brief's while he has asked nothing, else the
/// last answer's. Nil when there is nothing to fix or a fix was asked already.
public func fixDue(_ talk: HelperTalk) -> (problems: [String], brief: Bool)? {
    guard !talk.working, !talk.briefing, talk.fixesAsked == 0 else { return nil }
    if let last = talk.turns.last { return last.problems.isEmpty || (last.answer == nil && last.blocks == nil) ? nil : (last.problems, false) }
    return talk.briefProblems.isEmpty ? nil : (talk.briefProblems, true)
}

/// Whether the thread has said what it was asked for: the brief while he has asked nothing, else the answer to his last question.
public func hasSaid(_ talk: HelperTalk) -> Bool {
    if let last = talk.turns.last { return last.answer != nil || last.blocks != nil }
    return talk.brief != nil || talk.briefText != nil
}


/// Whether to start a decision's brief: once per decision, only when nothing has started its thread. His question started first wins,
/// and a brief that failed is not tried again (he can still ask).
public func shouldBrief(canAsk: Bool, talk: HelperTalk?, hasThread: Bool, starting: Bool) -> Bool {
    canAsk && talk == nil && !hasThread && !starting
}

/// Whether he can ask now. A question waits while a brief is starting or being written, or an answer is on its way.
public func mayAsk(_ talk: HelperTalk?, briefStarting: Bool) -> Bool {
    !briefStarting && !(talk?.working ?? false) && !(talk?.briefing ?? false)
}

/// The fix to send now, or nil. `sentHere` is true once this run of the app sent one; the thread's own count covers a restart.
public func fixToSend(_ talk: HelperTalk, sentHere: Bool) -> (problems: [String], brief: Bool)? {
    sentHere ? nil : fixDue(talk)
}

/// Whether to read a thread again: after a restart (nothing read yet), or after reading it gave up. Never two readers at once.
public func shouldFollow(_ talk: HelperTalk?, hasThread: Bool, followed: Bool) -> Bool {
    hasThread && !followed && (talk == nil || talk?.problem != nil)
}

/// Who gets his own answer, for the answer box. A decider passes it on to the agents that wait.
public func answerTarget(_ asker: Asker) -> String {
    switch asker {
    case .decider: coreText("the agents", table: "Decisions")
    case .builder: coreText("the builder", table: "Decisions")
    case .verifier: coreText("the verifier", table: "Decisions")
    case .dispatcher: coreText("the dispatcher", table: "Decisions")
    }
}
