import Foundation

// Step 8, Part B (R145): a project's old vault is copied once into its managed vault, then left alone ("frozen": Cherry Flow and
// the vault skills stop using it; nothing is written to it). Which old vault belongs to which project comes from `imports.json`
// at the vault root, written by the step-8 kit, so no real path or name lives in the code.

/// `{"Project": "~/path/to/old vault"}` → project → folder.
public func vaultImportMap(_ data: Data, home: URL) throws -> [String: URL] {
    let raw = try JSONDecoder().decode([String: String].self, from: data)
    return raw.mapValues { p in
        p == "~" ? home : p.hasPrefix("~/") ? home.appendingPathComponent(String(p.dropFirst(2))) : URL(fileURLWithPath: p)
    }
}

/// Imports still to do for projects the app knows, sorted by project.
public func pendingImports(_ map: [String: URL], done: Set<String>, known: Set<String>) -> [(project: String, from: URL)] {
    map.filter { known.contains($0.key) && !done.contains($0.key) }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
}

/// Copies every file of `old` into `new` (created), `.obsidian/` included, `.git` and `.DS_Store` never. Refuses a `new` that
/// already holds notes. Returns the number of files copied. Reads only from `old`.
@discardableResult public func importVault(from old: URL, into new: URL) throws -> Int {
    let fm = FileManager.default
    if let there = try? fm.contentsOfDirectory(atPath: new.path), there.contains(where: { $0 != ".DS_Store" }) {
        throw VaultWriteError.notEmpty(new.lastPathComponent)
    }
    try fm.createDirectory(at: new, withIntermediateDirectories: true)
    var copied = 0
    for rel in try fm.subpathsOfDirectory(atPath: old.path).sorted() {
        let parts = rel.split(separator: "/")
        if parts.first == ".git" || parts.last == ".DS_Store" { continue }
        var isDir: ObjCBool = false
        let src = old.appendingPathComponent(rel)
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else { continue }
        let dst = new.appendingPathComponent(rel)
        if isDir.boolValue { try fm.createDirectory(at: dst, withIntermediateDirectories: true); continue }
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: dst)
        copied += 1
    }
    return copied
}
