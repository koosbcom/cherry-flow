import Foundation

// Blast radius and door of a PR. Radius is reach (kinds of file changed and who imports them), not size.
// Door is how hard the merge is to take back, which depends on where the merge lands: a revert undoes code, not data.
// Every rating carries at least one plain reason, small and two-way included.

// A first guess, to be tuned later from the risk-log in a separate card.
let largeTotalImportersAbove = 30
let mediumTotalImportersMin = 6
let mediumDirectImportersAbove = 3
let largeTopFoldersAbove = 3
let mediumTopFoldersMin = 2
let minNameSearchLength = 4

// MARK: - Importers

private let jsExtensions = ["ts", "tsx", "js", "jsx", "mjs", "cjs"]
private let pyExtensions = ["py"]
/// Folders that hold installed or generated code, never the repo's own importers.
private let skippedFolders: Set<String> = ["node_modules", "__pycache__", "venv", "bower_components"]

/// `from '…'` (import and export), `require('…')`, `import('…')` and the bare `import '…'`.
private let jsImportPattern = try! NSRegularExpression(
    pattern: #"(?:\bfrom|\brequire\s*\(|\bimport\s*\(|\bimport)\s*['"]([^'"\n]+)['"]"#)
private let pyFromPattern = try! NSRegularExpression(pattern: #"^[ \t]*from[ \t]+(\.*[\w.]*)[ \t]+import[ \t]+\(?([^#\n]*)"#, options: [.anchorsMatchLines])
private let pyImportPattern = try! NSRegularExpression(pattern: #"^[ \t]*import[ \t]+([^#\n]+)"#, options: [.anchorsMatchLines])

private enum Family { case js, py }

private func family(of path: String) -> Family? {
    let ext = (path as NSString).pathExtension.lowercased()
    if jsExtensions.contains(ext) { return .js }
    if pyExtensions.contains(ext) { return .py }
    return nil
}

/// Who imports each changed runtime file. JS/TS and Python imports are resolved on disk into a graph
/// (direct importers and their transitive closure); other languages fall back to `git grep -lw <base name>`,
/// one level deep. A short base name or no repo folder gives `unknown`. Each source file is read once.
public func riskImporters(changedRuntime: [String], repoDir: URL?, runner: any CommandRunner) -> [String: ImporterCount] {
    var out: [String: ImporterCount] = [:]
    let unknown = ImporterCount(direct: 0, total: 0, method: .unknown)
    guard let repoDir else {
        for path in changedRuntime { out[path] = unknown }
        return out
    }

    let graphed = changedRuntime.filter { family(of: $0) != nil }
    if !graphed.isEmpty {
        let reverse = reverseImportIndex(repoDir: repoDir, alsoKnown: Set(graphed),
                                         families: Set(graphed.compactMap(family(of:))))
        for path in graphed {
            let direct = reverse[path] ?? []
            var seen: Set<String> = [path]
            var queue = Array(direct)
            while let next = queue.popLast() {
                guard seen.insert(next).inserted else { continue }
                queue.append(contentsOf: reverse[next] ?? [])
            }
            out[path] = ImporterCount(direct: direct.count, total: seen.count - 1, method: .graph)
        }
    }

    for path in changedRuntime where family(of: path) == nil {
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard name.count >= minNameSearchLength else { out[path] = unknown; continue }
        let r = runner.run(["git", "grep", "-l", "-w", "-F", "-e", name], in: repoDir)
        // git grep exits 1 when nothing matches; anything else is a failure.
        guard r.status == 0 || r.status == 1 else { out[path] = unknown; continue }
        let files = Set(r.out.split(separator: "\n").map(String.init).filter { !$0.isEmpty && $0 != path })
        out[path] = ImporterCount(direct: files.count, total: files.count, method: .approx)
    }
    return out
}

/// Imported file → the files that import it, for every JS/TS or Python file in the repo.
private func reverseImportIndex(repoDir: URL, alsoKnown: Set<String>, families: Set<Family>) -> [String: Set<String>] {
    let files = sourceFiles(repoDir: repoDir).filter { family(of: $0).map(families.contains) ?? false }
    let known = Set(files).union(alsoKnown)
    var reverse: [String: Set<String>] = [:]
    for file in files {
        guard let data = FileManager.default.contents(atPath: repoDir.appendingPathComponent(file).path) else { continue }
        let text = String(decoding: data, as: UTF8.self)
        let targets: Set<String>
        switch family(of: file) {
        case .js: targets = jsTargets(text, from: file, known: known)
        case .py: targets = pyTargets(text, from: file, known: known)
        case nil: continue
        }
        for target in targets where target != file { reverse[target, default: []].insert(file) }
    }
    return reverse
}

/// Repo-relative paths of every file, skipping hidden folders and installed packages.
private func sourceFiles(repoDir: URL) -> [String] {
    guard let e = FileManager.default.enumerator(at: repoDir, includingPropertiesForKeys: [.isDirectoryKey],
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
    let root = repoDir.standardizedFileURL.resolvingSymlinksInPath().pathComponents.count
    var out: [String] = []
    for case let url as URL in e {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDir {
            if skippedFolders.contains(url.lastPathComponent) { e.skipDescendants() }
            continue
        }
        guard family(of: url.path) != nil else { continue }
        let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard parts.count > root else { continue }
        out.append(parts[root...].joined(separator: "/"))
    }
    return out
}

private func matches(_ re: NSRegularExpression, in text: String) -> [[String]] {
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
        (1..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }
}

/// Joins and cleans a repo-relative path; nil when it climbs above the repo root.
private func normalize(_ path: String) -> String? {
    var parts: [String] = []
    for p in path.split(separator: "/", omittingEmptySubsequences: true) {
        switch p {
        case ".": continue
        case "..": if parts.isEmpty { return nil } else { parts.removeLast() }
        default: parts.append(String(p))
        }
    }
    return parts.joined(separator: "/")
}

private func directory(of file: String) -> String { (file as NSString).deletingLastPathComponent }

private func jsTargets(_ text: String, from file: String, known: Set<String>) -> Set<String> {
    var out: Set<String> = []
    for groups in matches(jsImportPattern, in: text) {
        let spec = groups[0]
        // Only relative specifiers point into the repo; bare ones are packages.
        guard spec.hasPrefix("./") || spec.hasPrefix("../") || spec == "." || spec == ".." else { continue }
        guard let base = normalize(directory(of: file) + "/" + spec) else { continue }
        if let hit = resolveJS(base, known: known) { out.insert(hit) }
    }
    return out
}

private func resolveJS(_ base: String, known: Set<String>) -> String? {
    if known.contains(base) { return base }
    for ext in jsExtensions where known.contains("\(base).\(ext)") { return "\(base).\(ext)" }
    let prefix = base.isEmpty ? "index" : "\(base)/index"
    for ext in jsExtensions where known.contains("\(prefix).\(ext)") { return "\(prefix).\(ext)" }
    // TypeScript ESM writes `./x.js` for a file that is `x.ts` on disk.
    let ext = (base as NSString).pathExtension
    if ["js", "mjs", "cjs", "jsx"].contains(ext) {
        let stem = (base as NSString).deletingPathExtension
        for ts in ["ts", "tsx", "mts", "cts"] where known.contains("\(stem).\(ts)") { return "\(stem).\(ts)" }
    }
    return nil
}

private func pyTargets(_ text: String, from file: String, known: Set<String>) -> Set<String> {
    var out: Set<String> = []
    for groups in matches(pyFromPattern, in: text) {
        let module = groups[0]
        let names = groups[1].split(separator: ",").compactMap { $0.split(separator: " ").first.map(String.init) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "() \t")) }.filter { !$0.isEmpty && $0 != "*" }
        guard let base = pyBase(module, from: file) else { continue }
        if let hit = resolvePy(base, known: known) { out.insert(hit) }
        // `from pkg import mod` may name a submodule.
        for name in names {
            if let hit = resolvePy(base.isEmpty ? name : "\(base)/\(name)", known: known) { out.insert(hit) }
        }
    }
    for groups in matches(pyImportPattern, in: text) {
        for item in groups[0].split(separator: ",") {
            guard let module = item.split(separator: " ").first.map(String.init), !module.isEmpty else { continue }
            if let base = pyBase(module, from: file), let hit = resolvePy(base, known: known) { out.insert(hit) }
        }
    }
    return out
}

/// `a.b` → `a/b`; `.x` and `..x` resolve against the importing file's package.
private func pyBase(_ module: String, from file: String) -> String? {
    let dots = module.prefix { $0 == "." }.count
    let rest = module.dropFirst(dots).replacingOccurrences(of: ".", with: "/")
    guard dots > 0 else { return rest.isEmpty ? nil : rest }
    var dir = directory(of: file)
    for _ in 1..<dots { dir = directory(of: dir) }
    return normalize(dir + "/" + rest)
}

private func resolvePy(_ base: String, known: Set<String>) -> String? {
    for root in ["", "src/"] {
        if known.contains("\(root)\(base).py") { return "\(root)\(base).py" }
        if known.contains("\(root)\(base)/__init__.py") { return "\(root)\(base)/__init__.py" }
    }
    return nil
}

// MARK: - Blast radius

private func kindLabel(_ k: FileKind) -> String {
    switch k {
    case .ci: return "CI"
    case .governance: return "governance"
    case .secrets: return "secrets"
    case .deps: return "dependencies"
    case .infra: return "infrastructure"
    case .build: return "build"
    case .migration: return "migration"
    case .schema: return "schema"
    case .test: return "tests"
    case .docs: return "docs"
    case .runtime: return "runtime"
    }
}

private func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

private func list(_ paths: [String]) -> String {
    let shown = paths.prefix(3).joined(separator: ", ")
    return paths.count > 3 ? "\(shown) and \(paths.count - 3) more" : shown
}

private func topFolder(_ path: String) -> String {
    let parts = path.split(separator: "/")
    return parts.count > 1 ? "\(parts[0])/" : "the repo root"
}

/// How far the change reaches, first match wins: large, then medium, then small.
public func blastRadius(signals: RiskSignals, importers: [String: ImporterCount]) -> Rated<Radius> {
    let kinds = signals.kinds.sorted { $0.key < $1.key }

    // Large: kinds that reach every build or deploy.
    let wide: [FileKind] = [.ci, .governance, .secrets, .deps, .infra, .build]
    for kind in wide {
        let paths = kinds.filter { $0.value == kind }.map(\.key)
        if !paths.isEmpty { return Rated(.large, why: ["large: changes \(list(paths)) (\(kindLabel(kind)))"]) }
    }
    let configs: [(String, (String) -> Bool)] = [
        ("project config", { ["tsconfig.json", "jsconfig.json"].contains(($0 as NSString).lastPathComponent) }),
        ("config folder", { $0.hasPrefix("config/") }),
        ("environment file", { ($0 as NSString).lastPathComponent.hasPrefix(".env") }),
    ]
    for (label, test) in configs {
        let paths = kinds.map(\.key).filter(test)
        if !paths.isEmpty { return Rated(.large, why: ["large: changes \(list(paths)) (\(label))"]) }
    }

    let runtime = kinds.filter { $0.value == .runtime }.map(\.key)
    let counted = importers.sorted { $0.key < $1.key }
    let direct = counted.reduce(0) { $0 + $1.value.direct }
    let total = counted.reduce(0) { $0 + $1.value.total }
    let approx = counted.contains { $0.value.method == .approx }
    let folders = Array(Set(runtime.map(topFolder))).sorted()
    let importerText = "\(direct) direct and \(total) total importer\(total == 1 ? "" : "s")\(approx ? " (approx, by name search)" : "")"

    if total > largeTotalImportersAbove { return Rated(.large, why: ["large: \(importerText), more than \(largeTotalImportersAbove)"]) }
    if folders.count > largeTopFoldersAbove {
        return Rated(.large, why: ["large: runtime files in \(folders.count) top-level folders (\(folders.joined(separator: ", ")))"])
    }

    // Medium.
    for kind in [FileKind.migration, .schema] {
        let paths = kinds.filter { $0.value == kind }.map(\.key)
        if !paths.isEmpty { return Rated(.medium, why: ["medium: changes \(list(paths)) (\(kindLabel(kind)))"]) }
    }
    if total >= mediumTotalImportersMin { return Rated(.medium, why: ["medium: \(importerText)"]) }
    if direct > mediumDirectImportersAbove {
        return Rated(.medium, why: ["medium: \(importerText), more than \(mediumDirectImportersAbove) direct"])
    }
    if folders.count >= mediumTopFoldersMin {
        return Rated(.medium, why: ["medium: runtime files in \(folders.count) top-level folders (\(folders.joined(separator: ", ")))"])
    }
    let unknown = counted.filter { $0.value.method == .unknown }.map(\.key)
    if !unknown.isEmpty { return Rated(.medium, why: ["medium: importers of \(list(unknown)) could not be counted"]) }

    // Small.
    if runtime.isEmpty {
        let present = Set(kinds.map(\.value))
        if present.isEmpty { return Rated(.small, why: ["small: no runtime file changed"]) }
        let labels = FileKind.allCases.filter(present.contains).map(kindLabel)
        return Rated(.small, why: ["small: only \(labels.joined(separator: " and ")) changed, no runtime file"])
    }
    return Rated(.small, why: ["small: \(plural(runtime.count, "runtime file")) in \(folders.joined(separator: ", ")), \(importerText)"])
}

// MARK: - Door

/// How hard the merge is to take back. Data-deleting and release changes are one-way only when the merge reaches prod.
public func door(signals: RiskSignals, mergeReaches: MergeReach) -> Rated<Door> {
    let kinds = signals.kinds.sorted { $0.key < $1.key }
    let paths: (FileKind) -> [String] = { k in kinds.filter { $0.value == k }.map(\.key) }

    let oneWay: [(String, [String])] = [
        ("data-deleting SQL", signals.destructiveSql),
        ("removed resource", signals.removedResource),
        ("release version", signals.releaseVersion),
    ].filter { !$0.1.isEmpty }
    if !oneWay.isEmpty {
        if mergeReaches == .prod {
            return Rated(.oneWay, why: oneWay.map { "one-way: \($0.0) (\(list($0.1))) reaches prod; a revert undoes code, not data" })
        }
        return Rated(.hardToUndo, why: oneWay.map {
            "hard-to-undo: \($0.0) (\(list($0.1))), but the merge reaches \(mergeReaches.rawValue) only"
        })
    }

    let hard: [(String, [String])] = [
        ("migration", paths(.migration)),
        ("renaming SQL", signals.renameSql),
        ("removed key", signals.removedKey),
        ("dependency change", paths(.deps)),
        ("infra change", paths(.infra)),
        ("schema removal", signals.schemaRemovals),
    ].filter { !$0.1.isEmpty }
    if !hard.isEmpty {
        return Rated(.hardToUndo, why: hard.map { "hard-to-undo: \($0.0) (\(list($0.1))); a revert undoes code, not data" })
    }
    return Rated(.twoWay, why: ["two-way: no migration, schema, dependency, infra, release or data-deleting change found; a revert undoes it"])
}
