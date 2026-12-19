import Foundation

// Reads a PR's file list and unified diff into RiskSignals, with no network and no model.
// Kinds come from the file list only, never from the PR's text: CI workflows and lockfiles are
// real supply-chain targets, so they block auto-merge whatever the PR says about them.

/// Test paths used when the config gives none.
public let defaultRiskTestPaths = [
    #"(^|/)(tests?|__tests__|spec|specs)/"#, #"\.(test|spec)\.[cm]?[jt]sx?$"#, #"Tests?\.swift$"#,
    #"_test\.(go|py|rb)$"#, #"(^|/)test_[^/]*\.py$"#, #"_spec\.rb$"#,
]

private func regex(_ p: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) }

private func matches(_ text: String, _ re: NSRegularExpression?) -> Bool {
    guard let re else { return false }
    return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
}

private func compile(_ ps: [String]) -> [NSRegularExpression] { ps.compactMap(regex) }

private func anyMatch(_ text: String, _ res: [NSRegularExpression]) -> Bool { res.contains { matches(text, $0) } }

private let kindRules: [(FileKind, [NSRegularExpression])] = [
    (.ci, compile([#"^\.github/(workflows|actions)/"#, #"(^|/)action\.ya?ml$"#, #"\.gitlab-ci\.yml$"#])),
    (.governance, compile([#"(^|/)CODEOWNERS$"#, #"^\.github/(dependabot\.ya?ml|rulesets/)"#, #"(^|/)renovate\.json5?$"#, #"(^|/)(AGENTS|CLAUDE|GEMINI)\.md$"#])),
    (.secrets, compile([#"(^|/)\.env"#, #"(secret|credential|token|crypto|auth|permission|iam|session)[^/]*(/|$)"#])),
    (.deps, compile([#"(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|Package\.resolved|poetry\.lock|uv\.lock|Pipfile\.lock|go\.sum|Cargo\.lock|Gemfile\.lock)$"#,
                     #"(^|/)requirements[^/]*\.txt$"#])),
]

private let manifests = compile([#"(^|/)(package\.json|Package\.swift|pyproject\.toml)$"#])

private let laterRules: [(FileKind, [NSRegularExpression])] = [
    (.infra, compile([#"\.tf$"#, #"\.tfvars$"#, #"(^|/)Dockerfile"#, #"(^|/)docker-compose[^/]*\.ya?ml$"#, #"^(k8s|helm|deploy|infra)/"#, #"serverless\.ya?ml$"#])),
    (.migration, compile([#"(^|/)(migrations?|db/migrate|alembic/versions)/"#, #"\.sql$"#, #"schema\.prisma$"#])),
    (.build, compile([#"^scripts/(release|deploy|publish)"#, #"(^|/)Fastfile$"#])),
    (.schema, compile([#"openapi[^/]*\.(ya?ml|json)$"#, #"\.proto$"#, #"\.graphql$"#])),
]

private let docRules = compile([#"\.md$"#, #"^docs/"#])

/// A changed manifest line that names a dependency or an install hook.
private let dependencyLine = compile([
    #""(dependencies|devDependencies|peerDependencies|optionalDependencies|bundledDependencies|resolutions|overrides)"\s*:"#,
    #""(preinstall|postinstall|prepare)"\s*:"#,
    // "name": "^1.2.3" and friends in package.json; "version" is the package's own and not a dependency.
    #"^\s*"(?!version")[^"]+"\s*:\s*"(\^|~|>=?|<=?|=)?\s*(\d|\*|latest|workspace:|npm:|git\+|git:|github:|file:|link:|https?://)"#,
    #"\.package\s*\("#, #"^\s*dependencies\s*[:=]"#, #"^\s*\[(project\.optional-dependencies|tool\.poetry\.[a-z.-]*dependencies|dependency-groups)"#,
    #"^\s*"[A-Za-z0-9_.\-\[\],]+\s*(==|>=|<=|~=|!=|>|<)"#,
    #"^\s*[A-Za-z0-9_.\-]+\s*=\s*(\{|"[\^~<>=*]*\s*\d)"#,
])

private func isTest(_ path: String, _ testRes: [NSRegularExpression]) -> Bool { anyMatch(path, testRes) }

private func testRegexes(_ testPaths: [String]) -> [NSRegularExpression] {
    compile(testPaths.isEmpty ? defaultRiskTestPaths : testPaths)
}

/// The kind of one changed file: the first rule that matches its repo-relative path, case-insensitive.
/// `addedRemoved` holds the file's added and removed lines (with or without the `+`/`-`), used only
/// to tell a dependency change in a manifest from any other change to it.
public func fileKind(path: String, testPaths: [String], addedRemoved: [String] = []) -> FileKind {
    kind(path: path, testRes: testRegexes(testPaths), addedRemoved: addedRemoved)
}

private func kind(path: String, testRes: [NSRegularExpression], addedRemoved: [String]) -> FileKind {
    for (k, res) in kindRules where anyMatch(path, res) { return k }
    if anyMatch(path, manifests) {
        let lines = addedRemoved.map { $0.hasPrefix("+") || $0.hasPrefix("-") ? String($0.dropFirst()) : $0 }
        if lines.contains(where: { anyMatch($0, dependencyLine) }) { return .deps }
    }
    for (k, res) in laterRules where anyMatch(path, res) { return k }
    if isTest(path, testRes) { return .test }
    if anyMatch(path, docRules) { return .docs }
    return .runtime
}

/// One file's part of a unified diff.
struct DiffFile {
    var path: String
    var deleted = false
    var added: [String] = []
    var removed: [String] = []
}

/// Splits a unified diff (as `gh pr diff` prints it) into files with their added and removed lines.
func parseUnifiedDiff(_ diff: String) -> [DiffFile] {
    var out: [DiffFile] = []
    var inHunk = false
    func headerPath(_ line: String) -> String {
        // "diff --git a/x b/x": take the b/ side.
        guard let r = line.range(of: " b/", options: .backwards) else { return "" }
        return String(line[r.upperBound...])
    }
    for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
        if line.hasPrefix("diff --git ") {
            out.append(DiffFile(path: headerPath(line)))
            inHunk = false
            continue
        }
        guard !out.isEmpty else { continue }
        if line.hasPrefix("@@") { inHunk = true; continue }
        if !inHunk {
            if line.hasPrefix("deleted file mode") || line == "+++ /dev/null" { out[out.count - 1].deleted = true }
            else if line.hasPrefix("+++ b/") { out[out.count - 1].path = String(line.dropFirst(6)) }
            else if line.hasPrefix("--- a/"), out[out.count - 1].path.isEmpty { out[out.count - 1].path = String(line.dropFirst(6)) }
            continue
        }
        if line.hasPrefix("+") { out[out.count - 1].added.append(String(line.dropFirst())) }
        else if line.hasPrefix("-") { out[out.count - 1].removed.append(String(line.dropFirst())) }
    }
    return out
}

private let destructiveRes = compile([
    #"\bDROP\s+(TABLE|COLUMN|SCHEMA|DATABASE)\b"#, #"\bTRUNCATE\s+(TABLE\s+)?[\w"`\[]"#,
    #"\bALTER\s+TABLE\b.*\bDROP\b"#, #"\bALTER\s+COLUMN\b.*\bTYPE\b"#,
])
private let deleteFrom = regex(#"\bDELETE\s+FROM\b"#)
private let whereClause = regex(#"\bWHERE\b"#)
private let renameRe = regex(#"\bALTER\s+TABLE\b.*\bRENAME\b"#)

private let skipMarkers = [".skip(", ".only(", "xit(", "xdescribe(", "@pytest.mark.skip", "@pytest.mark.xfail", "XCTSkip", ".disabled("]
private func isAssertion(_ line: String) -> Bool {
    line.contains("expect(") || line.contains("assert") || line.contains("#expect") || line.contains("XCTAssert")
}

private let blockingSuppressions: [(String, NSRegularExpression?)] = [
    ("squawk-ignore", regex(#"squawk-ignore"#)), ("safety_assured", regex(#"safety_assured"#)), ("nosec", regex(#"\bnosec\b"#)),
    ("checkov:skip", regex(#"checkov:skip"#)), ("tfsec:ignore", regex(#"tfsec:ignore"#)), ("trivy:ignore", regex(#"trivy:ignore"#)),
]
private let listedSuppressions: [(String, NSRegularExpression?)] = [
    ("eslint-disable", regex(#"eslint-disable"#)), ("@ts-ignore", regex(#"@ts-ignore"#)),
    ("# noqa", regex(#"#\s*noqa\b"#)), ("swiftlint:disable", regex(#"swiftlint:disable"#)),
]

private let tfFile = regex(#"\.tf$"#)
private let envSample = regex(#"(^|/)\.env\.(example|sample)$"#)
private let versionLine = regex(#""version"\s*:"#)

private func appendOnce(_ list: inout [String], _ item: String) { if !list.contains(item) { list.append(item) } }

/// The risk signals of a PR: kinds from the file list, content findings from the unified diff,
/// and review effort as added plus removed lines outside tests (the dispatcher's scoreRisk count).
public func riskSignals(files: [String], diff: String, testPaths: [String]) -> RiskSignals {
    let testRes = testRegexes(testPaths)
    let parsed = parseUnifiedDiff(diff)
    var byPath: [String: DiffFile] = [:]
    for f in parsed where !f.path.isEmpty {
        if var seen = byPath[f.path] { seen.added += f.added; seen.removed += f.removed; seen.deleted = seen.deleted || f.deleted; byPath[f.path] = seen }
        else { byPath[f.path] = f }
    }
    var paths: [String] = []
    for p in files + parsed.map(\.path) where !p.isEmpty { appendOnce(&paths, p) }

    var s = RiskSignals()
    var nonTest = 0
    for path in paths {
        let f = byPath[path] ?? DiffFile(path: path)
        let k = kind(path: path, testRes: testRes, addedRemoved: f.added + f.removed)
        s.kinds[path] = k
        let test = isTest(path, testRes)
        if !test { nonTest += f.added.count + f.removed.count }

        for line in f.added {
            if anyMatch(line, destructiveRes) || (matches(line, deleteFrom) && !matches(line, whereClause)) { appendOnce(&s.destructiveSql, path) }
            if matches(line, renameRe) { appendOnce(&s.renameSql, path) }
            for (name, re) in blockingSuppressions where matches(line, re) { appendOnce(&s.suppressionBlock, "\(name): \(path)") }
            for (name, re) in listedSuppressions where matches(line, re) { appendOnce(&s.suppressionListed, "\(name): \(path)") }
        }

        if test {
            let skipped = f.added.contains { line in skipMarkers.contains { line.contains($0) } }
            let fewerAsserts = f.removed.filter(isAssertion).count > f.added.filter(isAssertion).count
            if f.deleted || skipped || fewerAsserts { appendOnce(&s.testWeakened, path) }
        }

        if matches(path, tfFile), f.removed.contains(where: { $0.contains("resource \"") || $0.contains("prevent_destroy") }) {
            appendOnce(&s.removedResource, path)
        }
        let changed = f.added + f.removed
        if (path == "package.json" && changed.contains { matches($0, versionLine) })
            || changed.contains(where: { $0.contains("MARKETING_VERSION") || $0.contains("CFBundleShortVersionString") }) {
            appendOnce(&s.releaseVersion, path)
        }
        let removedLines = f.removed.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if !removedLines.isEmpty, matches(path, envSample) || k == .schema { appendOnce(&s.removedKey, path) }
        if !removedLines.isEmpty, k == .schema { appendOnce(&s.schemaRemovals, path) }
    }

    for path in paths where s.kinds[path]?.isHardBlock == true { s.hardBlocks.append("\(s.kinds[path]!.rawValue): \(path)") }
    s.hardBlocks += s.destructiveSql.map { "destructiveSql: \($0)" }
    s.hardBlocks += s.renameSql.map { "renameSql: \($0)" }
    s.hardBlocks += s.testWeakened.map { "testWeakened: \($0)" }
    s.hardBlocks += s.suppressionBlock.map { "suppression: \($0)" }
    s.effort = DiffEffort(nonTestLines: nonTest, files: paths.count)
    return s
}
