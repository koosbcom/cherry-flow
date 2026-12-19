import Foundation

// CF-472: with the lint rule on, the app keeps how each repo of the project lints in `lint-repos.json` and makes one card
// per repo without lint (set one up) or with lint outside CI (put it in CI), once. The app re-reads on every refresh, so the
// book's `setupCard` and a `Lint setup: <repo>` line on the board both stop a second card.

/// `lint-repos.json`: `{"<owner/name, lowercased>": {"lint": …, "readAt": …, "setupCard": …}}`. The done gate reads it too.
public struct LintBook: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var lint: RepoLint
        /// When `readRepoLint` last classified the repo.
        public var readAt: Date
        /// The id of the card made to set up lint or put it in CI. Written right after the card is created.
        public var setupCard: String?
        public init(lint: RepoLint, readAt: Date, setupCard: String? = nil) {
            self.lint = lint; self.readAt = readAt; self.setupCard = setupCard
        }
    }

    public var entries: [String: Entry]

    public init(entries: [String: Entry] = [:]) { self.entries = entries }

    /// One entry per repo, whatever its case.
    public subscript(repo repo: String) -> Entry? {
        get { entries[repo.lowercased()] }
        set { entries[repo.lowercased()] = newValue }
    }

    public init(from decoder: any Decoder) throws { entries = try decoder.singleValueContainer().decode([String: Entry].self) }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(entries)
    }

    /// A missing or unreadable file means an empty book, never an error.
    public static func load(url: URL) -> LintBook {
        guard let data = try? Data(contentsOf: url), let book = try? bookDecoder.decode(LintBook.self, from: data) else { return LintBook() }
        return book
    }

    /// Writes the whole book atomically, creating the folder if needed.
    public func save(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bookEncoder.encode(self).write(to: url, options: .atomic)
    }
}

private let bookEncoder: JSONEncoder = {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    return e
}()
private let bookDecoder: JSONDecoder = {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
}()

/// The book's place, next to `project-rules.json`.
public func lintBookURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/lint-repos.json")
}

/// How long a repo's classification is trusted before it is read again.
public let lintReadEvery: TimeInterval = 24 * 3_600

/// The repos to classify again: those with no entry, or read more than 24 h before `now`. In the order given.
public func reposToRead(repos: [String], book: LintBook, now: Date) -> [String] {
    repos.filter { repo in
        guard let e = book[repo: repo] else { return true }
        return now.timeIntervalSince(e.readAt) > lintReadEvery
    }
}

/// One card to make for one repo.
public struct LintSetupJob: Equatable, Hashable, Sendable {
    public enum Kind: String, Sendable { case setup, ci }
    public var project: String
    public var repo: String
    /// `setup`: the repo has no lint. `ci`: it has a linter that no CI job runs.
    public var kind: Kind
    /// The repo's lint command, for a `ci` job, when `detectLint` found one.
    public var command: String?
    public init(project: String, repo: String, kind: Kind, command: String?) {
        self.project = project; self.repo = repo; self.kind = kind; self.command = command
    }
}

/// The repo on the desc's `Lint setup:` line, or nil.
public func lintSetupRepo(_ desc: String) -> String? {
    desc.firstMatch(of: /(?m)^[ \t]*Lint setup:[ \t]*(\S+)/).map { String($0.1) }
}

/// The cards a refresh should make: with the project's lint rule on, one `setup` job per read repo that is `.missing` and one
/// `ci` job per repo whose linter has no CI check, when the book has no `setupCard` for it and no board card has
/// `Lint setup: <repo>` (repos compared without case). A repo not read yet gets nothing; the rule off gives nothing.
public func dueLintSetups(project: String, repos: [String], book: LintBook, boardDescs: [String], rules: ProjectRules?) -> [LintSetupJob] {
    guard let rules, rules.lint else { return [] }
    let onBoard = Set(boardDescs.compactMap(lintSetupRepo).map { $0.lowercased() })
    var jobs: [LintSetupJob] = [], seen: Set<String> = []
    for repo in repos where seen.insert(repo.lowercased()).inserted {
        guard let e = book[repo: repo], e.setupCard == nil, !onBoard.contains(repo.lowercased()) else { continue }
        switch e.lint {
        case .missing: jobs.append(LintSetupJob(project: project, repo: repo, kind: .setup, command: nil))
        case .configured(let command, nil): jobs.append(LintSetupJob(project: project, repo: repo, kind: .ci, command: command))
        case .configured: continue
        }
    }
    return jobs
}

/// The name CherryAgent records as the card's author.
public let lintSetupAgentName = "lint rule"

/// The longest desc a new To Do card may have, as `toDoProblems` counts it.
public let lintSetupDescLimit = 8_000

/// The longest lint command the ci card quotes; a longer one is cut, so the desc always fits.
private let lintCommandLimit = 1_000

/// The card's title.
public func lintSetupCardTitle(job: LintSetupJob) -> String {
    switch job.kind {
    case .setup: "[\(job.project)] Set up lint in \(job.repo)"
    case .ci: "[\(job.project)] Run lint in CI for \(job.repo)"
    }
}

/// The card's contract, in English. It has no `Topic:` line, so the card stays standalone and joins no feature.
public func lintSetupCardDesc(job: LintSetupJob) -> String {
    var lines = [
        "Type: build",
        "Repo: \(job.repo)",
        "Lint setup: \(job.repo)",
        "Depends on: none",
        "Needs access: none",
        "",
        "## Goal",
    ]
    switch job.kind {
    case .setup:
        lines += [
            "Give \(job.repo) a linter, a lint command and a lint job in CI, so the project's lint rule can check every card.",
            "",
            "## Scope",
            "Add the most common linter for the repo's main language, with its usual config file at the root.",
            "Add one command named lint that runs it (a package script, a Makefile target or a script the README names).",
            "Add one CI job named lint that runs that command on every pull request.",
            "Change no code beyond what the linter requires to pass.",
            "",
            "## Acceptance criteria",
            "- The repo has the linter's config file at its root and a lint command that runs it.",
            "- CI has a job named lint that runs the lint command and passes on this PR.",
            "- Code changes are only the ones the linter requires; no behaviour change and every test still green.",
            "- Required checks green; PR merged.",
        ]
    case .ci:
        let command = job.command.map { cut($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0.isEmpty ? nil : $0 }
        // A multi-line `run:` goes in a code block; one line stays inline.
        let runs = command.map { $0.contains("\n") ? "Current lint command:\n```\n\($0)\n```" : "Current lint command: `\($0)`." }
            ?? "The repo's current lint command, as its README or AGENTS.md names it."
        lines += [
            "Run the lint that \(job.repo) already has in CI, so the project's lint rule can check every card.",
            "",
            "## Scope",
            runs,
            "Add one CI job named lint to the existing CI that runs that command on every pull request.",
            "Add no new linter and change no lint config.",
            "Change no code beyond what the linter requires to pass.",
            "",
            "## Acceptance criteria",
            "- CI has a job named lint that runs the repo's current lint command and passes on this PR.",
            "- No new linter and no new lint config.",
            "- Code changes are only the ones the linter requires; no behaviour change and every test still green.",
            "- Required checks green; PR merged.",
        ]
    }
    lines += [
        "",
        "## Verify",
        "The repo's own build, test and lint commands, as its AGENTS.md lists them, all green, and the lint job green on the PR.",
    ]
    return lines.joined(separator: "\n")
}

/// The command, cut to `lintCommandLimit` characters with an ellipsis.
private func cut(_ s: String) -> String {
    s.count <= lintCommandLimit ? s : String(s.prefix(lintCommandLimit)) + "…"
}
