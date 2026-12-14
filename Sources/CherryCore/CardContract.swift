import Foundation

/// The To Do card contract as a short plain-English list, for agent prompts.
public let toDoContractRules: String = """
- A title that starts with `[Project]` followed by what the card does.
- A `Repo:` line at the start of its own line naming the repository.
- An `## Acceptance criteria` section (its own heading line).
- A `Depends on:` line naming real cards (such as `D1 CF-12`), or `Depends on: none`.
- A description of at most 8,000 characters.
"""

/// Why a card can't go to To Do, or nil when the dispatcher can work from it.
public func toDoProblems(title: String, desc: String, cardExists: (String) throws -> Bool) rethrows -> String? {
    var missing: [String] = []
    if title.wholeMatch(of: /\[[^\]\n]+\]\s+\S.*/) == nil { missing.append("a title that starts with [Project]") }
    if desc.firstMatch(of: /(?m)^Repo:\s*\S/) == nil { missing.append("a Repo: line") }
    if desc.firstMatch(of: /(?m)^## Acceptance criteria\s*$/) == nil { missing.append("an ## Acceptance criteria section") }
    if let line = desc.firstMatch(of: /(?m)^Depends on:(.*)$/)?.output.1 {
        if line.firstMatch(of: /^\s*none\b/.ignoresCase()) == nil {
            for m in line.matches(of: /\b[A-Z]\d+[a-z]?\s+(CF-\d+|[A-Za-z0-9]{8})\b/) where try !cardExists(String(m.output.1)) {
                missing.append("a Depends on: line naming real cards (\(m.output.1) is not one)")
            }
        }
    } else { missing.append("a Depends on: line (or Depends on: none)") }
    if desc.utf16.count > 8_000 { missing.append("a description of at most 8,000 characters") }
    return missing.isEmpty ? nil : "A task in To Do needs " + missing.joined(separator: "; ") + "."
}
