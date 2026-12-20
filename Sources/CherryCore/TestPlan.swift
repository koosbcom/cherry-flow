import Foundation

// Step 12, part A: reading the stage note, building the test plan, and his results (specs/step-12-test-panel-decisions.md).

// MARK: The stage note

/// The labels the reader knows. Any other `Word:` line is ignored.
private let noteLabels: Set<String> = ["link", "needs", "steps", "pinned", "evidence", "try", "expect", "proof", "rollback"]
private let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "tiff"]
/// Lines of a fenced block kept with one proof.
private let proofLineCap = 40

/// The line without the dispatcher's `Builder | ` prefix, trailing spaces dropped.
private func unprefixed(_ line: Substring) -> String {
    var s = String(line)
    while let r = s.range(of: #"^\s*Builder \|\s?"#, options: .regularExpression) { s.removeSubrange(r) }
    while s.last?.isWhitespace == true { s.removeLast() }
    return s
}

private func trimmed(_ s: some StringProtocol) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

private func unbulleted(_ s: String) -> String {
    let t = trimmed(s)
    return t.hasPrefix("- ") || t.hasPrefix("* ") ? trimmed(t.dropFirst(2)) : t
}

/// `Link: x`, `- **Link:** x`, `**needs**: x` as ("link", "x"). Labels are one or two words.
private func labelled(_ line: String) -> (key: String, value: String)? {
    guard let m = unbulleted(line).firstMatch(of: /^\*{0,2}([A-Za-z]+(?: [A-Za-z]+)?)\*{0,2}\s*:\s*\*{0,2}(.*)$/) else { return nil }
    return (String(m.1).lowercased(), trimmed(m.2))
}

/// Where a list of steps ends: a known label, another note, or the result line.
private func endsSteps(_ line: String) -> Bool {
    guard let key = labelled(line)?.key else { return false }
    return noteLabels.contains(key) || key == "card note" || key == "result"
}

private func numbered(_ line: String) -> Bool { unbulleted(line).firstMatch(of: /^\d+[.)]\s/) != nil }

/// `1. a 2. b` as ["a", "b"]: a later number counts only when it follows the one before.
private func splitSteps(_ line: String) -> [String] {
    let t = unbulleted(line)
    guard let m = t.firstMatch(of: /^(\d+)[.)]\s*/), var n = Int(m.1) else { return t.isEmpty ? [] : [t] }
    var rest = t[m.range.upperBound...], found: [String] = []
    while true {
        n += 1
        guard let next = try? Regex(#"\s\#(n)[.)]\s"#), let r = rest.firstMatch(of: next) else { found.append(trimmed(rest)); break }
        found.append(trimmed(rest[..<r.range.lowerBound])); rest = rest[r.range.upperBound...]
    }
    return found.filter { !$0.isEmpty }
}

/// "S1: text", "s1 - text", "(S1) text" as ("S1", "text").
private func scenarioValue(_ value: String) -> (id: String, text: String)? {
    guard let m = value.firstMatch(of: /^\(?[Ss](\d+)\)?(?:\s*[:\-–—.]\s*|\s+|$)(.*)$/), let n = Int(m.1) else { return nil }
    return ("S\(n)", trimmed(m.2))
}

private func proofItem(_ text: String) -> ProofItem {
    guard let m = text.firstMatch(of: /^(?i:screenshot)\s+(.+)$/) else { return .text(text) }
    let path = trimmed(m.1).trimmingCharacters(in: CharacterSet(charactersIn: "`\"'<>"))
    let ext = (path as NSString).pathExtension.lowercased()
    return path.hasPrefix("/") && imageExtensions.contains(ext) ? .screenshot(path: path) : .text(text)
}

/// The repo part of a pin, to let a later note's pin replace an earlier one.
private func pinRepo(_ pin: String) -> String { String(pin.split(separator: "@").first ?? "").lowercased() }

/// Reads a stage agent's note (the `CARD NOTE:` lines, possibly with a `Builder | ` prefix and other text around them).
public func parseStageNote(_ text: String) -> StageNote {
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(unprefixed)
    var note = StageNote()
    var i = 0
    func scenario(_ id: String, _ edit: (inout ScenarioNote) -> Void) { var s = note.scenarios[id] ?? ScenarioNote(); edit(&s); note.scenarios[id] = s }
    while i < lines.count {
        let line = lines[i]; i += 1
        guard let (key, value) = labelled(line), noteLabels.contains(key) else { continue }
        switch key {
        case "link":
            let link = value.trimmingCharacters(in: CharacterSet(charactersIn: "`<>"))
            if !link.isEmpty { note.link = link }
        case "needs":
            let none = ["none", "none.", "n/a", "-", "nothing", "nothing."].contains(value.lowercased())
            if !value.isEmpty, !none, !note.needs.contains(where: { $0.lowercased() == value.lowercased() }) { note.needs.append(value) }
        case "steps":
            var found = splitSteps(value)
            while i < lines.count {
                if trimmed(lines[i]).isEmpty {
                    // A blank line goes on only to another numbered step.
                    var j = i
                    while j < lines.count, trimmed(lines[j]).isEmpty { j += 1 }
                    guard j < lines.count, numbered(lines[j]), !endsSteps(lines[j]) else { break }
                    i = j; continue
                }
                if endsSteps(lines[i]) { break }
                found += splitSteps(lines[i]); i += 1
            }
            if !found.isEmpty { note.steps = found }
        case "pinned":
            for pin in pinsIn("Pinned: " + value) {
                if let k = note.pins.firstIndex(where: { pinRepo($0) == pinRepo(pin) }) { note.pins[k] = pin } else { note.pins.append(pin) }
            }
        case "rollback":
            if !value.isEmpty { note.rollback = value }
        default:
            guard let (id, text) = scenarioValue(value) else { continue }
            switch key {
            case "evidence": if !text.isEmpty { scenario(id) { $0.evidence = text } }
            case "try": if !text.isEmpty { scenario(id) { $0.tryText = text } }
            case "expect": if !text.isEmpty { scenario(id) { $0.expect = text } }
            default: // proof
                var items = text.isEmpty ? [] : [proofItem(text)]
                if i < lines.count, trimmed(lines[i]).hasPrefix("```") {
                    var body: [String] = []
                    i += 1
                    while i < lines.count, !trimmed(lines[i]).hasPrefix("```") {
                        if body.count < proofLineCap { body.append(lines[i]) }
                        i += 1
                    }
                    i += 1 // the closing fence
                    if !body.isEmpty {
                        let block = body.joined(separator: "\n")
                        if case .text(let first)? = items.last { items[items.count - 1] = .text(first + "\n" + block) } else { items.append(.text(block)) }
                    }
                }
                scenario(id) { s in for p in items where !s.proof.contains(p) { s.proof.append(p) } }
            }
        }
    }
    return note
}

// MARK: The plan

/// "locally", "on staging", "in production".
private func placeWords(_ s: Stage) -> String {
    switch s.kind {
    case .local: "locally"
    case .dev: "on \(s.environment ?? "dev")"
    case .prod: "in \(s.environment ?? "production")"
    }
}
private func stageName(_ s: Stage) -> String {
    switch s.kind {
    case .local: "local"
    case .dev: s.environment ?? "dev"
    case .prod: s.environment ?? "production"
    }
}
/// Without stages: "in production" or "on <test environment>".
private func placeWords(_ d: Deliverable) -> String { if case .test(let env) = d.runsIn { "on \(env)" } else { "in production" } }

/// The plan for the deliverable now. `note` is the note of the stage waiting for him (nil when none waits).
public func testPlan(_ d: Deliverable, note: StageNote?, settings: ProjectSettings? = nil) -> TestPlan {
    let testing = d.awaiting != nil || (d.stages.isEmpty && d.status == .ready)
    let stage = d.awaiting ?? d.stages.first { !d.passed($0) }
    let phase: TestPlan.Phase = testing ? .testing
        : d.acceptedAt != nil ? .preview(place: "")
        : .preview(place: stage.map(placeWords) ?? (d.stages.isEmpty ? placeWords(d) : ""))
    let wording = d.wording.flatMap { $0.key == wordingKey(d, note: note) ? $0 : nil }
    var needs: [String] = []
    for n in (note?.needs ?? []) + (wording?.needs ?? []) {
        let n = trimmed(n)
        if !n.isEmpty, !needs.contains(where: { $0.lowercased() == n.lowercased() }) { needs.append(n) }
    }
    let noteSteps = note?.steps ?? []
    let steps = noteSteps.isEmpty ? d.steps.split(whereSeparator: \.isNewline).flatMap { splitSteps(String($0)) } : noteSteps
    let suggested = d.suggested.contains("scenarios")
    let items = d.scenarios.map { s in
        let n = scenarioValue(s.id).flatMap { note?.scenarios[$0.id] } ?? note?.scenarios[s.id]
        return TestPlan.Item(id: s.id, text: s.text, tryText: n?.tryText, expect: n?.expect, lookFor: wording?.lookFor[s.id],
                             proof: n?.proof ?? [], evidence: n?.evidence, suggested: suggested)
    }
    let link = note?.link ?? (trimmed(d.link).isEmpty ? nil : trimmed(d.link))
    let defaultName: Bool = if let stage { stage.usesDefaultEnvironment(settings: settings) } else if d.stages.isEmpty { d.runsIn == nil || d.runsIn == .production } else { false }
    return TestPlan(phase: phase, stage: stage?.kind, stageName: stage.map(stageName) ?? (d.stages.isEmpty ? d.place : ""), defaultStageName: defaultName, round: stage?.round ?? 1,
                    link: link, needs: needs, steps: steps, items: items, pins: (note?.pins ?? []).sorted(), worded: wording != nil)
}

// MARK: His results

/// The run's check for each plan item, in plan order; a missing one is Not tested.
private func aligned(_ checks: [ScenarioCheck], _ plan: TestPlan) -> [ScenarioCheck] {
    plan.items.map { item in checks.first { $0.scenario == item.id } ?? ScenarioCheck(scenario: item.id) }
}
/// The run counts for this plan only when it is for the same stage and round.
private func belongs(_ run: TestRun, _ plan: TestPlan) -> Bool { run.stage == plan.stage && run.round == plan.round }

/// What his results add up to against this plan. No run: every scenario is Not tested.
public func testOutcome(_ run: TestRun?, plan: TestPlan) -> TestOutcome {
    let checks = aligned(run.flatMap { belongs($0, plan) ? $0.checks : nil } ?? [], plan)
    func ids(_ r: ScenarioResult) -> [String] { checks.filter { $0.result == r }.map(\.scenario) }
    if !ids(.doesntWork).isEmpty { return .someDontWork(ids(.doesntWork)) }
    if !ids(.notTested).isEmpty { return .untested(ids(.notTested)) }
    if !ids(.couldntTry).isEmpty { return .someCouldntTry(ids(.couldntTry)) }
    return .allWork
}

/// `cherry-flow@abc1234, deals@9f8e7d6` from full pins.
public func shortPins(_ pins: [String]) -> String {
    pins.map { p in
        guard let m = p.firstMatch(of: /^[^\/@\s]+\/([^\/@\s]+)@([0-9a-fA-F]{7,40})$/) else { return p }
        return "\(m.1)@\(m.2.prefix(7))"
    }.joined(separator: ", ")
}

/// One line, at most 80 characters.
private func cut(_ text: String) -> String {
    let one = trimmed(text.split(whereSeparator: \.isNewline).map(trimmed).joined(separator: " "))
    return one.count > 80 ? trimmed(one.prefix(79)) + "…" : one
}

/// Localized stage label for generated defaults ("local", "production"), preserving configured environment names.
private func coreStageLabel(_ stage: StageKind, _ name: String, isDefault: Bool) -> String {
    switch stage {
    case .local: coreText("local", table: "Deliverables")
    case .prod: name.isEmpty || (isDefault && name == "production") ? coreText("production", table: "Deliverables") : name
    case .dev: name.isEmpty ? "dev" : name
    }
}

/// For the stage card's reject answer and the fix-card helper: every scenario that doesn't work, with stage, pins, steps,
/// what was expected, what he saw and his screenshots' paths.
public func failureReport(_ d: Deliverable, run: TestRun, plan: TestPlan) -> String {
    let checks = aligned(run.checks, plan)
    let failing = zip(plan.items, checks).filter { $0.1.result == .doesntWork }
    let place: String = if let stage = plan.stage {
        coreText("on %@ (round %lld)", table: "Deliverables", coreStageLabel(stage, plan.stageName, isDefault: plan.defaultStageName), Int64(plan.round))
    } else if case .test(let env) = d.runsIn {
        coreText("on %@", table: "Deliverables", env)
    } else {
        coreText("in production", table: "Deliverables")
    }
    let pins = run.pins.isEmpty ? plan.pins : run.pins
    let header = pins.isEmpty
        ? coreText("%lld of %lld scenarios don't work %@.", table: "Deliverables", Int64(failing.count), Int64(plan.items.count), place)
        : coreText("%lld of %lld scenarios don't work %@, testing %@.", table: "Deliverables", Int64(failing.count), Int64(plan.items.count), place, shortPins(pins))
    var parts = [header]
    for (item, check) in failing {
        var lines = ["\(item.id): \(item.text)"]
        if !plan.steps.isEmpty {
            let joined = plan.steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: " ")
            lines.append(coreText("Steps given: %@", table: "Deliverables", joined))
        }
        if let t = item.tryText { lines.append(coreText("Try: %@", table: "Deliverables", t)) }
        if let e = item.expect ?? item.lookFor { lines.append(coreText("Expected: %@", table: "Deliverables", e)) }
        let saw = check.saw.isEmpty ? coreText("(nothing written)", table: "Deliverables") : check.saw
        lines.append(coreText("Sergio saw: %@", table: "Deliverables", saw))
        if !check.screenshots.isEmpty { lines.append(coreText("Screenshots: %@", table: "Deliverables", check.screenshots.joined(separator: ", "))) }
        parts.append(lines.joined(separator: "\n"))
    }
    let works = checks.filter { $0.result == .works }.map(\.scenario)
    let notTried = checks.compactMap { c -> String? in
        switch c.result {
        case .notTested: c.scenario
        case .couldntTry:
            c.saw.isEmpty
                ? coreText("%@ (couldn't try)", table: "Deliverables", c.scenario)
                : coreText("%@ (couldn't try: %@)", table: "Deliverables", c.scenario, cut(c.saw))
        default: nil
        }
    }
    func list(_ l: [String]) -> String { l.isEmpty ? coreText("none", table: "Deliverables") : l.joined(separator: ", ") }
    parts.append(coreText("Works: %@. Not tried: %@.", table: "Deliverables", list(works), list(notTried)))
    return parts.joined(separator: "\n\n")
}

/// One line for the vault's stage event: "S1 works, S2 couldn't try (iPad not here). Approved without S2: …".
public func resultsLine(_ run: TestRun, plan: TestPlan) -> String {
    let checks = aligned(run.checks, plan)
    guard !checks.isEmpty else { return "" }
    let clauses = checks.map { c in
        switch c.result {
        case .works: coreText("%@ works", table: "Deliverables", c.scenario)
        case .doesntWork:
            c.saw.isEmpty
                ? coreText("%@ doesn't work", table: "Deliverables", c.scenario)
                : coreText("%@ doesn't work (%@)", table: "Deliverables", c.scenario, cut(c.saw))
        case .couldntTry:
            c.saw.isEmpty
                ? coreText("%@ couldn't try", table: "Deliverables", c.scenario)
                : coreText("%@ couldn't try (%@)", table: "Deliverables", c.scenario, cut(c.saw))
        case .notTested: coreText("%@ not tested", table: "Deliverables", c.scenario)
        }
    }
    var line = clauses.joined(separator: ", ") + "."
    if let why = run.approvedWithout.map(trimmed), !why.isEmpty {
        let without = checks.filter { $0.result == .couldntTry }.map(\.scenario).joined(separator: ", ")
        let ended = why + (why.last.map { ".!?".contains($0) } == true ? "" : ".")
        line += " " + coreText("Approved without %@: %@", table: "Deliverables", without, ended)
    }
    return line
}

/// Displays a stored `resetBecause` explanation in the app's language, including for saved runs, preserving commit IDs.
public func shownResetBecause(_ text: String) -> String {
    if let m = text.wholeMatch(of: /^The agent posted its commits \((.+)\) after you started\. Your earlier results were for an earlier note\.$/) {
        return coreText("The agent posted its commits (%@) after you started. Your earlier results were for an earlier note.", table: "Deliverables", String(m.1))
    }
    if let m = text.wholeMatch(of: /^The agent posted new commits \((.+) → (.+)\)\. Your earlier results were for the old ones\.$/) {
        return coreText("The agent posted new commits (%@ → %@). Your earlier results were for the old ones.", table: "Deliverables", String(m.1), String(m.2))
    }
    return text
}

extension DeliverableBook {
    /// The run for the plan's stage and round: the stored one, or a new one tied to the plan's pins.
    private static func run(_ d: Deliverable, _ plan: TestPlan) -> TestRun {
        var run = d.testRun.flatMap { belongs($0, plan) ? $0 : nil } ?? TestRun(stage: plan.stage, round: plan.round, pins: plan.pins)
        run.checks = aligned(run.checks, plan)
        return run
    }

    /// Records one result. Starts the run for the plan's stage, round and pins if there is none, or if it was for another
    /// stage or round. Ignored when the plan is not testing or the scenario is not in it.
    public mutating func record(_ id: String, scenario: String, result: ScenarioResult, saw: String, plan: TestPlan, now: Date) {
        guard plan.phase == .testing, plan.items.contains(where: { $0.id == scenario }) else { return }
        change(id) { d in
            var run = Self.run(d, plan)
            guard let i = run.checks.firstIndex(where: { $0.scenario == scenario }) else { return }
            let keeps = result == .doesntWork || result == .couldntTry
            run.checks[i].result = result
            run.checks[i].saw = keeps ? trimmed(saw) : ""
            if !keeps { run.checks[i].screenshots = [] }
            run.checks[i].at = result == .notTested ? nil : now
            run.approvedWithout = nil; run.resetBecause = nil
            d.testRun = run
        }
    }

    /// Adds or removes one screenshot path on a scenario's check (the file itself is the app's business).
    public mutating func setScreenshots(_ id: String, scenario: String, paths: [String], plan: TestPlan) {
        guard plan.phase == .testing, plan.items.contains(where: { $0.id == scenario }) else { return }
        change(id) { d in
            var run = Self.run(d, plan)
            guard let i = run.checks.firstIndex(where: { $0.scenario == scenario }) else { return }
            var kept: [String] = []
            for p in paths where !kept.contains(p) { kept.append(p) }
            run.checks[i].screenshots = kept
            d.testRun = run
        }
    }

    /// Decision 6: when the plan's pins differ from the run's, every result goes back to Not tested and `resetBecause` says
    /// why. True when it reset.
    @discardableResult public mutating func syncTestRun(_ id: String, plan: TestPlan) -> Bool {
        guard plan.phase == .testing else { return false }
        var reset = false
        change(id) { d in
            guard var run = d.testRun, belongs(run, plan) else { return }
            run.checks = aligned(run.checks, plan)
            let old = run.pins.sorted(), new = plan.pins.sorted()
            if !new.isEmpty, old != new {
                let had = run.checks.contains { $0.result != .notTested || !$0.screenshots.isEmpty }
                if had {
                    run.checks = plan.items.map { ScenarioCheck(scenario: $0.id) }
                    run.approvedWithout = nil
                    run.resetBecause = old.isEmpty
                        ? "The agent posted its commits (\(shortPins(new))) after you started. Your earlier results were for an earlier note."
                        : "The agent posted new commits (\(shortPins(old)) → \(shortPins(new))). Your earlier results were for the old ones."
                    reset = true
                }
                run.pins = new
            }
            d.testRun = run
        }
        return reset
    }

    /// Decision 4: "Approve without S2": stores the reason. Refused (false) unless the outcome is `someCouldntTry` and the reason is not empty.
    @discardableResult public mutating func approveWithout(_ id: String, reason: String, plan: TestPlan) -> Bool {
        let why = trimmed(reason)
        guard !why.isEmpty else { return false }
        var saved = false
        change(id) { d in
            guard case .someCouldntTry = testOutcome(d.testRun, plan: plan) else { return }
            d.testRun?.approvedWithout = why; saved = true
        }
        return saved
    }

    /// After a send back without stages: the run is over, and the complaint keeps what failed.
    public mutating func endTestRun(_ id: String) { change(id) { $0.testRun = nil } }

    /// Decision 7: he keeps (and maybe edited) the suggested scenarios.
    public mutating func keepScenarios(_ id: String, _ scenarios: [AcceptanceScenario]) {
        change(id) { d in d.scenarios = scenarios; d.suggested.remove("scenarios") }
    }

    /// Decision 7: a helper's scenarios for a deliverable that has none, marked suggested. Ignored when it has some.
    public mutating func suggestScenarios(_ id: String, _ scenarios: [AcceptanceScenario]) {
        change(id) { d in
            guard d.scenarios.isEmpty, !scenarios.isEmpty else { return }
            d.scenarios = scenarios; d.suggested.insert("scenarios")
        }
    }

    /// Stores Haiku's wording.
    public mutating func setWording(_ id: String, _ wording: TestWording) { change(id) { $0.wording = wording } }
}

// MARK: Commands in a step (step 12b)

/// A step split into what he reads and the commands he copies.
public struct StepParts: Equatable, Sendable {
    /// The step's words, with each command replaced by "the command below" and other backticks dropped.
    public var words: String
    /// The commands, whole and in order.
    public var commands: [String]
    public init(words: String, commands: [String]) { self.words = words; self.commands = commands }
}

/// Words that start a shell command, beside paths (`/…`, `./…`, `~/…`).
private let commandWords: Set<String> = [
    "open", "cd", "bash", "sh", "zsh", "swift", "swiftc", "xcodebuild", "xcrun", "git", "gh", "npm", "npx", "pnpm", "yarn", "bun", "node",
    "python", "python3", "pip", "pip3", "make", "brew", "tailscale", "defaults", "killall", "pkill", "curl", "ssh", "scp", "docker",
    "terraform", "aws", "export", "env", "sudo", "cat", "ls", "tail", "grep", "osascript", "launchctl", "plutil", "kubectl",
]

/// Whether text in backticks is a command to copy, not a key, a name or a link.
public func isCommand(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespaces)
    guard t.count >= 4, !t.contains("://") else { return false }
    let first = String(t.prefix { !$0.isWhitespace })
    if first.hasPrefix("/") || first.hasPrefix("./") || first.hasPrefix("~/") { return first.count > 2 }
    return commandWords.contains(first) && t.contains(" ")
}

/// Verbs that, anywhere in the clause before a command, already say to run it, in English and Portuguese.
private let commandVerbs: Set<String> = [
    "execute", "executar", "executando", "rode", "rodar", "rodando", "digite", "digitar", "digitando", "cole", "colar", "colando",
    "use", "usar", "usando", "run", "running", "executing", "type", "typing", "paste", "pasting", "using",
]
/// Prepositions that take the command as a noun, only right before it ("Valide com `x`").
private let commandPrepositions: Set<String> = ["com", "via", "pelo", "pela", "with"]
/// Punctuation that ends the words before a command, so the command needs its own verb.
private let stepPunctuation = [":", ",", ";", ".", "—", "–", "-", "(", "["]

/// Common English phrases agents occasionally write in steps, longest first so fuller phrases win over prefixes.
private func stepPhraseTranslations() -> [(english: String, localized: String)] {
    [
        ("Open Cherry Flow, then Settings, and check the dispatcher folder and the board",
         coreText("Open Cherry Flow, then Settings, and check the dispatcher folder and the board", table: "Deliverables")),
        ("and wait until every slot is free", coreText("and wait until every slot is free", table: "Deliverables")),
        ("it must end with all steps passed", coreText("it must end with all steps passed", table: "Deliverables")),
        ("wait until every slot is free", coreText("wait until every slot is free", table: "Deliverables")),
        ("it must print Ready to apply", coreText("it must print Ready to apply", table: "Deliverables")),
        ("Reopen Cherry Flow", coreText("Reopen Cherry Flow", table: "Deliverables")),
        ("If something fails", coreText("If something fails", table: "Deliverables")),
        ("Close Cherry Flow", coreText("Close Cherry Flow", table: "Deliverables")),
        ("Open Cherry Flow", coreText("Open Cherry Flow", table: "Deliverables")),
        ("Quit Cherry Flow", coreText("Quit Cherry Flow", table: "Deliverables")),
        ("it must end with", coreText("it must end with", table: "Deliverables")),
        ("it must print ON", coreText("it must print ON", table: "Deliverables")),
        ("and wait until", coreText("and wait until", table: "Deliverables")),
        ("it must return", coreText("it must return", table: "Deliverables")),
        ("it must print", coreText("it must print", table: "Deliverables")),
        ("it must show", coreText("it must show", table: "Deliverables")),
        ("wait until", coreText("wait until", table: "Deliverables")),
    ]
}

private func isStepWordChar(_ ch: Character) -> Bool { ch.isLetter || ch.isNumber }

private func matchFirstCase(_ replacement: String, to matched: Substring) -> String {
    guard let firstMatched = matched.first, let firstReplacement = replacement.first else { return replacement }
    let head = firstMatched.isUppercase ? String(firstReplacement).uppercased()
        : firstMatched.isLowercase ? String(firstReplacement).lowercased()
        : String(firstReplacement)
    return head + replacement.dropFirst()
}

/// Replaces whole-phrase case-insensitive matches of `phrase`, keeping the matched text's leading case.
private func replaceStepPhrase(_ phrase: String, with replacement: String, in text: String) -> String {
    guard !phrase.isEmpty, !text.isEmpty else { return text }
    var out = ""
    var cursor = text.startIndex
    while cursor < text.endIndex,
          let match = text.range(of: phrase, options: .caseInsensitive, range: cursor..<text.endIndex) {
        let beforeOK = match.lowerBound == text.startIndex || !isStepWordChar(text[text.index(before: match.lowerBound)])
        let afterOK = match.upperBound == text.endIndex || !isStepWordChar(text[match.upperBound])
        if beforeOK && afterOK {
            out += text[cursor..<match.lowerBound]
            out += matchFirstCase(replacement, to: text[match])
            cursor = match.upperBound
        } else {
            out += text[cursor...match.lowerBound]
            cursor = text.index(after: match.lowerBound)
        }
    }
    out += text[cursor...]
    return out
}

/// Replaces `needle` with `replacement` only outside single- and double-quoted segments, so quoted paths stay literal.
private func replaceOutsideQuotes(_ needle: String, with replacement: String, in text: String) -> String {
    guard !needle.isEmpty, needle != replacement else { return text }
    var out = ""
    var quote: Character?
    var i = text.startIndex
    while i < text.endIndex {
        let ch = text[i]
        if let q = quote {
            if ch == "\\", let next = text.index(i, offsetBy: 1, limitedBy: text.endIndex), next < text.endIndex {
                out.append(ch)
                out.append(text[next])
                i = text.index(after: next)
                continue
            }
            out.append(ch)
            if ch == q { quote = nil }
            i = text.index(after: i)
            continue
        }
        if ch == "\"" || ch == "'" {
            quote = ch
            out.append(ch)
            i = text.index(after: i)
            continue
        }
        if text[i...].hasPrefix(needle) {
            out += replacement
            i = text.index(i, offsetBy: needle.count)
        } else {
            out.append(ch)
            i = text.index(after: i)
        }
    }
    return out
}

/// Replaces parameterized English step clauses when a non-English translation is active.
private func localizeStepPatterns(_ text: String) -> String {
    var out = text
    out = out.replacing(/\bWhen the next Ready card is dispatched, open its builder thread and look for the quoted (.+?) paths\b/.ignoresCase()) { m in
        let rawItems = String(m.1)
        let sep = coreText(" and ", table: "Deliverables")
        let items = replaceOutsideQuotes(" and ", with: sep, in: rawItems)
        let localized = coreText("When the next Ready card is dispatched, open its builder thread and look for the quoted %@ paths", table: "Deliverables", items)
        let english = "When the next Ready card is dispatched, open its builder thread and look for the quoted \(rawItems) paths"
        return localized == english ? String(m.0) : matchFirstCase(localized, to: m.0)
    }
    out = out.replacing(/\bIf something fails within (\d+) days\b/.ignoresCase()) { m in
        let days = String(m.1)
        let localized = coreText("If something fails within %@ days", table: "Deliverables", days)
        return localized == "If something fails within \(days) days" ? String(m.0) : matchFirstCase(localized, to: m.0)
    }
    out = out.replacing(/\bAfter (\d{4}-\d{2}-\d{2}), delete the ([^,]+?) item from the Keychain, then\b/.ignoresCase()) { m in
        let date = String(m.1), item = String(m.2)
        let localized = coreText("After %@, delete the %@ item from the Keychain, then", table: "Deliverables", date, item)
        return localized == "After \(date), delete the \(item) item from the Keychain, then" ? String(m.0) : matchFirstCase(localized, to: m.0)
    }
    return out
}

/// Translates English step clauses and fixed phrases in step prose. In English every translation equals its key, so the text stays unchanged.
private func localizeStepProse(_ text: String) -> String {
    var out = localizeStepPatterns(text)
    for (english, localized) in stepPhraseTranslations() where localized != english {
        out = replaceStepPhrase(english, with: localized, in: out)
    }
    return out
}

private func matchBacktickedExpectedOutput(
    prose: String,
    literal: String,
    table: [(prefix: String, output: String, localized: String)]
) -> (prefixStart: String.Index, replacement: String)? {
    let trimmedOutput = literal.trimmingCharacters(in: .whitespaces)
    let proseEnd = prose.lastIndex { !$0.isWhitespace }.map { prose.index(after: $0) } ?? prose.startIndex
    guard proseEnd < prose.endIndex else { return nil }
    let proseBody = prose[..<proseEnd]
    for entry in table {
        let english = "\(entry.prefix) \(entry.output)"
        guard entry.localized != english,
              trimmedOutput.caseInsensitiveCompare(entry.output) == .orderedSame,
              proseBody.count >= entry.prefix.count else { continue }
        let start = proseBody.index(proseBody.endIndex, offsetBy: -entry.prefix.count)
        let candidate = proseBody[start..<proseBody.endIndex]
        let beforeOK = start == proseBody.startIndex || !isStepWordChar(proseBody[proseBody.index(before: start)])
        if beforeOK && candidate.caseInsensitiveCompare(entry.prefix) == .orderedSame {
            return (start, matchFirstCase(entry.localized, to: candidate))
        }
    }
    return nil
}

/// Localizes only prose pieces (even indices) while keeping backticked pieces (odd indices) verbatim,
/// except for the known `it must end with/print \`<expected>\`` pairs where the expected output is described in PT-BR.
private func localizeStepPieces(_ pieces: [String], in range: Range<Int>) -> String {
    let expectedOutputs: [(prefix: String, output: String, localized: String)] = [
        ("it must end with", "all steps passed", coreText("it must end with all steps passed", table: "Deliverables")),
        ("it must print", "Ready to apply", coreText("it must print Ready to apply", table: "Deliverables")),
        ("it must print", "ON", coreText("it must print ON", table: "Deliverables")),
    ]
    var out = ""
    var i = range.lowerBound
    while i < range.upperBound {
        if i % 2 == 0 {
            let prose = pieces[i]
            if i + 1 < range.upperBound,
               let match = matchBacktickedExpectedOutput(prose: prose, literal: pieces[i + 1], table: expectedOutputs) {
                out += localizeStepProse(String(prose[..<match.prefixStart])) + match.replacement
                i += 2
                continue
            }
            out += localizeStepProse(prose)
        } else {
            // Backticked content (including commands `isCommand` did not extract) is always preserved verbatim.
            out += pieces[i]
        }
        i += 1
    }
    return out
}

/// Splits a step on its backticks. An unclosed backtick leaves the step as it is. The words keep what comes before the first
/// command and after the last, with "run the command below" where they were.
public func stepParts(_ step: String) -> StepParts {
    let pieces = step.split(separator: "`", omittingEmptySubsequences: false).map(String.init)
    guard pieces.count % 2 == 1 else { return StepParts(words: step, commands: []) }
    guard pieces.count > 1 else { return StepParts(words: localizeStepProse(step), commands: []) }
    let found = pieces.indices.filter { $0 % 2 == 1 && isCommand(pieces[$0]) }
    guard let first = found.first, let last = found.last else { return StepParts(words: localizeStepPieces(pieces, in: pieces.indices), commands: []) }
    // "Execute (novamente) `x`" already has its verb, so the command reads as a noun; "No Terminal, `x` para…" needs one.
    // The verb counts when it sits in the clause that leads into the command, after the last punctuation.
    let before = pieces[..<first].joined().trimmingCharacters(in: .whitespaces)
    // After its last "e"/"and", the command starts its own action ("Abra o Terminal … e `x`"), so only the words after it count.
    let clause = before.split(omittingEmptySubsequences: false, whereSeparator: { stepPunctuation.contains(String($0)) }).last ?? ""
    var lead = clause.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased() }
    if let and = lead.lastIndex(where: { $0 == "e" || $0 == "and" }) { lead = Array(lead[(and + 1)...]) }
    let hasVerb = !stepPunctuation.contains(where: before.hasSuffix)
        && (lead.contains { commandVerbs.contains($0) } || lead.last.map { commandPrepositions.contains($0) } == true)
    let here = hasVerb
        ? (found.count == 1 ? coreText("the command below", table: "Deliverables") : coreText("the commands below", table: "Deliverables"))
        : (found.count == 1 ? coreText("run the command below", table: "Deliverables") : coreText("run the commands below", table: "Deliverables"))
    let words = (localizeStepPieces(pieces, in: 0..<first) + here + localizeStepPieces(pieces, in: (last + 1)..<pieces.count)).trimmingCharacters(in: .whitespaces)
    return StepParts(words: words == here || words == here + "." ? "" : words,
                     commands: found.map { pieces[$0].trimmingCharacters(in: .whitespaces) })
}

/// Every command of the plan's steps, in order. The first one starts the test.
public func startCommands(_ plan: TestPlan) -> [String] { plan.steps.flatMap { stepParts($0).commands } }
