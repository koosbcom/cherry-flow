import Foundation

// Step 12, part B: Haiku's wording for the test plan, and suggested scenarios for old deliverables. Stubs until part B fills them in.

/// What the wording was written for: the note's pins and the scenario ids. A changed key means new wording is needed.
public func wordingKey(_ d: Deliverable, note: StageNote?) -> String { "" }

/// Asks for the `testPlan` reply: needs and one "what to look for" line per scenario, never links, shas or results.
public func testWordingPrompt(_ d: Deliverable, note: StageNote?, cards: [HelperCard]) -> String { "" }

/// Reads and checks the reply. Wording, or the problems to send back once with `testWordingFixRequest`.
public func parseTestWording(_ answer: String, scenarios: [String], key: String) -> (wording: TestWording?, problems: [String]) { (nil, ["not built"]) }

/// The one fix request after a bad reply.
public func testWordingFixRequest(_ problems: [String]) -> String { "" }

/// Decision 7: 2 to 4 scenarios for a deliverable described by hand, from its name, promise and cards.
public func scenariosPrompt(_ d: Deliverable, cards: [HelperCard]) -> String { "" }

/// S1… with their sentences, at most 4. Empty when nothing usable.
public func parseSuggestedScenarios(_ answer: String) -> [AcceptanceScenario] { [] }

/// FNV-1a 64 of the text, as 16 hex digits. The same in every launch, unlike `Hasher`.
func fnv1a64(_ text: String) -> String { "" }
