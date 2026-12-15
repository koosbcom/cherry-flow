import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Feature ideas from the iPad (CF-211). CherryAgent only appends them to `feature-ideas.json`; the Mac app turns each into a
// New feature draft once (`importIdeas`), so the draft files keep a single writer and the interview runs on the Mac (step 4 R73).

/// One idea as the iPad sent it.
public struct FeatureIdea: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var project: String?
    public var title: String
    public var idea: String
    /// The paired device it came from, or `mac` when it came over the socket.
    public var device: String
    public var at: Date
    /// A draft was made from it.
    public var imported: Bool
}

/// Why an idea was refused or the inbox could not be changed, in words for the sender. `invalid`: the idea itself was refused.
public struct FeatureIdeaError: Error, Equatable, Sendable {
    public var message: String
    public var invalid: Bool
    public init(message: String, invalid: Bool = false) { self.message = message; self.invalid = invalid }
}

/// The inbox: every idea sent, imported or not, oldest first.
public struct FeatureIdeas: Codable, Equatable, Sendable {
    public internal(set) var ideas: [FeatureIdea] = []
    public init() {}

    public static let titleLimit = 120
    public static let ideaLimit = 8_000

    /// Appends an idea as sent. The title must hold 1 to 120 characters and not be blank; the idea at most 8,000, kept exactly as sent.
    /// Lengths are counted before anything is trimmed. The title is kept trimmed; a blank project is none.
    @discardableResult public mutating func add(id: String = UUID().uuidString, project: String?, title: String, idea: String, device: String, at: Date) throws -> FeatureIdea {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...Self.titleLimit).contains(title.count), !name.isEmpty else { throw FeatureIdeaError(message: "Give the idea a title of 1 to \(Self.titleLimit) characters.", invalid: true) }
        guard idea.count <= Self.ideaLimit else { throw FeatureIdeaError(message: "Keep the idea to \(Self.ideaLimit) characters.", invalid: true) }
        let project = project?.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = FeatureIdea(id: id, project: project?.isEmpty == false ? project : nil, title: name, idea: idea, device: device, at: at, imported: false)
        ideas.append(new)
        return new
    }
}

/// Makes one New feature draft per idea not imported yet, marks those ideas imported and returns their titles, oldest first.
/// The draft is named after the title, and the idea, exactly as sent, is what he would have typed first: its description, which the
/// interviewer starts from. A draft has the idea's id, so an idea already drafted here or in `drafted` (any board's drafts) is only marked.
public func importIdeas(_ inbox: inout FeatureIdeas, into drafts: inout FeatureDrafts, now: Date, drafted: Set<String> = [], language: OutputLanguage? = nil) -> [String] {
    var titles: [String] = []
    for i in inbox.ideas.indices where !inbox.ideas[i].imported {
        let idea = inbox.ideas[i]
        // A draft saved before the inbox could be marked is not made twice.
        guard drafts.draft(idea.id) == nil, !drafted.contains(idea.id) else { inbox.ideas[i].imported = true; continue }
        var d = FeatureDraft(id: idea.id, project: idea.project ?? "", description: idea.idea, at: now, language: language)
        d.deliverable.feature = idea.title
        applySinglePRDefault(&d) // CF-289: starts with the single PR switch on, like a draft started on the Mac
        drafts.save(d)
        inbox.ideas[i].imported = true
        titles.append(idea.title)
    }
    return titles
}

/// The ids of the drafts in every board's `feature-drafts-*.json` in `folder`, or nil when one of them can't be read or understood:
/// then nobody can tell whether an idea was drafted already, so it waits. Files already kept aside as `.unreadable-` are not
/// boards' drafts any more and are skipped. A missing folder holds no drafts.
public func featureDraftIDs(in folder: URL) -> Set<String>? {
    let files = FileManager.default
    guard files.fileExists(atPath: folder.path) else { return [] }
    guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { return nil }
    var ids: Set<String> = []
    for name in names where name.hasPrefix("feature-drafts-") && name.hasSuffix(".json") && !name.contains(".unreadable-") {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)), let book = try? JSONDecoder().decode(FeatureDrafts.self, from: data) else { return nil }
        ids.formUnion(book.drafts.keys)
    }
    return ids
}

/// The project `name` means among `projects`: the exact name when there is one, otherwise the single project that matches
/// ignoring case and accents. Nil when none or several match, so he picks.
public func matchProject(_ name: String, in projects: [String]) -> String? {
    guard !name.isEmpty else { return nil }
    if projects.contains(name) { return name }
    let loose = Set(projects.filter { $0.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame })
    return loose.count == 1 ? loose.first : nil
}

extension FeatureDraft {
    /// The interviewer answered at least once (it names the feature and sizes it first), or asked something. Renames, files and
    /// an iPad idea's title don't count, so Try again knows to send the first prompt.
    public var interviewStarted: Bool { size != nil || !asked.isEmpty || open != nil || !answers.isEmpty }
}

// MARK: The file

/// `feature-ideas.json` in the support folder.
public func featureIdeasFile(folder: URL) -> URL { folder.appendingPathComponent("feature-ideas.json") }

private let ideasEncoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e }()
private let ideasDecoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

/// Reads the inbox. A missing file is an empty inbox; one that can't be understood throws, so nothing writes over it.
public func loadFeatureIdeas(from file: URL) throws -> FeatureIdeas {
    guard FileManager.default.fileExists(atPath: file.path) else { return FeatureIdeas() }
    do { return try ideasDecoder.decode(FeatureIdeas.self, from: try Data(contentsOf: file)) }
    catch { throw FeatureIdeaError(message: coreText("%@ could not be understood, so it was left as it is.", table: "AppMessages", file.lastPathComponent)) }
}

/// Reads, changes and writes back the inbox under a lock on `feature-ideas.lock`, so the agent appending and the app importing
/// never drop each other's change. Written whole, 0600. Nothing is written when `body` throws or leaves the inbox as it was.
@discardableResult public func changeFeatureIdeas<T>(_ file: URL, _ body: (inout FeatureIdeas) throws -> T) throws -> T {
    let folder = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let lockFD = open(folder.appendingPathComponent("feature-ideas.lock").path, O_CREAT | O_RDWR, 0o600)
    guard lockFD >= 0 else { throw FeatureIdeaError(message: coreText("Could not lock %@.", table: "AppMessages", file.lastPathComponent)) }
    defer { _ = close(lockFD) } // closing drops the lock
    var locked = flock(lockFD, LOCK_EX)
    while locked != 0 && errno == EINTR { locked = flock(lockFD, LOCK_EX) }
    guard locked == 0 else { throw FeatureIdeaError(message: coreText("Could not lock %@.", table: "AppMessages", file.lastPathComponent)) }

    let before = try loadFeatureIdeas(from: file)
    var inbox = before
    let result = try body(&inbox)
    guard inbox != before else { return result }
    let temp = folder.appendingPathComponent(".feature-ideas-\(UUID().uuidString).json")
    guard FileManager.default.createFile(atPath: temp.path, contents: try ideasEncoder.encode(inbox), attributes: [.posixPermissions: 0o600]) else {
        throw FeatureIdeaError(message: coreText("Could not write %@.", table: "AppMessages", temp.lastPathComponent))
    }
    guard chmod(temp.path, 0o600) == 0, rename(temp.path, file.path) == 0 else { unlink(temp.path); throw FeatureIdeaError(message: coreText("Could not replace %@.", table: "AppMessages", file.lastPathComponent)) }
    return result
}
