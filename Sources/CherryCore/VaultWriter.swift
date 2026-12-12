import Foundation

// Step 8, Part B (R142–R144): writing an event into a vault folder. Read, change only the app's part, then replace the file
// atomically, but only if nobody changed it since the read (Obsidian, Sergio, an agent): otherwise read again, up to 3 times.
// Nothing is ever deleted or renamed. On the Mac the app passes a file system that wraps these calls in NSFileCoordinator.

/// A note as read: its text and what identifies this version of it.
public struct VaultFile: Equatable, Sendable {
    public var text: String
    public var modified: Date?
    public var size: Int
    public init(text: String, modified: Date?, size: Int) { self.text = text; self.modified = modified; self.size = size }
}

public protocol VaultFileSystem: Sendable {
    /// Nil when the file does not exist.
    func read(_ url: URL) throws -> VaultFile?
    /// Writes atomically. False, writing nothing, when the file is no longer `expecting` (nil: it must not exist).
    func replace(_ url: URL, with text: String, expecting: VaultFile?) throws -> Bool
    func createFolder(_ url: URL) throws
}

public enum VaultWriteError: Error, Equatable, CustomStringConvertible {
    case keptChanging(String)
    case noCardNote(String)
    case notEmpty(String)
    case outsideVault(String)
    public var description: String {
        switch self {
        case .keptChanging(let p): "\(p) kept changing while Cherry Flow wrote it; it will try again."
        case .noCardNote(let c): "No note for \(c) yet; its digest waits for it."
        case .notEmpty(let p): "\(p) already holds notes, so the old vault is not copied over it."
        case .outsideVault(let p): "\(p) is not a path inside the vault, so it was not written."
        }
    }
}

/// Plain files: what Linux and the tests use, and what the Mac's coordinated version calls inside its coordination blocks.
public struct LocalVaultFiles: VaultFileSystem {
    public init() {}
    public func read(_ url: URL) throws -> VaultFile? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return VaultFile(text: String(decoding: data, as: UTF8.self), modified: attrs?[.modificationDate] as? Date, size: data.count)
    }
    public func replace(_ url: URL, with text: String, expecting: VaultFile?) throws -> Bool {
        let now = try read(url)
        guard now?.text == expecting?.text, now?.size == expecting?.size, now?.modified == expecting?.modified else { return false }
        try createFolder(url.deletingLastPathComponent())
        try Data(text.utf8).write(to: url, options: .atomic)
        return true
    }
    public func createFolder(_ url: URL) throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
}

public struct VaultApplyResult: Equatable, Sendable {
    /// Paths relative to the vault, in the order they were written.
    public var written: [String] = []
    public var warnings: [String] = []
}

/// Changes one note: `change` gets the text as it is (nil if absent) and returns the new text, or nil for "leave it".
/// True when the file changed.
private func edit(_ path: String, in vault: URL, fs: any VaultFileSystem, _ change: (String?) throws -> String?) throws -> Bool {
    let url = vault.appendingPathComponent(path)
    for _ in 0..<3 {
        let before = try fs.read(url)
        guard let next = try change(before?.text), next != before?.text else { return false }
        if try fs.replace(url, with: next, expecting: before) { return true }
    }
    throw VaultWriteError.keptChanging(path)
}

private let gitignore = ".obsidian/workspace.json\n.obsidian/workspaces.json\n.DS_Store\n"

/// Makes sure the vault has its folders, INDEX.md with the app's block, .gitignore and the decisions log. Returns what it wrote;
/// an existing INDEX.md keeps its text and gains the block at its end.
@discardableResult public func createVault(at vault: URL, project: String, fs: any VaultFileSystem) throws -> [String] {
    for folder in ["", "Cards", "Features"] { try fs.createFolder(vault.appendingPathComponent(folder, isDirectory: true)) }
    var out: [String] = []
    if try edit("INDEX.md", in: vault, fs: fs, { old in
        let text = old ?? "# \(project)\n\nThe project's notes. Cherry Flow keeps the block below up to date; the rest is yours.\n"
        return blockContent(in: text, name: "index") == nil ? replaceBlock(in: text, name: "index", with: "").text : nil
    }) { out.append("INDEX.md") }
    if try edit(".gitignore", in: vault, fs: fs, { old in
        guard let old else { return gitignore }
        let missing = gitignore.split(separator: "\n").filter { line in !old.split(separator: "\n").contains(line) }
        return missing.isEmpty ? nil : old + (old.hasSuffix("\n") || old.isEmpty ? "" : "\n") + missing.joined(separator: "\n") + "\n"
    }) { out.append(".gitignore") }
    if try edit("Decisions log.md", in: vault, fs: fs, { $0 == nil ? "# Decisions log\n\nAnswers, locks, stage approvals and merges, newest last. Cherry Flow only appends here.\n\n" : nil }) {
        out.append("Decisions log.md")
    }
    return out
}

/// Writes one event's changes. Throws when a note kept changing or a digest has no card note yet, so the journal retries it.
public func applyVaultEvent(_ e: VaultEvent, vault: URL, fs: any VaultFileSystem, on day: Date) throws -> VaultApplyResult {
    var r = VaultApplyResult()
    func note(_ path: String, _ changed: Bool) { if changed, !r.written.contains(path) { r.written.append(path) } }
    for change in e.changes {
        switch change {
        case .card(var f):
            let p = cardNotePath(f.id)
            note(p, try edit(p, in: vault, fs: fs) { old in
                // A new note whose feature has no deliverable takes the language of the feature note in this same vault.
                if old == nil, f.language == nil, let feature = f.feature {
                    let featureText = try fs.read(vault.appendingPathComponent(featureNotePath(feature)))?.text
                    f.language = featureLanguage(name: feature, deliverables: [], existingFeatureNote: featureText)
                }
                let new = cardNote(existing: old, facts: f, on: day)
                // Only the date moved: leave the note as it is.
                return old.map { sameButDate($0, new) } == true ? nil : new
            })
        case .feature(let f):
            let p = featureNotePath(f.name)
            note(p, try edit(p, in: vault, fs: fs) { old in
                let new = featureNote(existing: old, facts: f, on: day)
                return old.map { sameButDate($0, new) } == true ? nil : new
            })
        case .log(let line, let id):
            note("Decisions log.md", try edit("Decisions log.md", in: vault, fs: fs) { old in appendLogLine(to: old ?? "# Decisions log\n\n", line: line, id: id) })
        case .index(let features, let done):
            note("INDEX.md", try edit("INDEX.md", in: vault, fs: fs) { old in
                let out = replaceBlock(in: old ?? "# \(e.project)\n", name: "index", with: indexBlock(features: features, doneCards: done))
                if out.appended, old != nil { r.warnings.append("INDEX.md had no usable Cherry Flow block; a new one was added at the end.") }
                return out.text
            })
        case .digest(let card, let text):
            let p = cardNotePath(card)
            guard try fs.read(vault.appendingPathComponent(p)) != nil else { throw VaultWriteError.noCardNote(card) }
            note(p, try edit(p, in: vault, fs: fs) { old in
                let out = replaceBlock(in: old ?? "", name: "digest", with: text.trimmingCharacters(in: .whitespacesAndNewlines))
                if out.appended { r.warnings.append("\(p) had no digest block; a new one was added at the end.") }
                return out.text
            })
        case .note(let path, let text):
            // Only a relative path inside the vault: no absolute path, no `..`, and the standardized file must stay inside.
            let inside = vault.appendingPathComponent(path).standardizedFileURL.path, root = vault.standardizedFileURL.path
            guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.split(separator: "/").contains(".."), inside.hasPrefix(root + "/") else {
                throw VaultWriteError.outsideVault(path)
            }
            note(path, try edit(path, in: vault, fs: fs) { old in old == nil ? text : nil })
        }
    }
    return r
}

/// Equal once the `updated:` line is ignored.
private func sameButDate(_ a: String, _ b: String) -> Bool {
    func strip(_ s: String) -> String { s.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("updated: ") }.joined(separator: "\n") }
    return strip(a) == strip(b)
}
