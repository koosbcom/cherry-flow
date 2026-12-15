import Foundation

// CF-302: agents run with the thread's environment and no PATH they can count on, so they call the `cherry-flow` CLI by a
// fixed absolute path: a symbolic link in Cherry Flow's data folder to the copy inside the app bundle.

/// Where agents find the CLI: `<home>/Library/Application Support/Cherry Flow/bin/cherry-flow`.
public func cherryFlowCLIURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/bin/cherry-flow")
}

/// Points the fixed CLI path at `bundleBinary`. Creates the `bin` folder, replaces a link that points elsewhere and leaves a
/// matching link alone. A regular file in its place is never removed: the function returns false and changes nothing.
/// A free path gets the link through `symlink`, which never replaces anything; a link to elsewhere is swapped by renaming a
/// new link over it, so the path never goes missing while an agent calls it. When another launch wins a race, the path is
/// read again, so two launches at once both end with the same link and neither fails.
@discardableResult
public func installCLILink(bundleBinary: URL, home: URL) throws -> Bool {
    let fm = FileManager.default
    let link = cherryFlowCLIURL(home: home)
    let target = bundleBinary.path
    try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    for _ in 0..<8 {
        // attributesOfItem does not follow a link at the end of the path, so this is what sits at the path itself.
        switch (try? fm.attributesOfItem(atPath: link.path))?[.type] as? FileAttributeType {
        case nil:
            if symlink(target, link.path) == 0 { return true }
            let code = errno
            if code == EEXIST { continue } // someone else got there first: look again
            throw posixFailure(code, link)
        case .typeSymbolicLink?:
            guard let current = try? fm.destinationOfSymbolicLink(atPath: link.path) else { continue }
            if current == target { return true }
            let temp = link.deletingLastPathComponent().appendingPathComponent(".cherry-flow-\(UUID().uuidString)")
            guard symlink(target, temp.path) == 0 else { throw posixFailure(errno, temp) }
            guard rename(temp.path, link.path) == 0 else {
                let code = errno
                try? fm.removeItem(at: temp)
                throw posixFailure(code, link)
            }
            return true
        default:
            return false // someone's own file or folder: not ours to delete
        }
    }
    throw posixFailure(EAGAIN, link) // the path kept changing under us
}

private func posixFailure(_ code: Int32, _ url: URL) -> Error {
    CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
}
