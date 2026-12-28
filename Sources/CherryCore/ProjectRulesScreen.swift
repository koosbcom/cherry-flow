import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-410: everything the Rules… screen decides and writes. The view only draws this state.

public struct ProjectRulesScreen: Sendable {
    public let project: String
    /// The rules file; in the app `projectRulesURL(home:)`.
    public let url: URL
    public var release = false
    public var autoMerge = false
    public var autoMergeFeature = false
    public var refactor = false
    public var lint = false
    /// CF-642: the Operator answers technical decisions on this project's cards; off until turned on here.
    public var `operator` = false
    public var text = ""
    /// What went wrong with the last save, for the screen.
    public private(set) var problem: String?
    /// The project's rules as last read from or written to the file; nil means none.
    private var saved: ProjectRules?

    public init(project: String, url: URL) {
        self.project = project
        self.url = url
    }

    /// Reads the project's rules. A project without rules opens with all rules off and no text.
    /// An unreadable file opens empty with a problem; Save then refuses to overwrite it.
    public mutating func load() {
        do {
            saved = try readProjectRules(url: url)[project]
            problem = nil
        } catch {
            saved = nil
            problem = coreText("The rules could not be read: %@", table: "ProjectRules", reason(error))
        }
        show(saved)
    }

    /// The draft takes what `rules` holds; nil means all rules off and no text.
    private mutating func show(_ rules: ProjectRules?) {
        release = rules?.release ?? false
        autoMerge = rules?.autoMerge ?? false
        autoMergeFeature = rules?.autoMergeFeature ?? false
        refactor = rules?.refactor ?? false
        lint = rules?.lint ?? false
        `operator` = rules?.operator ?? false
        text = rules?.text ?? ""
    }

    /// "N / 2000", counting the trimmed text as the limit does.
    public var count: String {
        "\(text.trimmingCharacters(in: .whitespacesAndNewlines).count) / \(projectRulesLimit)"
    }

    public var blocking: [String] { projectRulesProblems(text).blocking }
    public var warnings: [String] { projectRulesProblems(text).warnings }

    /// Off when something blocks the text or nothing differs from the saved rules.
    public var canSave: Bool {
        let base = saved ?? ProjectRules()
        return blocking.isEmpty && (release != base.release || autoMerge != base.autoMerge || refactor != base.refactor
            || autoMergeFeature != base.autoMergeFeature || lint != base.lint
            || `operator` != base.operator || text != base.text)
    }

    /// Writes this project's rules only; other projects in the file are read again and kept. A rule turned on stamps its
    /// `…Since = now`, staying on keeps the old date, turning it off clears it. A failed write becomes `problem`.
    public mutating func save(now: Date) {
        guard canSave else { return }
        var written: ProjectRules?
        do {
            try changeProjectRules(url: url, missingFile: .create) { book in
                let before = book[project]
                var rules = before ?? ProjectRules()
                rules.setRelease(release, now: now)
                rules.setAutoMerge(autoMerge, now: now)
                rules.setAutoMergeFeature(autoMergeFeature, now: now)
                rules.setRefactor(refactor, now: now)
                rules.setLint(lint, now: now)
                rules.setOperator(`operator`, now: now)
                rules.text = text
                if rules.isEmpty, before?.operator == true {
                    // CF-642 F1: turning the Operator off is written as `operator: false`, even when nothing else is left,
                    // so the dispatcher reads it off instead of finding the project gone.
                    book.rules[project] = rules
                } else {
                    book[project] = rules
                }
                written = book[project]
            }
        } catch {
            problem = rulesProblem(error)
            return
        }
        // The draft shows what the file now holds: blank text deletes the rules, leaving nothing to save.
        saved = written
        show(written)
        problem = nil
    }
}

private func rulesProblem(_ error: Error) -> String {
    coreText("The rules could not be saved: %@", table: "ProjectRules", reason(error))
}

private func reason(_ error: Error) -> String {
    (error as? ProjectRulesFileError)?.description ?? error.localizedDescription
}

/// After a project is renamed: its rules follow the new name. No file: nothing to do. An unreadable file throws.
public func moveProjectRules(url: URL, from old: String, to new: String) throws {
    try changeProjectRules(url: url, missingFile: .skip) { $0 = $0.renamed(from: old, to: new) }
}

/// After a project is deleted: its rules leave the file. No file: nothing to do. An unreadable file throws.
public func dropProjectRules(url: URL, project: String) throws {
    try changeProjectRules(url: url, missingFile: .skip) { $0 = $0.removed(project) }
}

public enum ProjectRulesFileError: Error, CustomStringConvertible {
    case unreadable(String)
    case cannotLock(String)

    public var description: String {
        switch self {
        case .unreadable(let path): coreText("%@ could not be read; it was left as it is", table: "ProjectRules", path)
        case .cannotLock(let path): coreText("%@ could not be locked", table: "ProjectRules", path)
        }
    }
}

/// The book in the file. Missing file: no rules. A file that cannot be read or decoded throws, unlike
/// `ProjectRulesBook.load`, so a write never replaces rules it could not see (CF-410 F1).
func readProjectRules(url: URL) throws -> ProjectRulesBook {
    if try rulesFileMissing(url) { return ProjectRulesBook() }
    guard let data = try? Data(contentsOf: url),
          let rules = try? JSONDecoder().decode([String: ProjectRules].self, from: data)
    else { throw ProjectRulesFileError.unreadable(url.lastPathComponent) }
    return ProjectRulesBook(rules: rules)
}

/// True only when the file does not exist. Any other failure to look (a folder without search permission, say) throws,
/// so it is never taken for "no rules" (CF-410 F1). A symlink counts as present even when its target is gone.
func rulesFileMissing(_ url: URL) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) == 0 { return false }
    if errno == ENOENT { return true }
    throw ProjectRulesFileError.unreadable(url.lastPathComponent)
}

enum MissingRulesFile { case create, skip }

/// Read, change and write under an exclusive flock on `<file>.lock`, so writers in other threads or processes never
/// drop each other's projects (CF-410 F3). Writes only when the book changed.
func changeProjectRules(url: URL, missingFile: MissingRulesFile, _ change: (inout ProjectRulesBook) -> Void) throws {
    if missingFile == .skip, try rulesFileMissing(url) { return }
    let folder = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let lockPath = folder.appendingPathComponent(url.lastPathComponent + ".lock").path
    let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { throw ProjectRulesFileError.cannotLock(lockPath) }
    defer { _ = close(fd) } // closing drops the lock
    var locked = flock(fd, LOCK_EX)
    while locked != 0 && errno == EINTR { locked = flock(fd, LOCK_EX) }
    guard locked == 0 else { throw ProjectRulesFileError.cannotLock(lockPath) }

    if missingFile == .skip, try rulesFileMissing(url) { return }
    let before = try readProjectRules(url: url)
    var after = before
    change(&after)
    guard after != before else { return }
    try after.save(url: url)
}
