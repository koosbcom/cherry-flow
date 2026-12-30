import Foundation

// Step 9, part 4: upkeep. Which drafts' copies in feature-files/ may go (the app deletes only what this returns), and the tool
// check behind Settings ▸ Advanced ▸ Check: each tool's version, or what is wrong in plain words.

// MARK: Feature files

/// One `feature-files/<draft>` folder and the newest change in it.
public struct FeatureFilesFolder: Equatable, Sendable {
    public var name: String
    public var modified: Date
    public init(name: String, modified: Date) { self.name = name; self.modified = modified }
}

/// Folder names to remove: untouched for `days`, and their draft is gone or its cards were created. A draft still being worked on,
/// or archived (it can be restored), keeps its folder, as do the drafts in `keeping` (the start form's id). Nil drafts (some board's
/// file could not be read) or days under 1: nothing.
public func featureFoldersToClean(_ folders: [FeatureFilesFolder], drafts: [FeatureDraft]?, days: Int, now: Date, keeping: [String] = []) -> [String] {
    guard let drafts, days >= 1, days <= 36_500 else { return [] }
    let root = URL(fileURLWithPath: "/")
    func name(_ id: String) -> String { featureFileFolder(base: root, draft: id).lastPathComponent }
    let byFolder = Dictionary(grouping: drafts) { name($0.id) }, kept = Set(keeping.map(name))
    let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
    return folders.filter { f in
        let owners = byFolder[f.name] ?? []
        guard !kept.contains(f.name), owners.allSatisfy({ $0.phase == .created && $0.archivedAt == nil }) else { return false }
        let last = owners.map(\.touchedAt).reduce(f.modified, max)
        return last < cutoff
    }.map(\.name).sorted()
}

/// The drafts of every board (`feature-drafts-<board>.json`). Nil when the folder or any board's file can't be read, or while a
/// file kept aside as unreadable is there (its drafts may come back), so nothing is taken for gone by mistake.
public func loadAllFeatureDrafts(in folder: URL) -> [FeatureDraft]? {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
    var all: [FeatureDraft] = []
    for name in names where name.hasPrefix("feature-drafts-") && name.hasSuffix(".json") {
        if name.contains(".unreadable-") { return nil }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)), let book = try? JSONDecoder().decode(FeatureDrafts.self, from: data) else { return nil }
        all += book.drafts.values
    }
    return all
}

/// The folders under `<base>/feature-files`, each with the newest modification of the folder or anything in it.
public func featureFilesFolders(base: URL) -> [FeatureFilesFolder] {
    let files = FileManager.default, root = base.appendingPathComponent("feature-files")
    func modified(_ path: String) -> Date? { (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date }
    guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return [] }
    return names.sorted().compactMap { name in
        let dir = root.appendingPathComponent(name)
        // A real folder only: a link may point anywhere.
        guard (try? files.attributesOfItem(atPath: dir.path))?[.type] as? FileAttributeType == .typeDirectory, var newest = modified(dir.path) else { return nil }
        for case let inside as String in files.enumerator(atPath: dir.path)?.allObjects ?? [] {
            if let m = modified(dir.appendingPathComponent(inside).path), m > newest { newest = m }
        }
        return FeatureFilesFolder(name: name, modified: newest)
    }
}

// MARK: Tool check

/// The graphify version the dispatcher's cards expect, unless config.json pins another.
public let graphifyPin = "0.9.129"

/// config.json's `graphify.version`, else `graphifyPin`.
public func graphifyPinned(config: Data?) -> String {
    struct C: Decodable { struct G: Decodable { var version: String? }; var graphify: G? }
    return config.flatMap { try? JSONDecoder().decode(C.self, from: $0) }?.graphify?.version ?? graphifyPin
}

#if os(macOS) || os(Linux)
/// Runs a program directly, never asking for input. Nil when it did not finish within `timeout`: it is then stopped, killed a second
/// later if it ignores that, with the process group it leads. Status 127 when it could not be started. Output still held open by a
/// child it left behind is not waited for past two seconds. With `wholeOutput` it is waited for until `timeout`, and nil means it
/// never ended: a busy machine can need more than two seconds to read what the program already wrote.
public func runTool(_ executable: String, _ arguments: [String], timeout: TimeInterval, environment: [String: String]? = nil,
                    in directory: URL? = nil, wholeOutput: Bool = false) -> CommandResult? {
    let p = Process(), out = Pipe(), err = Pipe()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    if let directory { p.currentDirectoryURL = directory }
    var env = environment ?? ProcessInfo.processInfo.environment
    env["GIT_TERMINAL_PROMPT"] = "0"; env["GH_PROMPT_DISABLED"] = "1"
    p.environment = env
    p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in finished.signal() }
    final class Read: @unchecked Sendable {
        let lock = NSLock(), ended = DispatchSemaphore(value: 0)
        var data = Data()
        func follow(_ h: FileHandle) {
            #if os(Linux)
            // A readability handler can miss the end of output on Linux, and the caller then waits until its timeout.
            Thread.detachNewThread { [self] in
                while true {
                    let d = h.availableData
                    lock.withLock { data.append(d) }
                    if d.isEmpty { break }
                }
                ended.signal()
            }
            #else
            h.readabilityHandler = { [self] h in
                let d = h.availableData
                lock.withLock { data.append(d) }
                if d.isEmpty { h.readabilityHandler = nil; ended.signal() }
            }
            #endif
        }
        func stop(_ h: FileHandle) {
            #if !os(Linux) // There the thread may still be reading; the handle closes when it is done.
            h.readabilityHandler = nil; try? h.close()
            #endif
        }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }
    let o = Read(), e = Read(), oh = out.fileHandleForReading, eh = err.fileHandleForReading
    o.follow(oh); e.follow(eh)
    do { try launch(p) } catch { o.stop(oh); e.stop(eh); return CommandResult(status: 127, out: "", err: "") }
    let pid = p.processIdentifier
    func signal(_ sig: Int32) { _ = getpgid(pid) == pid ? kill(-pid, sig) : kill(pid, sig) }
    let deadline = DispatchTime.now() + timeout
    guard finished.wait(timeout: deadline) == .success else {
        signal(SIGTERM)
        if finished.wait(timeout: .now() + 1) != .success { signal(SIGKILL); p.waitUntilExit() }
        else { signal(SIGKILL) } // what it started
        o.stop(oh); e.stop(eh)
        return nil
    }
    let limit = wholeOutput ? max(deadline, .now() + 2) : .now() + 2
    let outEnded = o.ended.wait(timeout: limit) == .success, errEnded = e.ended.wait(timeout: limit) == .success
    o.stop(oh); e.stop(eh)
    if wholeOutput, !(outEnded && errEnded) { return nil }
    return CommandResult(status: p.terminationStatus, out: o.text, err: e.text)
}
#endif

/// The first `x.y.z` in what a tool printed.
public func firstVersion(_ text: String) -> String? {
    var parts: [String] = [], current = ""
    func end() { if !current.isEmpty { parts.append(current); current = "" } }
    for ch in text {
        if ch.isASCII && ch.isNumber { current.append(ch); continue }
        if ch == ".", !current.isEmpty { end(); continue }
        end()
        if parts.count >= 3 { break }
        parts = []
    }
    end()
    return parts.count >= 3 ? parts.prefix(3).joined(separator: ".") : nil
}

private func firstLine(_ s: String) -> String? {
    s.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }.map { String($0.prefix(200)) }
}

/// The version, "works" when it ran but printed none, or what is wrong. `expected`: the version it must be.
public func toolReport(_ tool: String, _ result: CommandResult?, expected: String? = nil, timeout: Int = 10) -> String {
    guard let r = result else { return "\(tool) did not answer within \(timeout) seconds" }
    guard r.status == 0 else {
        if r.status == 127, firstLine(r.err) == nil, firstLine(r.out) == nil { return "\(tool) could not be started" }
        return "\(tool) failed: \(firstLine(r.err) ?? firstLine(r.out) ?? "exit status \(r.status)")"
    }
    guard let v = firstVersion(r.out + "\n" + r.err) else { return "works" }
    if let expected, v != expected {
        let fix = tool == "graphify" ? #". Run: uv tool install --force "graphifyy[terraform]==\#(expected)""# : ""
        return "\(v) is installed, not \(expected)\(fix)"
    }
    return v
}

/// gh's version, and whether it is signed in (`gh auth status`).
public func ghReport(version: CommandResult?, auth: CommandResult?, timeout: Int = 10) -> String {
    guard let vr = version, vr.status == 0 else { return toolReport("gh", version, timeout: timeout) }
    let v = toolReport("gh", vr, timeout: timeout)
    guard let a = auth else { return "\(v), but gh auth status did not answer" }
    return a.status == 0 ? v : "\(v), but not signed in: connect GitHub in Provider setup"
}

/// Where tools are looked for: `toolSearchRoots`, the app's tools folder first. An app opened from Finder has a short PATH.
public func toolSearchDirs(home: String, path: String?) -> [String] {
    toolSearchRoots(home: home, path: path ?? "", includeNpmGlobal: false)
}

/// The path set in Settings (`~` expanded), else the first executable `name` in `dirs`.
public func findTool(_ name: String, configured: String?, dirs: [String], home: String = NSHomeDirectory(), isExecutable: (String) -> Bool = FileManager.default.isExecutableFile) -> String? {
    if let set = configured?.trimmingCharacters(in: .whitespacesAndNewlines), !set.isEmpty {
        return set.hasPrefix("~/") ? (home as NSString).appendingPathComponent(String(set.dropFirst(2))) : set
    }
    return dirs.lazy.map { ($0 as NSString).appendingPathComponent(name) }.first(where: isExecutable)
}
