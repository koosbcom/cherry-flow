import Foundation

/// Whether a repo has lint: the command that runs it and the CI check that reports it, when found.
/// `check` is what the done gate reads; a linter with no CI job has `check: nil`.
public enum RepoLint: Codable, Equatable, Sendable {
    case configured(command: String?, check: String?)
    case missing
}

/// Root config files that mean a linter is set up, in the order they are tried, with the command that runs it.
private let knownLinters: [(matches: @Sendable (String) -> Bool, command: String)] = [
    ({ $0 == ".swiftlint.yml" || $0 == ".swiftlint.yaml" }, "swiftlint"),
    ({ $0 == ".swift-format" }, "swift format lint --recursive ."),
    ({ $0.hasPrefix(".eslintrc") || $0.hasPrefix("eslint.config.") }, "npx eslint ."),
    ({ $0 == "biome.json" || $0 == "biome.jsonc" }, "npx biome lint ."),
    ({ $0.hasPrefix(".golangci.") }, "golangci-lint run"),
    ({ $0 == ".rubocop.yml" }, "rubocop"),
    ({ $0 == "ruff.toml" || $0 == ".ruff.toml" }, "ruff check ."),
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
       let scripts = o["scripts"] as? [String: Any], scripts["lint"] != nil {
        return .configured(command: "npm run lint", check: nil)
    }
    if let mk = makefile, makefileHasLintTarget(mk) { return .configured(command: "make lint", check: nil) }
    // Only files at the root: a config under scripts/ or a subfolder doesn't make the repo linted.
    let root = Set(paths.filter { !$0.contains("/") })
    for linter in knownLinters where root.contains(where: linter.matches) { return .configured(command: linter.command, check: nil) }
    if let py = pyproject, py.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[tool.ruff") }) {
        return .configured(command: "ruff check .", check: nil)
    }
    return .missing
}

/// Reads what `detectLint` needs from GitHub: the tree of `base`, then only the workflows, package.json, Makefile and
/// pyproject.toml the tree has, one gh call at a time. Any gh error gives nil.
public func readRepoLint(repo: String, base: String, runner: any CommandRunner) -> RepoLint? {
    let here = FileManager.default.temporaryDirectory
    let ref = base.addingPercentEncoding(withAllowedCharacters: refAllowed) ?? base
    let t = runner.run(["gh", "api", "repos/\(repo)/git/trees/\(ref)?recursive=1"], in: here)
    guard t.status == 0, let o = (try? JSONSerialization.jsonObject(with: Data(t.out.utf8))) as? [String: Any],
          let entries = o["tree"] as? [[String: Any]] else { return nil }
    let paths = entries.filter { $0["type"] as? String == "blob" }.compactMap { $0["path"] as? String }

    func read(_ path: String) -> String?? {
        let p = path.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? path
        let r = runner.run(["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/\(repo)/contents/\(p)?ref=\(ref)"], in: here)
        return r.status == 0 ? .some(r.out) : nil
    }
    let workflowPaths = paths.filter { p in
        guard p.hasPrefix(".github/workflows/") else { return false }
        let name = p.dropFirst(".github/workflows/".count)
        return !name.contains("/") && (name.hasSuffix(".yml") || name.hasSuffix(".yaml"))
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

// MARK: - Makefile

/// A rule line whose targets include `lint` (`lint:`, `lint test:`), not a variable (`lint := …`).
private func makefileHasLintTarget(_ text: String) -> Bool {
    text.split(separator: "\n", omittingEmptySubsequences: false).contains { line in
        guard let first = line.first, first != "\t", first != " ", first != "#", let colon = line.firstIndex(of: ":") else { return false }
        let after = line[line.index(after: colon)...]
        if after.hasPrefix("=") { return false }
        return line[..<colon].split(separator: " ").contains("lint")
    }
}

// MARK: - Workflows

/// The first job in one workflow whose id, name, or a step's name or `run:` mentions lint (any case).
/// Reads the YAML by indentation only, which is enough for the job and step layout GitHub Actions uses.
private func workflowLint(_ text: String) -> (check: String, command: String?)? {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    func indent(_ l: String) -> Int { l.prefix { $0 == " " }.count }
    func isContent(_ l: String) -> Bool { let t = l.trimmingCharacters(in: .whitespaces); return !t.isEmpty && !t.hasPrefix("#") }
    guard let jobsAt = lines.firstIndex(where: { indent($0) == 0 && $0.trimmingCharacters(in: .whitespaces).hasPrefix("jobs:") }) else { return nil }
    var i = jobsAt + 1
    while i < lines.count, !isContent(lines[i]) { i += 1 }
    guard i < lines.count, indent(lines[i]) > 0 else { return nil }
    let jobIndent = indent(lines[i])

    while i < lines.count {
        let line = lines[i]
        guard isContent(line) else { i += 1; continue }
        if indent(line) < jobIndent { break }
        guard indent(line) == jobIndent, let id = key(of: line) else { i += 1; continue }
        var end = i + 1
        while end < lines.count, !isContent(lines[end]) || indent(lines[end]) > jobIndent { end += 1 }
        let body = Array(lines[(i + 1)..<end])
        let keyIndent = body.first(where: isContent).map(indent) ?? jobIndent + 2
        let name = body.first { isContent($0) && indent($0) == keyIndent && key(of: $0) == "name" }.flatMap(value(of:))
        let check = name ?? id
        let step = steps(in: body).first { mentionsLint($0.name) || mentionsLint($0.run) }
        if mentionsLint(id) || mentionsLint(name) || step != nil { return (check, step?.run) }
        i = end
    }
    return nil
}

private func mentionsLint(_ s: String?) -> Bool { s?.lowercased().contains("lint") ?? false }

/// The `name:` and `run:` of each `- ` item in a job body; a block `run: |` is dedented and joined.
private func steps(in body: [String]) -> [(name: String?, run: String?)] {
    func indent(_ l: String) -> Int { l.prefix { $0 == " " }.count }
    var out: [(name: String?, run: String?)] = []
    var i = 0
    while i < body.count {
        let line = body[i]
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("- ") || trimmed == "-" else { i += 1; continue }
        let dash = indent(line)
        let keyIndent = dash + 2
        // The item's own lines, with the first written as if the dash were a space.
        var item = [String(repeating: " ", count: keyIndent) + trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)]
        var j = i + 1
        while j < body.count, body[j].trimmingCharacters(in: .whitespaces).isEmpty || indent(body[j]) > dash { item.append(body[j]); j += 1 }
        var name: String?, run: String?
        var k = 0
        while k < item.count {
            let l = item[k]
            guard indent(l) == keyIndent, let kname = key(of: l) else { k += 1; continue }
            if kname == "name" { name = value(of: l) }
            if kname == "run", let v = rawValue(of: l) {
                if v.hasPrefix("|") || v.hasPrefix(">") {
                    var block: [String] = []
                    k += 1
                    while k < item.count, item[k].trimmingCharacters(in: .whitespaces).isEmpty || indent(item[k]) > keyIndent {
                        block.append(item[k]); k += 1
                    }
                    let lead = block.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(indent).min() ?? 0
                    let text = block.map { String($0.dropFirst(min(lead, indent($0)))) }.joined(separator: v.hasPrefix(">") ? " " : "\n")
                    run = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    continue
                }
                run = value(of: l)
            }
            k += 1
        }
        out.append((name, run))
        i = j
    }
    return out
}

/// The key of a `key: value` or `key:` line, unquoted.
private func key(of line: String) -> String? {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard let colon = t.firstIndex(of: ":") else { return nil }
    let after = t[t.index(after: colon)...]
    guard after.isEmpty || after.first == " " else { return nil }
    let k = t[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    return k.isEmpty ? nil : k
}

/// What follows `key:`, trimmed, or nil when nothing does.
private func rawValue(of line: String) -> String? {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard let colon = t.firstIndex(of: ":") else { return nil }
    let v = t[t.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    return v.isEmpty ? nil : v
}

/// A plain scalar value: quotes removed, or a trailing ` # comment` dropped.
private func value(of line: String) -> String? {
    guard let v = rawValue(of: line) else { return nil }
    if let q = v.first, q == "\"" || q == "'", let close = v.dropFirst().firstIndex(of: q) {
        return String(v[v.index(after: v.startIndex)..<close])
    }
    let plain = v.range(of: " #").map { String(v[..<$0.lowerBound]) } ?? v
    let out = plain.trimmingCharacters(in: .whitespaces)
    return out.isEmpty ? nil : out
}
