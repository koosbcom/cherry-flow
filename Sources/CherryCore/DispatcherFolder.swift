import Foundation

/// Where the app and cherry-agent look for the dispatcher.
public enum DispatcherFolder {
    public static func standard(home: URL) -> String { "" }

    public static func resolve(stored: String?, home: URL, realPath: (String) -> String? = DispatcherFolder.diskRealPath) -> (folder: String, rewrite: Bool) {
        ("", false)
    }

    public static func diskRealPath(_ path: String) -> String? { nil }
}
