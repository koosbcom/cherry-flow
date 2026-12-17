import Foundation

// CF-371 (T45): the app asks GitHub, through the user's own gh, whether a release newer than appVersion exists.
// The repo is private, so gh's login does the asking; the app never reads or keeps a token.

/// A newer release to tell the user about.
public struct UpdateOffer: Equatable, Sendable, Codable {
    public var tag: String
    public var url: URL
    public init(tag: String, url: URL) { self.tag = tag; self.url = url }
}

/// A semantic version as semver.org writes it, with an optional `v`: `1.2.3`, `v1.2.3-rc.1`, `1.2.3+build.5`. Numbers are
/// kept as digits and compared by their digits, so no size limit applies. Build metadata is checked and ignored in ordering.
public struct SemVer: Comparable, Sendable {
    public var core: [String]
    public var pre: [String]
    public var build: [String]

    public init?(_ text: String) {
        var s = Substring(text)
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        var build: [String] = []
        if let plus = s.firstIndex(of: "+") {
            build = s[s.index(after: plus)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard build.allSatisfy(Self.isIdentifier) else { return nil }
            s = s[..<plus]
        }
        var pre: [String] = []
        if let dash = s.firstIndex(of: "-") {
            pre = s[s.index(after: dash)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard pre.allSatisfy({ Self.isIdentifier($0) && (!Self.isDigits($0) || Self.isNumber($0)) }) else { return nil }
            s = s[..<dash]
        }
        let core = s.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard core.count == 3, core.allSatisfy(Self.isNumber) else { return nil }
        self.core = core; self.pre = pre; self.build = build
    }

    private static func isDigits(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy { ("0"..."9").contains($0) } }
    /// A numeric identifier: digits, no leading zero unless it is 0.
    private static func isNumber(_ s: String) -> Bool { isDigits(s) && (s == "0" || !s.hasPrefix("0")) }
    /// Letters, digits and hyphens, at least one.
    private static func isIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."z").contains($0) || ("A"..."Z").contains($0) || $0 == "-" }
    }
    /// Two numeric identifiers without leading zeros: the longer is larger, else the digits decide.
    private static func less(number a: String, _ b: String) -> Bool { a.count != b.count ? a.count < b.count : a < b }

    /// Same precedence: build metadata does not count.
    public static func == (a: SemVer, b: SemVer) -> Bool { a.core == b.core && a.pre == b.pre }

    public static func < (a: SemVer, b: SemVer) -> Bool {
        for (x, y) in zip(a.core, b.core) where x != y { return less(number: x, y) }
        // A prerelease comes before its release.
        if a.pre.isEmpty || b.pre.isEmpty { return !a.pre.isEmpty && b.pre.isEmpty }
        for (x, y) in zip(a.pre, b.pre) where x != y {
            switch (isDigits(x), isDigits(y)) {
            case (true, true): return less(number: x, y)
            case (true, false): return true // numbers come before words
            case (false, true): return false
            case (false, false): return Array(x.utf8).lexicographicallyPrecedes(Array(y.utf8)) // ASCII order
            }
        }
        return a.pre.count < b.pre.count
    }
}

/// What one look at the release list found. A failed look says nothing about releases, so it changes nothing kept.
public enum UpdateLookup: Equatable, Sendable {
    case failed
    case upToDate
    case offer(UpdateOffer)

    public var offer: UpdateOffer? { if case .offer(let o) = self { o } else { nil } }
}

/// What the daily check should do now.
public enum DailyCheck: Equatable, Sendable {
    /// A day has passed since the last look (or there was none): look, and keep `now` as the last look.
    case run
    case wait
    /// The clock is now before the last look, so it was set back. Keep `now` as the last look and don't look: a clock
    /// correction never brings an extra look.
    case clockMovedBack
}

/// Whether the once-a-day update check is due.
public func dailyCheck(now: Date, last: Date?, every: TimeInterval = 24 * 60 * 60) -> DailyCheck {
    guard let last else { return .run }
    if now < last { return .clockMovedBack }
    return now.timeIntervalSince(last) >= every ? .run : .wait
}

public enum UpdateCheck {
    /// The list, not `releases/latest`: that leaves prereleases out, and every release so far is one. `repo` is
    /// `owner/name`, given to build-app.sh with `--release-repo` and stamped into the app's Info.plist.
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
        await lookup(runner: runner, current: current, repo: repo).offer
    }

    /// Like `check`, but tells a failed look (`.failed`) from a list that has nothing newer (`.upToDate`).
    public static func lookup(runner: any CommandRunner, current: String, repo: String) async -> UpdateLookup {
        guard isRepo(repo) else { return .failed }
        let r = runner.run(arguments(repo: repo), in: FileManager.default.temporaryDirectory)
        guard r.status == 0 else { return .failed }
        return newest(in: r.out, current: current, repo: repo)
    }

    /// Reads gh's JSON and picks the highest version by semver, whatever order the list came in. Tags of the same
    /// precedence (they differ only in build metadata) are settled by the tag text, so the order never decides.
    public static func newest(in json: String, current: String, repo: String) -> UpdateLookup {
        struct Release: Decodable { var tagName: String; var isDraft: Bool }
        guard let now = SemVer(current), let list = try? JSONDecoder().decode([Release].self, from: Data(json.utf8)) else { return .failed }
        let best = list.filter { !$0.isDraft }
            .compactMap { r in SemVer(r.tagName).map { (tag: r.tagName, version: $0) } }
            .max { $0.version != $1.version ? $0.version < $1.version : Array($0.tag.utf8).lexicographicallyPrecedes(Array($1.tag.utf8)) }
        guard let best, best.version > now else { return .upToDate }
        guard let url = pageURL(repo: repo, tag: best.tag) else { return .failed }
        return .offer(UpdateOffer(tag: best.tag, url: url))
    }
}

/// Whether the Overview shows the update line: an offer the user has not closed. A closed tag hides only offers that are
/// not newer than it; a newer release brings the line back.
public func updateLineShows(offer: UpdateOffer?, dismissedTag: String?) -> Bool {
    guard let offer else { return false }
    guard let closed = dismissedTag.flatMap(SemVer.init), let offered = SemVer(offer.tag) else { return true }
    return offered > closed
}
