import Foundation

// CF-302: agents run with the thread's environment and no PATH they can count on, so they call the `cherry-flow` CLI by a
// fixed absolute path: a symbolic link in Cherry Flow's data folder to the copy inside the app bundle.

/// Where agents find the CLI: `<home>/Library/Application Support/Cherry Flow/bin/cherry-flow`.
public func cherryFlowCLIURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/bin/cherry-flow")
}

/// Points the fixed CLI path at `bundleBinary`. Creates the `bin` folder, replaces a link that points elsewhere and leaves a
/// matching link alone. A regular file in its place is never removed: the function returns false and changes nothing.
/// The new link is made under a unique name and renamed over the old one, so the path never goes missing while an agent
/// calls it, and two launches at once both end with the same link instead of one failing.
@discardableResult
public func installCLILink(bundleBinary: URL, home: URL) throws -> Bool {
    let fm = FileManager.default
    let link = cherryFlowCLIURL(home: home)
    try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let target = try? fm.destinationOfSymbolicLink(atPath: link.path) {
        if target == bundleBinary.path { return true }
    } else if (try? fm.attributesOfItem(atPath: link.path)) != nil {
        return false // someone's own file: not ours to delete
    }
    let temp = link.deletingLastPathComponent().appendingPathComponent(".cherry-flow-\(UUID().uuidString)")
    try fm.createSymbolicLink(atPath: temp.path, withDestinationPath: bundleBinary.path)
    guard rename(temp.path, link.path) == 0 else {
        let code = errno
        try? fm.removeItem(at: temp)
        throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
    }
    return true
}
