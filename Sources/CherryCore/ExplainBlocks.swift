import Foundation

// Explaining a decision (2026-12-10). The helper answers with a few blocks from a fixed catalog, which the app draws with its own
// views, instead of prose. t3ctl can't force a JSON shape, so every reply is checked here: one fix is asked for, then the reply is
// shown as plain text. Numbers on screen come from the app's own data (DecisionFacts), never from a block.
// Research behind this: specs/step-6-decisions-ui.md.

/// How every helper writes. Positive rules with a reason, a few examples, then the worst tells, which `slopProblems` also checks.
public let plainWritingRules = """
How to write. The reader is Sergio. He runs several features at once and comes to this question cold, between other work, so every sentence must tell him something he needs to decide.
- Lead with the point: what is blocked and why, in the first sentence. Name things the way the card and the code name them.
- Use plain words and short sentences, one idea each. Active voice: say who does what ("the checks never ran", not "the checks were not run").
- Be specific. A file, a test, a command, a count you read, a cost in time. If you did not check something, say so in a few words.
- Have a view. If one choice is better, say which and why in one sentence.
- Punctuate with periods and commas. Use a colon only before a list.
Do not write: em dashes or en dashes, "delve", "crucial", "robust", "seamless", "leverage", "utilize", "in order to", "it is important to note", "additionally", "furthermore", "great question", "I hope this helps", "let me know", "certainly", bold labels followed by a colon, emoji.
Example, bad: "It's crucial to note that the CI pipeline—which serves as a pivotal safeguard—hasn't completed."
Example, good: "The repo has no required check, so the dispatcher waited 60 minutes for one that never comes."
"""

/// Words and marks that read as machine-written. Checked on every text a helper writes for the screen.
private let slopPhrases = ["delve", "crucial", "robust", "seamless", "leverage", "utilize", "in order to", "it is important to note", "it's important to note",
                           "additionally,", "furthermore", "great question", "i hope this helps", "let me know if", "certainly!", "pivotal", "testament to", "tapestry"]

/// The tells found in this text, as short descriptions for a fix request. Empty when there are none.
public func slopProblems(_ text: String) -> [String] {
    var found: [String] = []
    if text.contains("\u{2014}") { found.append("an em dash") }
    if text.contains(" \u{2013} ") || text.contains(" - ") { found.append("a dash between clauses") }
    let lower = text.lowercased()
    for p in slopPhrases where lower.contains(p) { found.append("\"\(p.trimmingCharacters(in: CharacterSet(charactersIn: ",!")))\"") }
    if text.contains(/\*\*[^*\n]{1,40}:\*\*/) { found.append("a bold label with a colon") }
    return found
}

// MARK: The catalog

public enum Tone: String, Codable, CaseIterable, Sendable { case good, warn, bad, neutral }
public enum StepState: String, Codable, CaseIterable, Sendable { case done, now, next, blocked }
public enum CheckState: String, Codable, CaseIterable, Sendable { case pass, fail, unknown }
public enum DiffKind: String, Codable, CaseIterable, Sendable { case add, remove, context }

/// One choice and what it leads to, for a comparison.
public struct OptionCompare: Codable, Equatable, Sendable {
    public var name: String
    public var leadsTo: String
    public var good: [String]
    public var bad: [String]
    public var recommended: Bool
    public init(name: String, leadsTo: String, good: [String] = [], bad: [String] = [], recommended: Bool = false) {
        self.name = name; self.leadsTo = leadsTo; self.good = good; self.bad = bad; self.recommended = recommended
    }
}
public struct Step: Codable, Equatable, Sendable { public var text: String; public var state: StepState; public init(_ text: String, _ state: StepState) { self.text = text; self.state = state } }
public struct Check: Codable, Equatable, Sendable { public var text: String; public var state: CheckState; public init(_ text: String, _ state: CheckState) { self.text = text; self.state = state } }
public struct DiffLine: Codable, Equatable, Sendable { public var kind: DiffKind; public var text: String; public init(_ kind: DiffKind, _ text: String) { self.kind = kind; self.text = text } }
/// One command Sergio can copy and run, with a short label that says what it does. The command is shown whole, on one line.
public struct CopyCommand: Codable, Equatable, Sendable {
    public var label: String
    public var command: String
    public init(_ label: String, _ command: String) { self.label = label; self.command = command }
}

/// What Copy all puts on the clipboard: every command, in order, one per line.
public func copyAllText(_ commands: [CopyCommand]) -> String { commands.map(\.command).joined(separator: "\n") }

/// How a command that uses a credential starts: the CLI at the fixed path the app installs (a shell's PATH may not have
/// it), quoted for the space in it, then the card. Same form as `credentialRunRule`.
public let credentialRunPrefix = #""$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow" run --card "#

/// Why a command can't be shown, or nil when it can. The command is shown and copied exactly as written, so one that
/// spans lines is refused rather than changed. So is one that shows a secret inline, and one that reads a credential
/// the project declares (`credentials`, from its cards' `Needs access:` lines) outside the wrapper or where the user's
/// own shell, not the wrapped command, would expand it.
public func commandProblem(_ command: String, credentials: Set<String> = []) -> String? {
    if command.contains(where: \.isNewline) { return "put it on one line, or split it into several commands" }
    let fix = "run it as `\(credentialRunPrefix)<card id> -- sh -c '… \"$NAME\" …'` and let the wrapper supply the value"
    // In the exact wrapper shape the child shell reads the script, so its own quotes decide; anything else is read as typed.
    if let what = inlineSecret(wrappedScript(command) ?? command) { return "it shows \(what) inline; never show a secret, \(fix)" }
    let used = credentials.sorted().filter { name in
        (try? Regex(#"\$\{?"# + name + "(?![A-Za-z0-9_])")).map { command.firstMatch(of: $0) != nil } ?? false
    }
    guard let first = used.first else { return nil }
    guard command.hasPrefix(credentialRunPrefix),
          let cut = command.range(of: " -- ", range: command.index(command.startIndex, offsetBy: credentialRunPrefix.count)..<command.endIndex),
          !command[command.index(command.startIndex, offsetBy: credentialRunPrefix.count)..<cut.lowerBound].contains(" ") else {
        return "it reads \(first) without the wrapper; \(fix)"
    }
    let wrapped = String(command[cut.upperBound...])
    if let name = used.first(where: { expandsOutsideSingleQuotes(wrapped, name: $0) }) {
        return "the user's shell would expand \(name) to nothing before the wrapper runs; read it as \"$\(name)\" inside a single-quoted `sh -c '…'`"
    }
    // The wrapper runs the program itself, with no shell, so only a shell it starts can expand the name.
    let script = wrapped.firstMatch(of: /^(?:\S*\/)?(?:sh|bash|zsh)\s+-c\s+(.*)$/).map { firstShellWord(String($0.output.1)) }
    // Strict: in the script every mention of a declared name must be a real expansion. A `\$`, a single quote, or a
    // bare mention without `$` is refused rather than worked out.
    func onlyExpanded(_ script: String, _ name: String) -> Bool {
        if script.contains("\\$") || script.contains("'") || script.contains("$$") { return false }
        let mentions = (try? Regex("(?:^|[^A-Za-z0-9_])" + name + "(?![A-Za-z0-9_])")).map { script.matches(of: $0).count } ?? 0
        let expansions = (try? Regex(#"\$\{?"# + name + "(?![A-Za-z0-9_])")).map { script.matches(of: $0).count } ?? 0
        return mentions == expansions && expandsOutsideSingleQuotes(script, name: name)
    }
    if let name = used.first(where: { name in script.map { !onlyExpanded($0, name) } ?? true }) {
        return "the wrapped command would get $\(name) as plain text; read it as \"$\(name)\" inside a single-quoted `sh -c '…'`"
    }
    return nil
}

/// The first word of a shell line as the shell passes it on: quotes removed, pieces joined, up to unquoted space.
func firstShellWord(_ line: String) -> String { shellWord(line).word }

/// The first shell word of `line` and what follows it, unparsed.
func shellWord(_ line: String) -> (word: String, rest: Substring) {
    var out = "", single = false, double = false
    var i = line.startIndex
    while i < line.endIndex {
        let c = line[i]
        i = line.index(after: i)
        if single { if c == "'" { single = false } else { out.append(c) }; continue }
        if c == "\\" {
            guard i < line.endIndex else { break }
            let n = line[i]
            i = line.index(after: i)
            if double && !"$`\"\\".contains(n) { out.append(c) }
            out.append(n); continue
        }
        if c == "'" && !double { single = true; continue }
        if c == "\"" { double.toggle(); continue }
        if c.isWhitespace && !double { return (out, line[line.index(before: i)...]) }
        out.append(c)
    }
    // An unclosed quote is not one word: hand back the whole line as unread.
    return (out, single || double ? line[...] : line[line.endIndex...])
}

/// The script of a command in the exact wrapper shape: `credentialRunPrefix` + card id + ` -- ` + `sh|bash|zsh -c` and one
/// shell word, with nothing after it. Nil for any other command.
func wrappedScript(_ command: String) -> String? {
    guard command.hasPrefix(credentialRunPrefix) else { return nil }
    let after = command.dropFirst(credentialRunPrefix.count)
    guard let m = after.wholeMatch(of: /[^\s]+ -- (?:\S*\/)?(?:sh|bash|zsh)\s+-c\s+(.+)/) else { return nil }
    let (word, rest) = shellWord(String(m.output.1))
    return rest.isEmpty ? word : nil
}

/// Whether `$name` or `${name}` appears in `line` where a shell would expand it: outside single quotes, not after `$$`.
func expandsOutsideSingleQuotes(_ line: String, name: String) -> Bool {
    let chars = Array(line)
    var single = false, double = false, i = 0
    while i < chars.count {
        let c = chars[i]
        if single { if c == "'" { single = false } }
        else if c == "\\" { i += 1 }
        else if c == "'" && !double { single = true }
        else if c == "\"" { double.toggle() }
        else if c == "$", i + 1 < chars.count, chars[i + 1] == "$" { i += 1 } // `$$` is the PID, then plain text
        else if c == "$" {
            var j = i + 1
            if j < chars.count, chars[j] == "{" { j += 1 }
            let word = String(chars[j..<chars.count].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
            if word == name { return true }
        }
        i += 1
    }
    return false
}

/// What secret the command shows as a literal, or nil. A reference such as `"$API_TOKEN"` or printf's `%s` names
/// the secret without showing it, and a name that points at it (a file, a path) or counts something (`--max-tokens`)
/// is not one.
func inlineSecret(_ command: String) -> String? {
    func secretish(_ name: String) -> Bool {
        let n = name.lowercased().replacingOccurrences(of: "-", with: "_")
        guard n.firstMatch(of: /token|secret|passw(or)?d|api_?key|private_?key|access_?key|credential/) != nil else { return false }
        if n.hasSuffix("tokens") || n.firstMatch(of: /(^|_)(max|min|num|count|limit|budget|len|length|ttl|expiry|expires)(_|$)/) != nil { return false }
        return n.firstMatch(of: /_(file|path|env|name|id|url|dir)$/) == nil
    }
    // Strict: a value is a reference only when the shell expands a name in it (`$NAME` or `${NAME}`, not single-quoted,
    // not escaped). A lone or trailing `$`, `\$`, `$(…)` or anything else it can't classify counts as the secret itself.
    // A bare printf format (`%s`) is a reference only as part of printf's format argument (the header check below).
    func literal(_ raw: Substring) -> Bool {
        let value = String(raw)
        if value.hasPrefix("'") { return true }
        return value.firstMatch(of: /(?:^|[^\\$])\$\{?[A-Za-z_]/) == nil // a `$` not after a backslash or another `$`
    }
    // Whether the shell reading `command` is inside single quotes at `index`, where nothing expands.
    func singleQuoted(at index: String.Index) -> Bool {
        var single = false, double = false, escaped = false
        for c in command[..<index] {
            if escaped { escaped = false; continue }
            if single { if c == "'" { single = false }; continue }
            if c == "\\" { escaped = true } else if c == "'" && !double { single = true } else if c == "\"" { double.toggle() }
        }
        return single
    }
    let value = #"("[^"]*"|'[^']*'|[^\s"'-][^\s]*)"#
    for m in command.matches(of: try! Regex(#"([A-Za-z_][A-Za-z0-9_]*)="# + value)) {
        if let name = m.output[1].substring, let v = m.output[2].substring, secretish(String(name)), literal(v) { return "the value of \(name)" }
    }
    for m in command.matches(of: try! Regex(#"(?i)(?:^|\s)--?([a-z][a-z_-]*)(?:=|\s+)"# + value)) {
        if let name = m.output[1].substring, let v = m.output[2].substring, secretish(String(name)), literal(v) { return "the value of --\(name)" }
    }
    // A `%s` passes only when the header is printf's own format argument, and a `$` in single quotes stays plain text.
    for m in command.matches(of: /(?i)(printf\s+["']?)?authorization:\s*(?:bearer|basic|token)\s+([^\s"']+)/) {
        let v = m.output.2
        if m.output.1 != nil, String(v).firstMatch(of: /^%[-+ #0-9.]*[sbqd]$/) != nil { continue }
        if singleQuoted(at: v.startIndex) || literal(v) { return "an Authorization value" }
    }
    for m in command.matches(of: /(?i)(?:^|\s)(?:-u|--user)\s+["']?[^\s:"']+:([^\s"']+)/) where singleQuoted(at: m.output.1.startIndex) || literal(m.output.1) {
        return "a password after --user"
    }
    for m in command.matches(of: /:\/\/[^\/\s:@]+:([^@\s\/]+)@/) where singleQuoted(at: m.output.1.startIndex) || literal(m.output.1) {
        return "a password in a URL"
    }
    return nil
}

/// What the app knows how to draw. Anything else in a reply is dropped and counted.
public enum ExplainBlock: Equatable, Sendable {
    /// Up to three short sentences. The fallback for anything that fits no other block.
    case note(String)
    /// The bottom line, coloured by tone.
    case verdict(Tone, String)
    case compare([OptionCompare])
    case steps([Step])
    case checklist([Check])
    case diff(file: String, lines: [DiffLine])
    /// A fact the helper read, with where it read it. Never a number it worked out.
    case fact(label: String, value: String, source: String)
    case sources(checked: [String], assumed: [String])
    /// Commands to run, each with a Copy button, and Copy all for the lot.
    case commands([CopyCommand])
}

/// Limits that keep a block small enough to read at a glance.
public enum ExplainLimits {
    public static let blocks = 6, items = 8, text = 320, label = 60, diffLines = 16
}

/// The shapes, for a prompt. Keep in step with `explainBlocks(from:)`.
public let explainCatalog = """
Blocks you may use, as JSON objects with a "type" field. Use the fewest that make the point; one block is often enough.
- {"type":"verdict","tone":"good|warn|bad|neutral","text":"the bottom line in one sentence"}
- {"type":"note","text":"up to three short sentences, for what fits no other block"}
- {"type":"compare","options":[{"name":"a short name for the choice; in a brief, a label from the screen","leadsTo":"what happens next if he picks it","good":["..."],"bad":["..."],"recommended":true}]}
- {"type":"steps","steps":[{"text":"...","state":"done|now|next|blocked"}]}  for what happened and what comes next
- {"type":"checklist","items":[{"text":"...","state":"pass|fail|unknown"}]}  for review findings or checks
- {"type":"diff","file":"path/in/repo","lines":[{"kind":"add|remove|context","text":"one line of code"}]}  at most \(ExplainLimits.diffLines) lines
- {"type":"fact","label":"short label","value":"what you read","source":"where you read it"}  never a number you worked out
- {"type":"sources","checked":["what you looked at"],"assumed":["what you did not check"]}
- {"type":"commands","commands":[{"label":"what it does, in a few words","command":"the whole command, on one line"}]}  every command he should run, never inside other text. A command that needs a credential is only for a card in Building whose `Needs access:` line names it, runs as `"$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow" run --card <card id> -- sh -c '… "$NAME" …'` and never shows the secret's value
At most \(ExplainLimits.blocks) blocks and \(ExplainLimits.items) items in a list. Each text at most \(ExplainLimits.text) characters, each label \(ExplainLimits.label).
"""

/// The blocks in a decoded JSON array, and what was wrong. A bad block is dropped, never fatal; the caller asks for one fix when
/// there are problems, and shows the text when nothing usable is left.
public func explainBlocks(from json: Any?, credentials: Set<String> = []) -> (blocks: [ExplainBlock], problems: [String]) {
    guard let array = json as? [Any] else { return ([], ["\"blocks\" must be a list of block objects"]) }
    var blocks: [ExplainBlock] = [], problems: [String] = []
    if array.count > ExplainLimits.blocks { problems.append("use at most \(ExplainLimits.blocks) blocks, not \(array.count)") }
    for (n, item) in array.prefix(ExplainLimits.blocks).enumerated() {
        let at = "block \(n + 1)"
        guard let o = item as? [String: Any], let type = o["type"] as? String else { problems.append("\(at) has no \"type\""); continue }
        func text(_ key: String, _ max: Int = ExplainLimits.text) -> String? {
            guard let s = (o[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { problems.append("\(at) (\(type)) needs \"\(key)\""); return nil }
            if s.count > max { problems.append("\(at) (\(type)): \"\(key)\" is \(s.count) characters, at most \(max)") }
            return String(s.prefix(max))
        }
        func list(_ key: String) -> [[String: Any]]? {
            guard let l = o[key] as? [[String: Any]], !l.isEmpty else { problems.append("\(at) (\(type)) needs a non-empty list \"\(key)\""); return nil }
            if l.count > ExplainLimits.items, key != "lines" { problems.append("\(at) (\(type)): at most \(ExplainLimits.items) items in \"\(key)\"") }
            return Array(l.prefix(key == "lines" ? ExplainLimits.diffLines : ExplainLimits.items))
        }
        func strings(_ v: Any?) -> [String] { ((v as? [String]) ?? []).map { String($0.prefix(ExplainLimits.text)) }.filter { !$0.isEmpty }.prefix(ExplainLimits.items).map { $0 } }
        switch type {
        case "note": if let t = text("text") { blocks.append(.note(t)) }
        case "verdict":
            guard let tone = (o["tone"] as? String).flatMap(Tone.init(rawValue:)) else { problems.append("\(at) (verdict): \"tone\" must be good, warn, bad or neutral"); continue }
            if let t = text("text") { blocks.append(.verdict(tone, t)) }
        case "compare":
            guard let l = list("options") else { continue }
            let options = l.compactMap { x -> OptionCompare? in
                guard let name = x["name"] as? String, let leads = x["leadsTo"] as? String, !name.isEmpty, !leads.isEmpty else { problems.append("\(at) (compare): every option needs \"name\" and \"leadsTo\""); return nil }
                return OptionCompare(name: String(name.prefix(ExplainLimits.label)), leadsTo: String(leads.prefix(ExplainLimits.text)), good: strings(x["good"]), bad: strings(x["bad"]), recommended: x["recommended"] as? Bool ?? false)
            }
            if options.filter(\.recommended).count > 1 { problems.append("\(at) (compare): recommend one option at most") }
            if !options.isEmpty { blocks.append(.compare(options)) }
        case "steps":
            guard let l = list("steps") else { continue }
            let steps = l.compactMap { x -> Step? in
                guard let t = x["text"] as? String, !t.isEmpty, let s = (x["state"] as? String).flatMap(StepState.init(rawValue:)) else { problems.append("\(at) (steps): every step needs \"text\" and a \"state\" of done, now, next or blocked"); return nil }
                return Step(String(t.prefix(ExplainLimits.text)), s)
            }
            if !steps.isEmpty { blocks.append(.steps(steps)) }
        case "checklist":
            guard let l = list("items") else { continue }
            let items = l.compactMap { x -> Check? in
                guard let t = x["text"] as? String, !t.isEmpty, let s = (x["state"] as? String).flatMap(CheckState.init(rawValue:)) else { problems.append("\(at) (checklist): every item needs \"text\" and a \"state\" of pass, fail or unknown"); return nil }
                return Check(String(t.prefix(ExplainLimits.text)), s)
            }
            if !items.isEmpty { blocks.append(.checklist(items)) }
        case "diff":
            guard let file = text("file", 200), let l = list("lines") else { continue }
            if (o["lines"] as? [Any])?.count ?? 0 > ExplainLimits.diffLines { problems.append("\(at) (diff): at most \(ExplainLimits.diffLines) lines") }
            let lines = l.compactMap { x -> DiffLine? in
                guard let t = x["text"] as? String, let k = (x["kind"] as? String).flatMap(DiffKind.init(rawValue:)) else { problems.append("\(at) (diff): every line needs \"text\" and a \"kind\" of add, remove or context"); return nil }
                return DiffLine(k, String(t.prefix(200)))
            }
            if !lines.isEmpty { blocks.append(.diff(file: file, lines: lines)) }
        case "fact":
            guard let label = text("label", ExplainLimits.label), let value = text("value"), let source = text("source", 200) else { continue }
            blocks.append(.fact(label: label, value: value, source: source))
        case "sources":
            let checked = strings(o["checked"]), assumed = strings(o["assumed"])
            if checked.isEmpty && assumed.isEmpty { problems.append("\(at) (sources) needs \"checked\" or \"assumed\""); continue }
            blocks.append(.sources(checked: checked, assumed: assumed))
        case "commands":
            guard let l = list("commands") else { continue }
            let commands = l.enumerated().compactMap { i, x -> CopyCommand? in
                // The command stays exactly as written (a trailing escaped space is part of it); trimming only finds an empty one.
                guard let label = (x["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty,
                      let command = x["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    problems.append("\(at) (commands): every command needs \"label\" and \"command\""); return nil
                }
                if let why = commandProblem(command, credentials: credentials) { problems.append("\(at) (commands): command \(i + 1) can't be shown: \(why)"); return nil }
                return CopyCommand(String(label.prefix(ExplainLimits.label)), command)
            }
            if !commands.isEmpty { blocks.append(.commands(commands)) }
        default: problems.append("\(at) has the unknown type \"\(type)\"; use only the types listed")
        }
    }
    let words = blocks.flatMap(\.texts).joined(separator: "\n")
    problems += slopProblems(words).map { "the text has \($0); rewrite it plainly" }
    return (blocks, problems)
}

extension ExplainBlock {
    /// Every text in the block, for checks and for VoiceOver.
    public var texts: [String] {
        switch self {
        case .note(let t), .verdict(_, let t): [t]
        case .compare(let o): o.flatMap { [$0.name, $0.leadsTo] + $0.good + $0.bad }
        case .steps(let s): s.map(\.text)
        case .checklist(let c): c.map(\.text)
        case .diff(let f, _): [f] // code is code
        case .fact(let l, let v, let s): [l, v, s]
        case .sources(let c, let a): c + a
        case .commands(let c): c.map(\.label) // commands are code
        }
    }
}

// MARK: Explaining one decision

/// What the app knows about a decision, from its own data. Shown as facts beside the brief; the helper's text never supplies these.
public struct DecisionFacts: Equatable, Sendable {
    public var project: String
    public var feature: String?
    /// The deliverable's name, when the card belongs to one.
    public var deliverable: String?
    public var task: String
    public var waitingSince: Date?
    public var frees: Int
    public var pr: URL?
    public var repo: String?
    /// How its reviews went, when it has looped (step 7): the summary, then what it means.
    public var reviewHistory: String?
    public init(project: String, feature: String? = nil, deliverable: String? = nil, task: String, waitingSince: Date? = nil, frees: Int = 0, pr: URL? = nil, repo: String? = nil, reviewHistory: String? = nil) {
        self.project = project; self.feature = feature; self.deliverable = deliverable; self.task = task; self.waitingSince = waitingSince; self.frees = frees; self.pr = pr; self.repo = repo
        self.reviewHistory = reviewHistory
    }
}

/// What one existing choice on the screen leads to. `label` is the option's label as the screen shows it; the reply it sends is unchanged.
public struct OptionNote: Codable, Equatable, Sendable {
    public var label: String
    public var leadsTo: String
    public init(label: String, leadsTo: String) { self.label = label; self.leadsTo = leadsTo }
}

/// The decision retold for someone who comes to it cold. Written by the helper as the first turn of its thread.
public struct DecisionBrief: Equatable, Sendable {
    /// What the feature is for, in a few words, so he can place the task.
    public var context: String
    /// What is blocked and why, in one or two sentences.
    public var problem: String
    /// The question, short and plain.
    public var ask: String
    public var options: [OptionNote]
    /// Up to a few blocks that make the point visible.
    public var blocks: [ExplainBlock]
    public init(context: String, problem: String, ask: String, options: [OptionNote] = [], blocks: [ExplainBlock] = []) {
        self.context = context; self.problem = problem; self.ask = ask; self.options = options; self.blocks = blocks
    }
}

/// Whether two choice labels mean the same button: case, repeated spaces and a trailing period don't count.
/// The one matcher for labels, used by the brief, the screen and the helper's answers.
public func sameChoice(_ a: String, _ b: String) -> Bool {
    func loose(_ s: String) -> String {
        var w = s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while w.hasSuffix(".") { w.removeLast() }
        return w.trimmingCharacters(in: .whitespaces)
    }
    return loose(a) == loose(b)
}

/// What a reader can take from a helper's reply when its JSON can't be shown: the prose before the reply markers. Nil when none.
public func readablePart(_ reply: String) -> String? {
    let lines = reply.split(separator: "\n", omittingEmptySubsequences: false)
    let before = lines.prefix { $0.trimmingCharacters(in: .whitespaces) != replyStart }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    return before.isEmpty ? nil : before
}

/// Starts the user message that asks for a brief, so a thread's brief turn can be told from his own questions.
public let briefMarker = "=== Brief ==="
/// Starts the user message that asks a helper to fix its last reply. Such turns are not shown.
public let fixMarker = "=== Fix ==="

// Filled in by part A (DecisionBrief.swift); declared here so parts B and D compile against it from the start.

/// The prompt that starts a decision's helper thread with a brief. Part A.
public func briefPrompt(_ c: HelperContext, facts: DecisionFacts, options: [String], language: OutputLanguage = .en) -> String {
    inLanguage(briefPromptBody(c, facts: facts, options: options), language, alsoVerbatim: helperVerbatim + ["each `label` in `options`, exactly as listed above"])
}
/// The brief in a helper's reply, and what was wrong with it. Part A.
public func parseBrief(_ reply: String, options: [String]) -> (brief: DecisionBrief?, problems: [String]) { parseBriefBody(reply, options: options) }
/// The message that asks a helper to fix its last reply, starting with `fixMarker`. Part B owns the wording.
public func fixRequest(_ problems: [String], brief: Bool) -> String { fixRequestBody(problems, brief: brief) }
