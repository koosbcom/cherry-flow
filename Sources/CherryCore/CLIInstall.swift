import Foundation

// CF-302: agents run with the thread's environment and no PATH they can count on, so they call the `cherry-flow` CLI by a
// fixed absolute path: a symbolic link in Cherry Flow's data folder to the copy inside the app bundle.

/// Where agents find the CLI: `<home>/Library/Application Support/Cherry Flow/bin/cherry-flow`.
public func cherryFlowCLIURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/bin/cherry-flow")
}

/// Points the fixed CLI path at `bundleBinary`. Creates the `bin` folder, replaces a link that points elsewhere and leaves a
/// matching link alone. A regular file in its place is never removed: the function returns false and changes nothing.
@discardableResult
public func installCLILink(bundleBinary: URL, home: URL) throws -> Bool {
    let fm = FileManager.default
    let link = cherryFlowCLIURL(home: home)
    try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let target = try? fm.destinationOfSymbolicLink(atPath: link.path) {
        if target == bundleBinary.path { return true }
        try fm.removeItem(at: link) // a link to an older or moved app
    } else if (try? fm.attributesOfItem(atPath: link.path)) != nil {
        return false // someone's own file: not ours to delete
    }
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: bundleBinary.path)
    return true
}
