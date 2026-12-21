import Foundation

/// How a card names what it needs on its `Needs access:` line.
public let needsAccessRule = "`Needs access:` lists Cherry Flow credentials by bare NAME (such as `API_TESTE`); other access keeps the aws profile `x` / Keychain `x` forms."

/// How an agent uses a Cherry Flow credential. The CLI path is fixed because a thread's PATH is not.
public let credentialRunRule = #"Commands that need a credential run as `"$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow" run --card <card id> -- <command>`; replace `<card id>` with the id of the card you are working on. They read it as `"$NAME"` inside that command, because only the command's own process gets it: wrap a shell line in single quotes, as in `-- sh -c 'printf "Authorization: Bearer %s" "$NAME" | curl -H @- https://example.com'`, never `-- curl "$NAME"`, which your own shell expands to nothing before the wrapper runs. Never put the expanded value in a command's arguments, where `ps` shows it; `printf` is a shell builtin, so the value only travels through the pipe. The value is never pasted, echoed or written to the card. Output shows `••••` in its place."#

/// Where a planned card puts the command that uses a credential.
public let credentialCommandRule = "A card whose work needs a credential names it on its `Needs access:` line and writes the full `cherry-flow run` command in the section where it is used (`## Verify` or `## Scope`), keeping `<card id>` as written; the agent who builds it puts its own card id there and runs it."

/// The To Do card contract as a short plain-English list, for agent prompts.
public let toDoContractRules: String = """
- A title that starts with `[Project]` followed by what the card does.
- A `Repo:` line at the start of its own line naming the repository.
- An `## Acceptance criteria` section (its own heading line).
- A `Depends on:` line naming real cards (such as `D1 CF-12`), or `Depends on: none`.
- A description of at most 8,000 characters.
- \(needsAccessRule)
- \(credentialRunRule)
"""

/// Missing or invalid `Repo:` line problem, or nil when `Repo:` names a repository on that same line.
func repoLineProblem(in desc: String) -> String? {
    guard let match = desc.firstMatch(of: /(?m)^Repo:[ \t]*(\S[^\r\n]*)/) else { return "a Repo: line" }
    let firstToken = String(match.output.1).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    let lower = firstToken.lowercased()
    if lower == "none" || lower == "tbd" || lower == "unknown" || lower == "?" || (firstToken.hasPrefix("<") && firstToken.hasSuffix(">")) {
        return "a Repo: line"
    }
    return nil
}

/// Missing or invalid `Depends on:` line problems.
/// Accepts `Depends on: none` (case-insensitive) or at least one real card reference (such as `D1 CF-12`).
func dependsOnProblems(in desc: String, cardExists: (String) throws -> Bool) rethrows -> [String] {
    guard let line = desc.firstMatch(of: /(?m)^Depends on:([^\r\n]*)/)?.output.1 else {
        return ["a Depends on: line (or Depends on: none)"]
    }
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty {
        return ["a Depends on: line naming real cards (such as D1 CF-12) or Depends on: none"]
    }
    if trimmed.firstMatch(of: /^none\b/.ignoresCase()) != nil {
        return []
    }
    let refs = trimmed.matches(of: /\b[A-Z]\d+[a-z]?\s+(CF-\d+|[A-Za-z0-9]{8})\b/)
    if refs.isEmpty {
        return ["a Depends on: line naming real cards (such as D1 CF-12) or Depends on: none"]
    }
    var problems: [String] = []
    for m in refs where try !cardExists(String(m.output.1)) {
        problems.append("a Depends on: line naming real cards (\(m.output.1) is not one)")
    }
    return problems
}

/// Why a card created by chat (in Backlog as well as To Do) is missing required `Repo:` or `Depends on:` metadata, or nil.
public func chatCreateMetadataProblems(desc: String, cardExists: (String) throws -> Bool) rethrows -> String? {
    var missing: [String] = []
    if let repoProblem = repoLineProblem(in: desc) { missing.append(repoProblem) }
    missing += try dependsOnProblems(in: desc, cardExists: cardExists)
    return missing.isEmpty ? nil : "A new card needs " + missing.joined(separator: "; ") + "."
}

/// Why a card can't go to To Do, or nil when the dispatcher can work from it. `new`: the text is for a card being created, so
/// it counts whole; for a card that exists, the rules block CherryAgent appended doesn't count (`withoutProjectRulesBlock`).
public func toDoProblems(title: String, desc: String, new: Bool = false, cardExists: (String) throws -> Bool) rethrows -> String? {
    var missing: [String] = []
    if title.wholeMatch(of: /\[[^\]\n]+\]\s+\S.*/) == nil { missing.append("a title that starts with [Project]") }
    if let repoProblem = repoLineProblem(in: desc) { missing.append(repoProblem) }
    if desc.firstMatch(of: /(?m)^## Acceptance criteria\s*$/) == nil { missing.append("an ## Acceptance criteria section") }
    missing += try dependsOnProblems(in: desc, cardExists: cardExists)
    if (new ? desc : withoutProjectRulesBlock(desc)).utf16.count > 8_000 { missing.append("a description of at most 8,000 characters") }
    return missing.isEmpty ? nil : "A task in To Do needs " + missing.joined(separator: "; ") + "."
}
