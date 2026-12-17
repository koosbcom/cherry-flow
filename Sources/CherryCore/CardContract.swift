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

/// Why a card can't go to To Do, or nil when the dispatcher can work from it. `new`: the text is for a card being created, so
/// it counts whole; for a card that exists, the rules block CherryAgent appended doesn't count (`withoutProjectRulesBlock`).
public func toDoProblems(title: String, desc: String, new: Bool = false, cardExists: (String) throws -> Bool) rethrows -> String? {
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
    if (new ? desc : withoutProjectRulesBlock(desc)).utf16.count > 8_000 { missing.append("a description of at most 8,000 characters") }
    return missing.isEmpty ? nil : "A task in To Do needs " + missing.joined(separator: "; ") + "."
}
