import Foundation

// Step 12: the test panel (specs/step-12-test-panel-decisions.md). Shared shapes only. Logic lives in
// TestPlan.swift (reading the stage note, building the plan, his results) and TestHelper.swift (Haiku's wording).

/// His answer for one scenario.
public enum ScenarioResult: String, Codable, CaseIterable, Sendable {
    case notTested, works, doesntWork, couldntTry
}

/// One scenario as he tried it.
public struct ScenarioCheck: Codable, Equatable, Sendable {
    /// The scenario's id: S1, S2…
    public var scenario: String
    public var result: ScenarioResult
    /// Doesn't work: what he saw (required). Couldn't try: why (optional). Otherwise empty.
    public var saw: String
    /// Absolute paths of screenshots he added, under `Application Support/Cherry Flow/test-shots/<deliverable id>/`.
    public var screenshots: [String]
    public var at: Date?
    public init(scenario: String, result: ScenarioResult = .notTested, saw: String = "", screenshots: [String] = [], at: Date? = nil) {
        self.scenario = scenario; self.result = result; self.saw = saw; self.screenshots = screenshots; self.at = at
    }
}

/// His results for one stage round, tied to the pins he tested (decision 6).
public struct TestRun: Codable, Equatable, Sendable {
    /// Nil for a deliverable without stages (one rollout card).
    public var stage: StageKind?
    public var round: Int
    /// The stage note's `Pinned:` values when he recorded the first result, sorted. Empty without stages.
    public var pins: [String]
    /// One per scenario of the plan, in the plan's order.
    public var checks: [ScenarioCheck]
    /// "Approve without S2": the reason he typed. Nil until he chose it.
    public var approvedWithout: String?
    /// Set when new pins sent every result back to Not tested; shown once above the rows.
    public var resetBecause: String?
    public init(stage: StageKind?, round: Int = 1, pins: [String] = [], checks: [ScenarioCheck] = [], approvedWithout: String? = nil, resetBecause: String? = nil) {
        self.stage = stage; self.round = round; self.pins = pins; self.checks = checks; self.approvedWithout = approvedWithout; self.resetBecause = resetBecause
    }
}

/// What his results add up to. Worked out, never stored.
public enum TestOutcome: Equatable, Sendable {
    /// At least one scenario Doesn't work (ids in plan order). Send back is possible even with others untested.
    case someDontWork([String])
    /// None fails, some are Not tested (ids in plan order).
    case untested([String])
    /// The rest work; these Couldn't try. Approve needs "Approve without".
    case someCouldntTry([String])
    /// Every scenario works. Approve is on.
    case allWork
}

/// One piece of proof the stage agent gave for a scenario.
public enum ProofItem: Equatable, Sendable {
    /// A command and its output, a log line, an HTTP response: shown as text, monospaced.
    case text(String)
    /// `screenshot <absolute path>`: shown as an image when the app may read the path.
    case screenshot(path: String)
}

/// What the stage note says about one scenario.
public struct ScenarioNote: Equatable, Sendable {
    /// `Try: S1: …`
    public var tryText: String?
    /// `Expect: S1: …`
    public var expect: String?
    /// `Proof: S1: …` lines, in order.
    public var proof: [ProofItem]
    /// `Evidence: S1: …`, the older one-line summary.
    public var evidence: String?
    public init(tryText: String? = nil, expect: String? = nil, proof: [ProofItem] = [], evidence: String? = nil) {
        self.tryText = tryText; self.expect = expect; self.proof = proof; self.evidence = evidence
    }
}

/// The stage agent's `CARD NOTE:` as the app reads it. Old notes have only Link, Steps, Pinned and Evidence.
public struct StageNote: Equatable, Sendable {
    public var link: String?
    /// `Needs:` lines: what he must have before trying (Tailscale on, the iPad, a test account).
    public var needs: [String]
    /// The numbered steps, without their numbers.
    public var steps: [String]
    /// `owner/repo@sha`, in the note's order.
    public var pins: [String]
    /// By scenario id.
    public var scenarios: [String: ScenarioNote]
    public var rollback: String?
    public init(link: String? = nil, needs: [String] = [], steps: [String] = [], pins: [String] = [], scenarios: [String: ScenarioNote] = [:], rollback: String? = nil) {
        self.link = link; self.needs = needs; self.steps = steps; self.pins = pins; self.scenarios = scenarios; self.rollback = rollback
    }
}

/// What Haiku added to a plan: wording only, never links, shas or results (decision 2). Cached on the deliverable.
public struct TestWording: Codable, Equatable, Sendable {
    /// `wordingKey`: the pins and scenario ids it was written for. A plan uses it only while the key matches.
    public var key: String
    /// What he needs beforehand, in plain words.
    public var needs: [String]
    /// One "what to look for" line per scenario id.
    public var lookFor: [String: String]
    public init(key: String, needs: [String] = [], lookFor: [String: String] = [:]) { self.key = key; self.needs = needs; self.lookFor = lookFor }
}

/// What the panel shows, built by code from the deliverable, the stage note and the wording.
public struct TestPlan: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Nothing waits for him yet: the scenarios greyed, with where they will be tried ("locally", "on staging", "in production").
        case preview(place: String)
        /// A stage (or a deliverable without stages) waits for his results.
        case testing
    }
    public struct Item: Equatable, Sendable, Identifiable {
        /// S1, S2…
        public var id: String
        /// The scenario sentence.
        public var text: String
        public var tryText: String?
        public var expect: String?
        /// Haiku's "what to look for", when the wording's key matches.
        public var lookFor: String?
        public var proof: [ProofItem]
        public var evidence: String?
        /// A helper proposed this scenario and he has not kept it yet (old deliverables, decision 7).
        public var suggested: Bool
        public init(id: String, text: String, tryText: String? = nil, expect: String? = nil, lookFor: String? = nil, proof: [ProofItem] = [], evidence: String? = nil, suggested: Bool = false) {
            self.id = id; self.text = text; self.tryText = tryText; self.expect = expect; self.lookFor = lookFor; self.proof = proof; self.evidence = evidence; self.suggested = suggested
        }
    }
    public var phase: Phase
    /// The stage being tested, or nil without stages.
    public var stage: StageKind?
    /// "local", the dev environment's name ("staging"), or the prod one ("production").
    public var stageName: String
    /// True when `stageName` is Cherry Flow's generated default rather than a configured environment name.
    public var defaultStageName: Bool
    public var round: Int
    /// What Open it… opens: the note's Link, else the deliverable's link. Not always a web address (a local app).
    public var link: String?
    /// The note's Needs, then Haiku's, without repeats.
    public var needs: [String]
    public var steps: [String]
    public var items: [Item]
    /// The note's pins, sorted. The run is tied to these.
    public var pins: [String]
    /// Haiku's wording is in.
    public var worded: Bool
    public init(phase: Phase, stage: StageKind? = nil, stageName: String = "", defaultStageName: Bool = false, round: Int = 1, link: String? = nil, needs: [String] = [], steps: [String] = [],
                items: [Item] = [], pins: [String] = [], worded: Bool = false) {
        self.phase = phase; self.stage = stage; self.stageName = stageName; self.defaultStageName = defaultStageName; self.round = round; self.link = link; self.needs = needs; self.steps = steps
        self.items = items; self.pins = pins; self.worded = worded
    }
}
