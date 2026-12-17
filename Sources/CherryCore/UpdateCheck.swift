import Foundation

// CF-371 (T45): the app asks GitHub, through the user's own gh, whether a release newer than appVersion exists.
// The repo is private, so gh's login does the asking; the app never reads or keeps a token.

/// A newer release to tell the user about.
public struct UpdateOffer: Equatable, Sendable, Codable {
    public var tag: String
    public var url: URL
    public init(tag: String, url: URL) { self.tag = tag; self.url = url }
}

/// A semantic version: `1.2.3`, `v1.2.3`, `1.2.3-rc.1`. Build metadata (`+…`) is read and ignored.
public struct SemVer: Comparable, Sendable {
    public var core: [Int]
    public var pre: [String]

    public init?(_ text: String) {
        var s = Substring(text.trimmingCharacters(in: .whitespaces))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        if let plus = s.firstIndex(of: "+") { s = s[..<plus] }
        var preText: Substring?
        if let dash = s.firstIndex(of: "-") { preText = s[s.index(after: dash)...]; s = s[..<dash] }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var core: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.allSatisfy(\.isASCII), p.allSatisfy(\.isNumber), let n = Int(p) else { return nil }
            core.append(n)
        }
        self.core = core
        if let preText {
            let ids = preText.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !ids.isEmpty, !ids.contains(where: \.isEmpty) else { return nil }
            pre = ids
        } else {
            pre = []
        }
    }

    public static func == (a: SemVer, b: SemVer) -> Bool { a.core == b.core && a.pre == b.pre }

    public static func < (a: SemVer, b: SemVer) -> Bool {
        if a.core != b.core { return a.core.lexicographicallyPrecedes(b.core) }
        // A prerelease comes before its release.
        if a.pre.isEmpty || b.pre.isEmpty { return !a.pre.isEmpty && b.pre.isEmpty }
        for (x, y) in zip(a.pre, b.pre) where x != y {
            switch (Int(x), Int(y)) {
            case let (i?, j?): return i < j
            case (_?, nil): return true // numbers come before words
            case (nil, _?): return false
            default: return x < y
            }
        }
        return a.pre.count < b.pre.count
    }
}

public enum UpdateCheck {
    /// The list, not `releases/latest`: that leaves prereleases out, and every release so far is one. `repo` is
    /// `owner/name`, stamped into the app's Info.plist by build-app.sh from the clone's origin.
    public static func arguments(repo: String) -> [String] {
        ["gh", "release", "list", "--repo", repo, "--json", "tagName,isPrerelease,isDraft", "--limit", "30"]
    }

    /// True for a plain `owner/name`, the only shape handed to gh.
    public static func isRepo(_ repo: String) -> Bool {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix("-") && $0.allSatisfy(allowed.contains) }
    }

    /// The release page of a tag.
    public static func pageURL(repo: String, tag: String) -> URL? {
        guard isRepo(repo), let t = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return URL(string: "https://github.com/\(repo)/releases/tag/\(t)")
    }

    /// The newest non-draft release of `repo`, when it is newer than `current`. gh missing, not logged in, offline or an
    /// answer that cannot be read all give nil, quietly: none of them is something the user has to act on.
    public static func check(runner: any CommandRunner, current: String, repo: String) async -> UpdateOffer? {
        guard isRepo(repo) else { return nil }
        let r = runner.run(arguments(repo: repo), in: FileManager.default.temporaryDirectory)
        guard r.status == 0 else { return nil }
        return newest(in: r.out, current: current, repo: repo)
    }

    /// Reads gh's JSON and picks the highest version by semver, whatever order the list came in.
    public static func newest(in json: String, current: String, repo: String) -> UpdateOffer? {
        struct Release: Decodable { var tagName: String; var isDraft: Bool }
        guard let now = SemVer(current), let list = try? JSONDecoder().decode([Release].self, from: Data(json.utf8)) else { return nil }
        let best = list.filter { !$0.isDraft }
            .compactMap { r in SemVer(r.tagName).map { (tag: r.tagName, version: $0) } }
            .max { $0.version < $1.version }
        guard let best, best.version > now, let url = pageURL(repo: repo, tag: best.tag) else { return nil }
        return UpdateOffer(tag: best.tag, url: url)
    }
}

/// Whether the Overview shows the update line: an offer the user has not closed. A closed tag hides only offers that are
/// not newer than it; a newer release brings the line back.
public func updateLineShows(offer: UpdateOffer?, dismissedTag: String?) -> Bool {
    guard let offer else { return false }
    guard let closed = dismissedTag.flatMap(SemVer.init), let offered = SemVer(offer.tag) else { return true }
    return offered > closed
}
