import Foundation

// Keeps one risk comment per PR. The comment is found by its hidden marker and by the author, so a human
// who quoted the marker is never edited, and it is edited in place with PATCH. Never `gh pr comment --edit-last`:
// the dispatcher acts as the owner and that would edit the owner's own last comment.
// The body and its hash come ready from the render step; this file only finds, edits or posts.

/// The first characters of every risk comment body.
public let RISK_COMMENT_MARKER = "<!-- cherry-flow:risk v1"

public enum RiskCommentResult: Equatable, Sendable {
    /// The stored hash matches the body: nothing was sent.
    case unchanged
    case edited(Int)
    case posted(Int)
    /// GitHub limited the rate (403 or 429): try again after this many seconds.
    case retryLater(Int)
    case failed(String)
}

/// Seconds to wait after a 403 or 429 that names no `Retry-After`.
let RISK_COMMENT_DEFAULT_WAIT = 60

/// Finds, edits or posts the risk comment of one PR, with at most one write that succeeds or is rate limited.
/// On success `state.comments[prURL]` holds the comment id, the body hash and the head it was written for.
public func upsertRiskComment(repo: String, number: Int, prURL: String, body: String, bodyHash: String, head: String,
                              state: inout RiskState, runner: any CommandRunner) -> RiskCommentResult {
    if let saved = state.comments[prURL], saved.bodyHash == bodyHash {
        state.comments[prURL]?.head = head
        return .unchanged
    }

    // The body goes through a file so its size and characters never meet the command line.
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-risk-comment-\(UUID().uuidString).md")
    do { try body.write(to: file, atomically: true, encoding: .utf8) } catch {
        return .failed("could not write the comment body to a temporary file: \(error.localizedDescription)")
    }
    defer { try? FileManager.default.removeItem(at: file) }

    func save(_ id: Int) { state.comments[prURL] = RiskComment(id: id, bodyHash: bodyHash, head: head) }

    if let saved = state.comments[prURL] {
        switch riskWrite(["-X", "PATCH", "repos/\(repo)/issues/comments/\(saved.id)"], file, runner) {
        case .ok(let id): save(id ?? saved.id); return .edited(id ?? saved.id)
        case .notFound: state.comments[prURL] = nil  // deleted on GitHub: look again, then post
        case .limited(let s): return .retryLater(s)
        case .failed(let why): return .failed(why)
        }
    }

    let found: Int?
    switch findRiskComment(repo: repo, number: number, runner: runner) {
    case .success(let id): found = id
    case .failure(let stop): return stop.result
    }

    if let id = found {
        switch riskWrite(["-X", "PATCH", "repos/\(repo)/issues/comments/\(id)"], file, runner) {
        case .ok(let got): save(got ?? id); return .edited(got ?? id)
        case .notFound: return .failed("comment \(id) vanished while it was being edited")
        case .limited(let s): return .retryLater(s)
        case .failed(let why): return .failed(why)
        }
    }

    switch riskWrite(["-X", "POST", "repos/\(repo)/issues/\(number)/comments"], file, runner) {
    case .ok(let id?): save(id); return .posted(id)
    case .ok(nil): return .failed("GitHub posted the comment but its id could not be read")
    case .notFound: return .failed("PR \(repo)#\(number) not found")
    case .limited(let s): return .retryLater(s)
    case .failed(let why): return .failed(why)
    }
}

private enum RiskWriteOutcome { case ok(Int?), notFound, limited(Int), failed(String) }

private struct RiskCommentStop: Error { var result: RiskCommentResult }

/// The id of the newest comment on the PR that starts with the marker and was written by the signed-in user.
/// Reads every page: a comment past the first page would otherwise be posted a second time.
private func findRiskComment(repo: String, number: Int, runner: any CommandRunner) -> Result<Int?, RiskCommentStop> {
    let here = FileManager.default.temporaryDirectory
    let user = runner.run(["gh", "api", "user", "--jq", ".login"], in: here)
    guard user.status == 0 else { return .failure(readStop(user, "gh api user")) }
    let login = user.out.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !login.isEmpty else { return .failure(RiskCommentStop(result: .failed("gh api user returned no login"))) }

    let path = "repos/\(repo)/issues/\(number)/comments"
    let list = runner.run(["gh", "api", "--paginate", "--slurp", path], in: here)
    guard list.status == 0 else { return .failure(readStop(list, "gh api \(path)")) }

    struct Comment: Decodable { struct User: Decodable { var login: String }; var id: Int; var user: User?; var body: String? }
    guard let pages = try? JSONDecoder().decode([[Comment]].self, from: Data(list.out.utf8)) else {
        return .failure(RiskCommentStop(result: .failed("could not read the comments of \(repo)#\(number)")))
    }
    let mine = pages.joined().filter { c in
        c.user?.login == login && (c.body ?? "").drop { $0.isWhitespace }.hasPrefix(RISK_COMMENT_MARKER)
    }
    return .success(mine.last?.id)
}

private func readStop(_ r: CommandResult, _ what: String) -> RiskCommentStop {
    let (status, headers) = httpHead(r)
    if status == 403 || status == 429 { return RiskCommentStop(result: .retryLater(retryAfter(headers))) }
    return RiskCommentStop(result: .failed("\(what) failed: \(message(r))"))
}

/// One PATCH or POST with the body file. `--include` prints the status line and headers, so `Retry-After` can be read.
private func riskWrite(_ args: [String], _ file: URL, _ runner: any CommandRunner) -> RiskWriteOutcome {
    let r = runner.run(["gh", "api", "--include"] + args + ["-F", "body=@\(file.path)"], in: FileManager.default.temporaryDirectory)
    let (status, headers) = httpHead(r)
    if status == 403 || status == 429 { return .limited(retryAfter(headers)) }
    if status == 404 { return .notFound }
    guard r.status == 0 else { return .failed("gh api \(args.joined(separator: " ")) failed: \(message(r))") }
    struct Created: Decodable { var id: Int }
    return .ok(try? JSONDecoder().decode(Created.self, from: Data(responseBody(r.out).utf8)).id)
}

/// The HTTP status and lower-cased headers from `--include` output, or the `(HTTP nnn)` gh prints on failure.
private func httpHead(_ r: CommandResult) -> (Int?, [String: String]) {
    var status: Int?
    var headers: [String: String] = [:]
    let lines = r.out.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
    if let first = lines.first, first.hasPrefix("HTTP/") {
        status = first.split(separator: " ").dropFirst().first.flatMap { Int($0) }
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }
    if status == nil, let range = r.err.range(of: #"HTTP (\d{3})"#, options: .regularExpression) {
        status = Int(r.err[range].dropFirst(5))
    }
    return (status, headers)
}

/// `Retry-After` in seconds; GitHub sends seconds, anything else falls back to a minute.
private func retryAfter(_ headers: [String: String]) -> Int {
    headers["retry-after"].flatMap { Int($0) }.map { max($0, 1) } ?? RISK_COMMENT_DEFAULT_WAIT
}

private func responseBody(_ out: String) -> String {
    let text = out.replacingOccurrences(of: "\r\n", with: "\n")
    guard text.hasPrefix("HTTP/"), let gap = text.range(of: "\n\n") else { return text }
    return String(text[gap.upperBound...])
}

private func message(_ r: CommandResult) -> String {
    let err = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
    return err.isEmpty ? responseBody(r.out).trimmingCharacters(in: .whitespacesAndNewlines) : err
}
