import Foundation

/// Where the app and cherry-agent look for the dispatcher: Cherry Flow's own folder in Application Support.
public enum DispatcherFolder {
    /// The real path, with its spaces, never a symlink: the LaunchAgent's plist names this text.
    public static func standard(home: URL) -> String {
        home.appendingPathComponent("Library/Application Support/Cherry Flow/dispatcher").path
    }

    /// A stored folder that leads to the standard one (a symlink, `~/`, a trailing slash) becomes the standard one,
    /// and `rewrite` says to store it once. Anything else, a folder that does not exist included, stays.
    public static func resolve(stored: String?, home: URL, realPath: (String) -> String? = DispatcherFolder.diskRealPath) -> (folder: String, rewrite: Bool) {
        let standard = standard(home: home)
        guard let stored, stored != standard else { return (standard, false) }
        let expanded = stored == "~" ? home.path : stored.hasPrefix("~/") ? home.appendingPathComponent(String(stored.dropFirst(2))).path : stored
        guard let real = realPath(expanded), let standardReal = realPath(standard), real == standardReal else { return (stored, false) }
        return (standard, true)
    }

    /// nil when nothing is at `path`; otherwise the path with symlinks resolved, standardized.
    public static func diskRealPath(_ path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
