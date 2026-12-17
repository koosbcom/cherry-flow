import Foundation

// CF-410: everything the Rules… screen decides and writes. The view only draws this state.

public struct ProjectRulesScreen: Sendable {
    public let project: String
    /// The rules file; in the app `projectRulesURL(home:)`.
    public let url: URL
    public var release = false
    public var text = ""
    /// What went wrong with the last save, for the screen.
    public private(set) var problem: String?
    /// The project's rules as last read from or written to the file; nil means none.
    private var saved: ProjectRules?

    public init(project: String, url: URL) {
        self.project = project
        self.url = url
    }

    /// Reads the project's rules. A project without rules opens with release off and no text.
    public mutating func load() {
        saved = ProjectRulesBook.load(url: url)[project]
        release = saved?.release ?? false
        text = saved?.text ?? ""
        problem = nil
    }

    /// "N / 2000", counting the trimmed text as the limit does.
    public var count: String {
        "\(text.trimmingCharacters(in: .whitespacesAndNewlines).count) / \(projectRulesLimit)"
    }

    public var blocking: [String] { projectRulesProblems(text).blocking }
    public var warnings: [String] { projectRulesProblems(text).warnings }

    /// Off when something blocks the text or nothing differs from the saved rules.
    public var canSave: Bool {
        blocking.isEmpty && (release != (saved?.release ?? false) || text != (saved?.text ?? ""))
    }

    /// Writes this project's rules only; other projects in the file are read again and kept. Release turned on stamps
    /// `releaseSince = now`, staying on keeps the old date, turning it off clears it. A failed write becomes `problem`.
    public mutating func save(now: Date) {
        guard canSave else { return }
        var book = ProjectRulesBook.load(url: url)
        var rules = book[project] ?? ProjectRules()
        rules.setRelease(release, now: now)
        rules.text = text
        book[project] = rules
        do {
            try book.save(url: url)
        } catch {
            problem = coreText("The rules could not be saved: %@", table: "ProjectRules", error.localizedDescription)
            return
        }
        saved = book[project]
        problem = nil
    }
}

/// After a project is renamed: its rules follow the new name. No file: nothing to do.
public func moveProjectRules(url: URL, from old: String, to new: String) throws {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    let book = ProjectRulesBook.load(url: url)
    let moved = book.renamed(from: old, to: new)
    guard moved != book else { return }
    try moved.save(url: url)
}

/// After a project is deleted: its rules leave the file. No file: nothing to do.
public func dropProjectRules(url: URL, project: String) throws {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    let book = ProjectRulesBook.load(url: url)
    let dropped = book.removed(project)
    guard dropped != book else { return }
    try dropped.save(url: url)
}
