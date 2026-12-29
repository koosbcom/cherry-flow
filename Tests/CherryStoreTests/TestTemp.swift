import Foundation

/// Every temporary folder of this test run goes inside one of these two, and both are deleted when the run ends. The second is for
/// socket paths, which must stay short.
let testTemp = runFolder(in: FileManager.default.temporaryDirectory)
let shortTestTemp = runFolder(in: URL(fileURLWithPath: "/tmp", isDirectory: true))

private let runPrefix = "cfts-"

private func runFolder(in base: URL) -> URL {
    let files = FileManager.default
    // A run that was killed deleted nothing, so the next one does. ESRCH: no process has that id any more.
    for name in (try? files.contentsOfDirectory(atPath: base.path)) ?? [] where name.hasPrefix(runPrefix) {
        if let id = Int32(name.dropFirst(runPrefix.count)), id > 0, kill(id, 0) != 0, errno == ESRCH {
            try? files.removeItem(at: base.appendingPathComponent(name))
        }
    }
    let folder = base.appendingPathComponent("\(runPrefix)\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    try? files.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = deleteAtExit
    return folder
}

private let deleteAtExit: Void = {
    atexit {
        try? FileManager.default.removeItem(at: testTemp)
        try? FileManager.default.removeItem(at: shortTestTemp)
    }
}()
