import Foundation

// CF-386: one data folder for the app, cherry-agent and cherry-inspect, with no setting needed, and one Keychain service.
// The Node dispatcher's folder is not a default anywhere: a folder set by hand in an older version only shows Node's
// events while the Swift dispatcher runs in shadow.

/// `~/Library/Application Support/Cherry Flow`: settings, the cards database, the socket and the dispatcher's files.
public func cherryDataFolder(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow", isDirectory: true)
}

/// Where Cherry Flow keeps its own Keychain items (decision 9). Items under an older service are not read or moved.
public enum CherryKeychain {
    public static let service = "Cherry Flow"
    /// T3's read-only token, saved by Settings ▸ Connect T3 and read by the app and cherry-agent.
    public static let t3Account = "t3-token"
}

/// The files the app reads for the dispatcher's state and its event log.
public struct DispatcherReadFiles: Equatable, Sendable {
    public var state: URL
    public var events: URL
    public init(state: URL, events: URL) { self.state = state; self.events = events }
}

/// The data folder's `state.json` and `events.jsonl`. Only in shadow, and only when an older dispatcher folder was set, the
/// events come from that folder: Node is still the dispatcher that acts, and the Swift one writes `shadow-events.jsonl`.
public func dispatcherReadFiles(data: URL, legacy: URL?, mode: DispatcherMode?) -> DispatcherReadFiles {
    let events: URL
    if mode == .shadow, let legacy, legacy.standardizedFileURL != data.standardizedFileURL {
        events = legacy.appendingPathComponent("events.jsonl")
    } else {
        events = data.appendingPathComponent("events.jsonl")
    }
    return DispatcherReadFiles(state: data.appendingPathComponent("state.json"), events: events)
}

/// What the app shows of the dispatcher. A file that is not there yet (a fresh install, or the dispatcher off) reads as empty;
/// a file that is there but cannot be read or understood throws.
public func readDispatcherSnapshot(_ files: DispatcherReadFiles) throws -> (data: DispatcherData, events: Data) {
    let fm = FileManager.default
    var data = DispatcherData()
    if fm.fileExists(atPath: files.state.path) {
        let state = try Data(contentsOf: files.state)
        data.cards = try loadState(state)
        data.readiness = try loadReadiness(state)
    }
    let events = fm.fileExists(atPath: files.events.path) ? try Data(contentsOf: files.events) : Data()
    data.events = loadEvents(events)
    return (data, events)
}

/// The dispatcher's state with a copy written to a file after each save. cherry-agent keeps the state in its database and
/// mirrors it to the data folder's `state.json`, which the app reads. A copy that fails to write never fails the save.
public struct MirroredState: StateStore {
    public let primary: any StateStore
    public let mirror: URL
    public init(_ primary: any StateStore, mirror: URL) { self.primary = primary; self.mirror = mirror }
    public func load() throws -> Data? { try primary.load() }
    public func save(_ data: Data) throws {
        try primary.save(data)
        try? DispatcherFileState(url: mirror).save(data)
    }
}
