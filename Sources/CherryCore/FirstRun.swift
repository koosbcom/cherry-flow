import Foundation

// The first run's core, with no UI: the step and answers saved on every tap (S3), and the launch decision (S5).
// The screen, preview and "Build for real" cards build on it. User-facing text goes through
// coreText(…, table: "FirstRun"); that catalog arrives with the screens card.

/// The screens of the first run, in order.
public enum FirstRunStep: String, Codable, CaseIterable, Sendable {
    case idea, kind, look, ai, generating, preview
}

/// What the person wants to make.
public enum FirstRunKind: String, Codable, CaseIterable, Sendable {
    case phone, web
}

/// Everything answered so far. Saved after every step, not only on quit.
public struct FirstRunState: Codable, Equatable, Sendable {
    public var step: FirstRunStep
    public var idea: String
    public var kind: FirstRunKind?
    /// Id of the chosen look.
    public var look: String?
    /// `AgentProvider.rawValue` of the chosen AI.
    public var provider: String?
    /// `owner/name` of the repository made by "Build for real".
    public var repo: String?
    /// True when Cherry Flow created `repo`, so cleanup may delete it.
    public var repoCreatedByUs: Bool
    public var startedAt: Date
    public var updatedAt: Date

    public init(
        step: FirstRunStep = .idea, idea: String = "", kind: FirstRunKind? = nil, look: String? = nil,
        provider: String? = nil, repo: String? = nil, repoCreatedByUs: Bool = false, startedAt: Date, updatedAt: Date
    ) {
        self.step = step
        self.idea = idea
        self.kind = kind
        self.look = look
        self.provider = provider
        self.repo = repo
        self.repoCreatedByUs = repoCreatedByUs
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case step, idea, kind, look, provider, repo, repoCreatedByUs, startedAt, updatedAt
    }

    // Fields added later are optional on read, so an older state.json still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        step = try c.decode(FirstRunStep.self, forKey: .step)
        idea = try c.decodeIfPresent(String.self, forKey: .idea) ?? ""
        kind = try c.decodeIfPresent(FirstRunKind.self, forKey: .kind)
        look = try c.decodeIfPresent(String.self, forKey: .look)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        repo = try c.decodeIfPresent(String.self, forKey: .repo)
        repoCreatedByUs = try c.decodeIfPresent(Bool.self, forKey: .repoCreatedByUs) ?? false
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }
}

/// Reads and writes `<support>/first-run/state.json`.
public struct FirstRunStore: Sendable {
    public let folder: URL

    /// `folder` is Cherry Flow's support folder.
    public init(folder: URL) { self.folder = folder }

    public var file: URL { folder.appendingPathComponent("first-run").appendingPathComponent("state.json") }

    /// The saved state, or nil when there is none or the file can't be read. A bad file never stops the app.
    public func load() -> FirstRunState? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(FirstRunState.self, from: data)
    }

    /// Writes to a temporary file and swaps it in, so a crash mid-write leaves the old state whole.
    public func save(_ state: FirstRunState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: file, options: .atomic)
    }

    /// Forgets the first run. Nothing saved is fine.
    public func clear() {
        try? FileManager.default.removeItem(at: file)
    }
}

/// What the app shows for the first run when it opens.
public enum FirstRunLaunch: Equatable, Sendable {
    /// Open the first run at this step.
    case open(FirstRunStep)
    /// The Overview offers "Continue your idea".
    case overviewContinue
    /// The Overview opens the preview from "Your idea".
    case overviewIdea
    /// Nothing about the first run.
    case none
}

/// The launch flag that always opens the first run.
public let firstRunFlag = "--first-run"

/// Decides at launch whether the first run opens (S3, S5). A "new Mac" has no dispatcher and no projects.
public func firstRunLaunch(
    arguments: [String], dispatcherInstalled: Bool, hasProjects: Bool, state: FirstRunState?
) -> FirstRunLaunch {
    if arguments.contains(firstRunFlag) { return .open(state?.step ?? .idea) }
    let newMac = !dispatcherInstalled && !hasProjects
    guard let state else { return newMac ? .open(.idea) : .none }
    if state.step == .preview { return .overviewIdea }
    return newMac ? .open(state.step) : .overviewContinue
}

/// Whether "Build for real" shows: only on a Mac with a dispatcher (S5).
public func canBuildForReal(dispatcherInstalled: Bool) -> Bool { dispatcherInstalled }

/// Words no first-run screen may show, in their usual spelling.
public let firstRunTechnicalWords = [
    "Terminal", "CLI", "gh", "git", "npm", "Homebrew", "brew", "API", "token", "OAuth", "JSON", "HTML",
    "dispatcher", "card", "commit", "branch", "pull request", "PR", "sudo", "PATH", "localhost", "codex",
    "claude code", "--",
]

/// The technical words in `text`, in list order, each once. Case is ignored and only whole words match.
public func technicalWords(in text: String) -> [String] {
    firstRunTechnicalWords.filter { containsWholeWord(text, $0) }
}

private func isWordCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber }

private func containsWholeWord(_ text: String, _ word: String) -> Bool {
    guard let first = word.first, let last = word.last else { return false }
    var searchRange = text.startIndex..<text.endIndex
    while let found = text.range(of: word, options: .caseInsensitive, range: searchRange) {
        // A boundary only matters on an edge that is itself a letter or digit; "--" matches inside "--verbose".
        let startOK = !isWordCharacter(first) || found.lowerBound == text.startIndex
            || !isWordCharacter(text[text.index(before: found.lowerBound)])
        let endOK = !isWordCharacter(last) || found.upperBound == text.endIndex
            || !isWordCharacter(text[found.upperBound])
        if startOK && endOK { return true }
        searchRange = text.index(after: found.lowerBound)..<text.endIndex
    }
    return false
}

/// Scans an `.xcstrings` catalog: for every key, the technical words in its `en` and `pt-BR` values.
/// A key with no `en` entry is its own English value. Keys with no technical word are left out; unreadable data gives [:].
public func technicalWordsInCatalog(_ data: Data) -> [String: [String]] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let strings = root["strings"] as? [String: Any] else { return [:] }
    var found: [String: [String]] = [:]
    for (key, entry) in strings {
        let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
        var texts = localizations["en"].map(catalogValues) ?? [key]
        texts += localizations["pt-BR"].map(catalogValues) ?? []
        let words = firstRunTechnicalWords.filter { word in texts.contains { containsWholeWord($0, word) } }
        if !words.isEmpty { found[key] = words }
    }
    return found
}

/// Every `value` under one localization, plural and device variations included.
private func catalogValues(_ node: Any) -> [String] {
    if let dict = node as? [String: Any] {
        var values: [String] = []
        for (k, v) in dict {
            if k == "value", let s = v as? String { values.append(s) } else { values += catalogValues(v) }
        }
        return values
    }
    if let array = node as? [Any] { return array.flatMap(catalogValues) }
    return []
}
