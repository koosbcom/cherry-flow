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
    init(message: String, invalid: Bool = false) { self.message = message; self.invalid = invalid }
}

/// The inbox: every idea sent, imported or not, oldest first.
public struct FeatureIdeas: Codable, Equatable, Sendable {
    public internal(set) var ideas: [FeatureIdea] = []
    public init() {}

    public static let titleLimit = 120
    public static let ideaLimit = 8_000

    /// Appends an idea. The title is trimmed and must hold 1 to 120 characters; the idea at most 8,000. An empty project is none.
    @discardableResult public mutating func add(id: String = UUID().uuidString, project: String?, title: String, idea: String, device: String, at: Date) throws -> FeatureIdea {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let idea = idea.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = project?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...Self.titleLimit).contains(title.count) else { throw FeatureIdeaError(message: "Give the idea a title of 1 to \(Self.titleLimit) characters.", invalid: true) }
        guard idea.count <= Self.ideaLimit else { throw FeatureIdeaError(message: "Keep the idea to \(Self.ideaLimit) characters.", invalid: true) }
        guard (project ?? "").count <= Self.titleLimit else { throw FeatureIdeaError(message: "The project name is too long.", invalid: true) }
        let new = FeatureIdea(id: id, project: project?.isEmpty == false ? project : nil, title: title, idea: idea, device: device, at: at, imported: false)
        ideas.append(new)
        return new
    }
}

/// Makes one New feature draft per idea not imported yet, marks those ideas imported and returns their titles, oldest first.
/// The draft is named after the title, and the idea is what he would have typed first: its description, which the interviewer starts from.
/// An idea with no text starts from its title.
public func importIdeas(_ inbox: inout FeatureIdeas, into drafts: inout FeatureDrafts, now: Date) -> [String] {
    var titles: [String] = []
    for i in inbox.ideas.indices where !inbox.ideas[i].imported {
        let idea = inbox.ideas[i]
        // The idea's id, so a draft is never made twice even if the inbox could not be marked.
        guard drafts.draft(idea.id) == nil else { inbox.ideas[i].imported = true; continue }
        var d = FeatureDraft(id: idea.id, project: idea.project ?? "", description: idea.idea.isEmpty ? idea.title : idea.idea, at: now)
        d.deliverable.feature = idea.title
        drafts.save(d)
        inbox.ideas[i].imported = true
        titles.append(idea.title)
    }
    return titles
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
    catch { throw FeatureIdeaError(message: "\(file.lastPathComponent) could not be understood, so it was left as it is.") }
}

/// Reads, changes and writes back the inbox under a lock on `feature-ideas.lock`, so the agent appending and the app importing
/// never drop each other's change. Written whole, 0600. Nothing is written when `body` throws or leaves the inbox as it was.
@discardableResult public func changeFeatureIdeas<T>(_ file: URL, _ body: (inout FeatureIdeas) throws -> T) throws -> T {
    let folder = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let lockFD = open(folder.appendingPathComponent("feature-ideas.lock").path, O_CREAT | O_RDWR, 0o600)
    guard lockFD >= 0 else { throw FeatureIdeaError(message: "Could not lock \(file.lastPathComponent).") }
    defer { _ = close(lockFD) } // closing drops the lock
    var locked = flock(lockFD, LOCK_EX)
    while locked != 0 && errno == EINTR { locked = flock(lockFD, LOCK_EX) }
    guard locked == 0 else { throw FeatureIdeaError(message: "Could not lock \(file.lastPathComponent).") }

    let before = try loadFeatureIdeas(from: file)
    var inbox = before
    let result = try body(&inbox)
    guard inbox != before else { return result }
    let temp = folder.appendingPathComponent(".feature-ideas-\(UUID().uuidString).json")
    guard FileManager.default.createFile(atPath: temp.path, contents: try ideasEncoder.encode(inbox), attributes: [.posixPermissions: 0o600]) else {
        throw FeatureIdeaError(message: "Could not write \(temp.lastPathComponent).")
    }
    guard chmod(temp.path, 0o600) == 0, rename(temp.path, file.path) == 0 else { unlink(temp.path); throw FeatureIdeaError(message: "Could not replace \(file.lastPathComponent).") }
    return result
}
