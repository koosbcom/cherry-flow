import Foundation

/// Whether a repo has lint: the command that runs it and the CI check that reports it, when found.
/// `check` is what the done gate reads; a linter with no CI job has `check: nil`.
public enum RepoLint: Codable, Equatable, Sendable {
    case configured(command: String?, check: String?)
    case missing
}

/// Root config files that mean a linter is set up, in the order they are tried, with the command that runs it.
/// Only the names the card lists count.
private let knownLinters: [(matches: @Sendable (String) -> Bool, command: String)] = [
    ({ $0 == ".swiftlint.yml" }, "swiftlint"),
    ({ $0 == ".swift-format" }, "swift format lint --recursive ."),
    ({ $0.hasPrefix(".eslintrc") || $0.hasPrefix("eslint.config.") }, "npx eslint ."),
    ({ $0 == "biome.json" }, "npx biome lint ."),
    ({ $0 == ".golangci.yml" }, "golangci-lint run"),
    ({ $0 == ".rubocop.yml" }, "rubocop"),
    ({ $0 == "ruff.toml" }, "ruff check ."),
    ({ $0 == ".flake8" }, "flake8"),
    ({ $0.hasPrefix(".prettierrc") }, "npx prettier --check ."),
]

/// Classifies a repo from its file list and the few files that say how it lints. Tries, in order: a workflow job or step
/// named or running `lint`, `scripts.lint` in package.json, a `lint:` Makefile target, a known linter config at the root.
/// A custom script (`scripts/check-*.sh`, `scripts/lint.sh`) counts only when a workflow runs it under a `lint` name.
public func detectLint(paths: [String], packageJSON: String?, makefile: String?, workflows: [String], pyproject: String?) -> RepoLint {
    for wf in workflows {
        if let found = workflowLint(wf) { return .configured(command: found.command, check: found.check) }
    }
    if let pkg = packageJSON, let o = (try? JSONSerialization.jsonObject(with: Data(pkg.utf8))) as? [String: Any],
       let scripts = o["scripts"] as? [String: Any],
       let lint = scripts["lint"] as? String, !lint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return .configured(command: "npm run lint", check: nil)
    }
    if let mk = makefile, makefileHasLintTarget(mk) { return .configured(command: "make lint", check: nil) }
    // Only files at the root: a config under scripts/ or a subfolder doesn't make the repo linted.
    let root = Set(paths.filter { !$0.contains("/") })
    for linter in knownLinters where root.contains(where: linter.matches) { return .configured(command: linter.command, check: nil) }
    if let py = pyproject, hasRuffTable(py) { return .configured(command: "ruff check .", check: nil) }
    return .missing
}

/// Reads what `detectLint` needs from GitHub: the tree of `base`, then only the workflows, package.json, Makefile and
/// pyproject.toml the tree has, one gh call at a time. Any gh error, or a tree GitHub cut short, gives nil.
public func readRepoLint(repo: String, base: String, runner: any CommandRunner) -> RepoLint? {
    let here = FileManager.default.temporaryDirectory
    let ref = base.addingPercentEncoding(withAllowedCharacters: refAllowed) ?? base
    let t = runner.run(["gh", "api", "repos/\(repo)/git/trees/\(ref)?recursive=1"], in: here)
    guard t.status == 0, let o = (try? JSONSerialization.jsonObject(with: Data(t.out.utf8))) as? [String: Any],
          let entries = o["tree"] as? [[String: Any]] else { return nil }
    // A truncated tree may leave out the very files that show lint.
    if o["truncated"] as? Bool == true { return nil }
    let paths = entries.filter { $0["type"] as? String == "blob" }.compactMap { $0["path"] as? String }

    func read(_ path: String) -> String?? {
        let p = path.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? path
        let r = runner.run(["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/\(repo)/contents/\(p)?ref=\(ref)"], in: here)
        return r.status == 0 ? .some(r.out) : nil
    }
    let workflowPaths = paths.filter { p in
        guard p.hasPrefix(".github/workflows/") else { return false }
        let name = p.dropFirst(".github/workflows/".count)
        return !name.contains("/") && name.hasSuffix(".yml")
    }.sorted()
    var workflows: [String] = []
    for p in workflowPaths {
        guard let text = read(p) else { return nil }
        workflows.append(text ?? "")
    }
    var files: [String: String] = [:]
    for name in ["package.json", "Makefile", "pyproject.toml"] where paths.contains(name) {
        guard let text = read(name) else { return nil }
        files[name] = text
    }
    return detectLint(paths: paths, packageJSON: files["package.json"], makefile: files["Makefile"], workflows: workflows,
                      pyproject: files["pyproject.toml"])
}

private let refAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
private let pathAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "%;"))

/// Lines with CRLF or CR endings read as LF.
private func normalizedLines(_ text: String) -> [String] {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
}

// MARK: - Makefile

/// A rule whose targets include `lint` (`lint:`, `lint test:`, `lint::`, indented by spaces too), not a variable
/// (`lint := …`, `FLAGS = lint:x`) and not a target-specific variable (`lint: MODE = yes`).
private func makefileHasLintTarget(_ text: String) -> Bool {
    normalizedLines(text).contains { raw in
        if raw.hasPrefix("\t") { return false }  // a recipe line
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("#"), let colon = line.firstIndex(of: ":") else { return false }
        let targets = line[..<colon]
        if targets.contains("=") { return false }
        var after = line[line.index(after: colon)...]
        if after.hasPrefix(":") { after = after.dropFirst() }
        if after.hasPrefix("=") { return false }
        let prereqs = after.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        if prereqs.contains("=") { return false }
        return targets.split(whereSeparator: \.isWhitespace).contains("lint")
    }
}

// MARK: - pyproject.toml

/// A `[tool.ruff]` or `[tool.ruff.<sub>]` table header outside a multi-line string.
private func hasRuffTable(_ text: String) -> Bool {
    var open: String?  // the closing quotes of the multi-line string we are in
    for line in normalizedLines(text) {
        var rest = Substring(line)
        if let q = open {
            guard let r = rest.range(of: q) else { continue }
            rest = rest[r.upperBound...]
            open = nil
        } else if isRuffHeader(line) {
            return true
        }
        // Any string opened on this line and left open.
        while let start = [rest.range(of: "\"\"\""), rest.range(of: "'''")].compactMap({ $0 }).min(by: { $0.lowerBound < $1.lowerBound }) {
            let q = String(rest[start])
            let after = rest[start.upperBound...]
            guard let end = after.range(of: q) else { open = q; break }
            rest = after[end.upperBound...]
        }
    }
    return false
}

private func isRuffHeader(_ line: String) -> Bool {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard t.hasPrefix("["), !t.hasPrefix("[["), let close = t.firstIndex(of: "]") else { return false }
    let tail = t[t.index(after: close)...].trimmingCharacters(in: .whitespaces)
    guard tail.isEmpty || tail.hasPrefix("#") else { return false }
    let parts = t[t.index(after: t.startIndex)..<close].split(separator: ".", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'"))) }
    return parts.count >= 2 && parts[0] == "tool" && parts[1] == "ruff"
}

// MARK: - Workflows

/// The first job in one workflow whose id, name, or a step's name or `run:` mentions lint (any case).
/// The check is the job's `name:`, else its id. The command is the first lint step's `run:`; when no step with a `run:`
/// mentions lint, the job's only `run:`, or its last one when there are several.
private func workflowLint(_ text: String) -> (check: String, command: String?)? {
    var yaml = MiniYAML(text)
    guard case .map(let jobs)? = yaml.parseDocument()["jobs"] else { return nil }
    for (id, job) in jobs {
        let name = job["name"]?.text
        let steps: [YNode]
        if case .seq(let s)? = job["steps"] { steps = s } else { steps = [] }
        let info = steps.map { (name: $0["name"]?.text, run: $0["run"]?.text) }
        let isLint: ((name: String?, run: String?)) -> Bool = { mentionsLint($0.name) || mentionsLint($0.run) }
        guard mentionsLint(id) || mentionsLint(name) || info.contains(where: isLint) else { continue }
        let command = info.first { $0.run != nil && isLint($0) }?.run ?? info.compactMap(\.run).last
        return (name ?? id, command)
    }
    return nil
}

private func mentionsLint(_ s: String?) -> Bool { s?.lowercased().contains("lint") ?? false }

/// The part of YAML a workflow uses: block mappings and sequences, flow `{…}` and `[…]`, plain and quoted scalars,
/// `|` and `>` block scalars, comments. Anchors, tags and multi-line quoted scalars are not read.
private indirect enum YNode {
    case map([(String, YNode)])
    case seq([YNode])
    case scalar(String?)

    subscript(key: String) -> YNode? {
        if case .map(let pairs) = self { return pairs.first { $0.0 == key }?.1 }
        return nil
    }
    var text: String? {
        if case .scalar(let s) = self { return s }
        return nil
    }
}

private struct MiniYAML {
    var lines: [String]
    var i = 0

    init(_ text: String) { lines = normalizedLines(text) }

    mutating func parseDocument() -> YNode { parseNode(min: 0) }

    static func indent(_ l: String) -> Int { l.prefix { $0 == " " }.count }

    /// The line with its comment cut and spaces trimmed.
    func content(_ n: Int) -> String { stripComment(lines[n]).trimmingCharacters(in: .whitespaces) }

    /// Skips blank and comment-only lines; the indent of the next line with content, or nil at the end.
    mutating func nextContent() -> Int? {
        while i < lines.count {
            if !content(i).isEmpty && lines[i].trimmingCharacters(in: .whitespaces) != "---" { return Self.indent(lines[i]) }
            i += 1
        }
        return nil
    }

    func isDash(_ t: String) -> Bool { t == "-" || t.hasPrefix("- ") }

    mutating func parseNode(min: Int) -> YNode {
        guard let ind = nextContent(), ind >= min else { return .scalar(nil) }
        let t = content(i)
        if isDash(t) { return parseSeq(ind) }
        if splitKey(t) != nil { return parseMap(ind) }
        i += 1
        return flowOrScalar(t)
    }

    mutating func parseMap(_ ind: Int) -> YNode {
        var pairs: [(String, YNode)] = []
        while let c = nextContent(), c == ind, !isDash(content(i)), let (k, rest) = splitKey(content(i)) {
            i += 1
            pairs.append((k, value(rest, parent: ind)))
        }
        return .map(pairs)
    }

    mutating func value(_ rest: String, parent ind: Int) -> YNode {
        if rest.isEmpty {
            guard let c = nextContent() else { return .scalar(nil) }
            if c > ind { return parseNode(min: c) }
            // A sequence may sit at its key's own indent.
            if c == ind, isDash(content(i)) { return parseSeq(ind) }
            return .scalar(nil)
        }
        if rest.hasPrefix("|") || rest.hasPrefix(">") { return .scalar(blockScalar(rest, parent: ind)) }
        return flowOrScalar(rest)
    }

    mutating func parseSeq(_ ind: Int) -> YNode {
        var items: [YNode] = []
        while let c = nextContent(), c == ind, isDash(content(i)) {
            let afterDash = lines[i].dropFirst(ind + 1)
            let spaces = afterDash.prefix { $0 == " " }.count
            let rest = String(content(i).dropFirst()).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty { i += 1; items.append(parseNode(min: ind + 1)); continue }
            if isDash(rest) || (!rest.hasPrefix("{") && !rest.hasPrefix("[") && splitKey(rest) != nil) {
                // Read the item as if the dash were a space: its keys line up with the ones below.
                lines[i] = String(repeating: " ", count: ind + 1 + spaces) + afterDash.dropFirst(spaces)
                items.append(parseNode(min: ind + 1 + spaces))
                continue
            }
            i += 1
            items.append(rest.hasPrefix("|") || rest.hasPrefix(">") ? .scalar(blockScalar(rest, parent: ind)) : flowOrScalar(rest))
        }
        return .seq(items)
    }

    /// `key: rest` or `key:`; the key unquoted. Nil when the text is not a mapping entry.
    func splitKey(_ t: String) -> (String, String)? {
        let chars = Array(t)
        guard let first = chars.first, first != "{", first != "[" else { return nil }
        var end = 0
        var key: String
        if first == "\"" || first == "'" {
            guard let (decoded, after) = quoted(chars, from: 0) else { return nil }
            key = decoded
            end = after
            while end < chars.count, chars[end] == " " { end += 1 }
            guard end < chars.count, chars[end] == ":" else { return nil }
        } else {
            while end < chars.count, !(chars[end] == ":" && (end + 1 == chars.count || chars[end + 1] == " ")) { end += 1 }
            guard end < chars.count else { return nil }
            key = String(chars[0..<end]).trimmingCharacters(in: .whitespaces)
            if key.isEmpty { return nil }
        }
        guard end + 1 == chars.count || chars[end + 1] == " " else { return nil }
        return (key, String(chars[(end + 1)...]).trimmingCharacters(in: .whitespaces))
    }

    /// A flow collection (read across lines until it closes) or a scalar.
    mutating func flowOrScalar(_ t: String) -> YNode {
        guard t.hasPrefix("{") || t.hasPrefix("[") else { return .scalar(decodeScalar(t)) }
        var joined = t
        while true {
            var f = Flow(chars: Array(joined))
            if let node = f.parse() { return node }
            guard i < lines.count else { return .scalar(t) }
            joined += " " + content(i)
            i += 1
        }
    }

    /// The lines of a `|` or `>` scalar below the current key, dedented; `>` folds lines into spaces and keeps blank-line breaks.
    mutating func blockScalar(_ header: String, parent ind: Int) -> String {
        var block: [String] = []
        while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).isEmpty || Self.indent(lines[i]) > ind {
            block.append(lines[i]); i += 1
        }
        let digit = header.dropFirst().first(where: \.isNumber).flatMap { Int(String($0)) }
        let base = digit.map { ind + $0 } ?? block.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(Self.indent).min() ?? 0
        let body = block.map { $0.trimmingCharacters(in: .whitespaces).isEmpty ? "" : String($0.dropFirst(min(base, Self.indent($0)))) }
        guard header.hasPrefix(">") else { return body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
        var out = ""
        var blanks = 0
        var prevMore = false
        for line in body {
            if line.isEmpty { blanks += 1; continue }
            let more = line.first == " "
            if out.isEmpty {
                out = line
            } else if blanks == 0 {
                out += (more || prevMore ? "\n" : " ") + line
            } else {
                out += String(repeating: "\n", count: more || prevMore ? blanks + 1 : blanks) + line
            }
            prevMore = more
            blanks = 0
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A `#` that starts a comment: at the start or after a space, outside quotes.
private func stripComment(_ s: String) -> String {
    let chars = Array(s)
    var quote: Character?
    var n = 0
    while n < chars.count {
        let c = chars[n]
        if let q = quote {
            if q == "\"", c == "\\" { n += 2; continue }
            if c == q {
                if q == "'", n + 1 < chars.count, chars[n + 1] == "'" { n += 2; continue }
                quote = nil
            }
        } else if c == "#", n == 0 || chars[n - 1] == " " || chars[n - 1] == "\t" {
            return String(chars[0..<n])
        } else if c == "\"" || c == "'", n == 0 || " :,[{-".contains(chars[n - 1]) {
            quote = c
        }
        n += 1
    }
    return s
}

/// A quoted scalar starting at `from`: its decoded text and the index after the closing quote.
private func quoted(_ chars: [Character], from: Int) -> (String, Int)? {
    let q = chars[from]
    var out = ""
    var n = from + 1
    while n < chars.count {
        let c = chars[n]
        if q == "'" {
            if c == "'" {
                if n + 1 < chars.count, chars[n + 1] == "'" { out.append("'"); n += 2; continue }
                return (out, n + 1)
            }
        } else {
            if c == "\\", n + 1 < chars.count {
                let e = chars[n + 1]
                switch e {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "\"", "\\", "/": out.append(e)
                default: out.append("\\"); out.append(e)
                }
                n += 2; continue
            }
            if c == "\"" { return (out, n + 1) }
        }
        out.append(c)
        n += 1
    }
    return nil
}

/// A whole-line scalar: quotes decoded, `null` and `~` as nothing.
private func decodeScalar(_ t: String) -> String? {
    let s = t.trimmingCharacters(in: .whitespaces)
    if let first = s.first, first == "\"" || first == "'", let (text, _) = quoted(Array(s), from: 0) { return text }
    if s.isEmpty || s == "~" || s == "null" { return nil }
    return s
}

/// A flow collection on one (joined) line.
private struct Flow {
    let chars: [Character]
    var p = 0

    /// The node when the text is one complete collection, else nil.
    mutating func parse() -> YNode? {
        guard let node = value(stops: []) else { return nil }
        skip()
        return p == chars.count ? node : nil
    }

    mutating func skip() { while p < chars.count, chars[p] == " " || chars[p] == "\t" { p += 1 } }

    mutating func value(stops: Set<Character>) -> YNode? {
        skip()
        guard p < chars.count else { return nil }
        switch chars[p] {
        case "{":
            p += 1
            var pairs: [(String, YNode)] = []
            while true {
                skip()
                guard p < chars.count else { return nil }
                if chars[p] == "}" { p += 1; return .map(pairs) }
                guard let k = scalar(stops: [",", "}"], key: true) else { return nil }
                skip()
                var v = YNode.scalar(nil)
                if p < chars.count, chars[p] == ":" {
                    p += 1
                    guard let parsed = value(stops: [",", "}"]) else { return nil }
                    v = parsed
                }
                pairs.append((k ?? "", v))
                skip()
                guard p < chars.count else { return nil }
                if chars[p] == "," { p += 1; continue }
                if chars[p] == "}" { p += 1; return .map(pairs) }
                return nil
            }
        case "[":
            p += 1
            var items: [YNode] = []
            while true {
                skip()
                guard p < chars.count else { return nil }
                if chars[p] == "]" { p += 1; return .seq(items) }
                guard let v = value(stops: [",", "]"]) else { return nil }
                items.append(v)
                skip()
                guard p < chars.count else { return nil }
                if chars[p] == "," { p += 1; continue }
                if chars[p] == "]" { p += 1; return .seq(items) }
                return nil
            }
        default:
            guard let s = scalar(stops: stops, key: false) else { return nil }
            return .scalar(s)
        }
    }

    /// A quoted or plain scalar; a plain key also stops at `: `. Returns nil on a broken quote, `.some(nil)` for `null`.
    mutating func scalar(stops: Set<Character>, key: Bool) -> String?? {
        skip()
        if p < chars.count, chars[p] == "\"" || chars[p] == "'" {
            guard let (text, after) = quoted(chars, from: p) else { return nil }
            p = after
            return .some(text)
        }
        let start = p
        while p < chars.count, !stops.contains(chars[p]) {
            if key, chars[p] == ":", p + 1 == chars.count || " ,}".contains(chars[p + 1]) { break }
            p += 1
        }
        return .some(decodeScalar(String(chars[start..<p])))
    }
}
