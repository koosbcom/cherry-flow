import Foundation
import Testing
@testable import CherryCore

// Invented repo, PR and users. The fake answers each `gh api` call by its method and path and records
// every call with the body file's text, read while the file still exists.

private let repo = "acme/garden-api"
private let prURL = "https://github.com/acme/garden-api/pull/7"
private let marker = "<!-- cherry-flow:risk v1 -->"
private let body = "\(marker)\n## Risk\nLow."

private final class FakeGh: CommandRunner, @unchecked Sendable {
    struct Call { var args: [String]; var method: String; var path: String; var body: String? }
    var calls: [Call] = []
    var login = "dispatch-bot"
    /// Pages of `GET repos/…/issues/7/comments`, as `--paginate --slurp` prints them.
    var pages: [[(id: Int, login: String, body: String)]] = [[]]
    /// Answer for a write, keyed by `"<METHOD> <path>"`; a missing key answers 200 with the id 900.
    var writes: [String: CommandResult] = [:]

    func run(_ args: [String], in dir: URL) -> CommandResult {
        let method = args.firstIndex(of: "-X").map { args[$0 + 1] } ?? "GET"
        let path = args.dropFirst(2).first { $0.hasPrefix("repos/") || $0 == "user" } ?? ""
        let bodyArg = args.first { $0.hasPrefix("body=@") }
        let text = bodyArg.flatMap { try? String(contentsOfFile: String($0.dropFirst("body=@".count)), encoding: .utf8) }
        calls.append(Call(args: args, method: method, path: path, body: text))
        guard args.starts(with: ["gh", "api"]) else { return CommandResult(status: 1, out: "", err: "not gh api") }
        if path == "user" { return CommandResult(status: 0, out: login + "\n", err: "") }
        if method == "GET" {
            let json = pages.map { page in
                "[" + page.map { #"{"id":\#($0.id),"user":{"login":"\#($0.login)"},"body":\#(quoted($0.body))}"# }.joined(separator: ",") + "]"
            }
            return CommandResult(status: 0, out: "[" + json.joined(separator: ",") + "]", err: "")
        }
        return writes["\(method) \(path)"] ?? http(200, #"{"id":900}"#)
    }

    var writeCalls: [Call] { calls.filter { $0.method != "GET" } }
}

private func quoted(_ s: String) -> String {
    String(data: try! JSONEncoder().encode(s), encoding: .utf8)!
}

/// What `gh api --include` prints: the status line and headers, a blank line, then the body.
private func http(_ status: Int, _ json: String, headers: [String] = []) -> CommandResult {
    let reason = [200: "OK", 201: "Created", 404: "Not Found", 403: "Forbidden", 429: "Too Many Requests"][status] ?? ""
    let out = (["HTTP/2.0 \(status) \(reason)", "Content-Type: application/json"] + headers).joined(separator: "\r\n") + "\r\n\r\n" + json
    let ok = (200..<300).contains(status)
    return CommandResult(status: ok ? 0 : 1, out: out, err: ok ? "" : "gh: \(reason) (HTTP \(status))")
}

@Suite struct RiskCommentUpsertTests {
    @Test("first comment is posted")
    func firstCommentIsPosted() {
        let gh = FakeGh()
        gh.writes["POST repos/\(repo)/issues/7/comments"] = http(201, #"{"id":501}"#)
        var state = RiskState()
        let r = upsertRiskComment(repo: repo, number: 7, prURL: prURL, body: body, bodyHash: "h1", head: "abc", state: &state, runner: gh)
        #expect(r == .posted(501))
        #expect(gh.writeCalls.map(\.method) == ["POST"])
        #expect(gh.writeCalls.first?.body == body)
        #expect(state.comments[prURL] == RiskComment(id: 501, bodyHash: "h1", head: "abc"))
    }

    @Test("marker on page two is edited, human comment untouched")
    func markerOnPageTwoIsEdited() {
        let gh = FakeGh()
        gh.pages = [
            [(id: 11, login: "gardener", body: "\(marker)\nI copied this from the bot"), (id: 12, login: "gardener", body: "Looks good")],
            [(id: 21, login: "dispatch-bot", body: "Tests passed"), (id: 22, login: "dispatch-bot", body: "\(marker)\n## Risk\nHigh.")],
        ]
        gh.writes["PATCH repos/\(repo)/issues/comments/22"] = http(200, #"{"id":22}"#)
        var state = RiskState()
        let r = upsertRiskComment(repo: repo, number: 7, prURL: prURL, body: body, bodyHash: "h2", head: "def", state: &state, runner: gh)
        #expect(r == .edited(22))
        #expect(gh.calls.contains { $0.method == "GET" && $0.args.contains("--paginate") && $0.path == "repos/\(repo)/issues/7/comments" })
        #expect(gh.writeCalls.map { "\($0.method) \($0.path)" } == ["PATCH repos/\(repo)/issues/comments/22"])
        #expect(gh.writeCalls.first?.body == body)
        #expect(state.comments[prURL] == RiskComment(id: 22, bodyHash: "h2", head: "def"))
    }

    @Test("unchanged body writes nothing")
    func unchangedBodyWritesNothing() {
        let gh = FakeGh()
        var state = RiskState(comments: [prURL: RiskComment(id: 22, bodyHash: "h3", head: "abc")])
        let r = upsertRiskComment(repo: repo, number: 7, prURL: prURL, body: body, bodyHash: "h3", head: "abc", state: &state, runner: gh)
        #expect(r == .unchanged)
        #expect(gh.calls.isEmpty)
        #expect(state.comments[prURL]?.id == 22)
    }

    @Test("deleted comment is posted again")
    func deletedCommentIsPostedAgain() {
        let gh = FakeGh()
        gh.writes["PATCH repos/\(repo)/issues/comments/22"] = http(404, #"{"message":"Not Found"}"#)
        gh.writes["POST repos/\(repo)/issues/7/comments"] = http(201, #"{"id":502}"#)
        var state = RiskState(comments: [prURL: RiskComment(id: 22, bodyHash: "old", head: "abc")])
        let r = upsertRiskComment(repo: repo, number: 7, prURL: prURL, body: body, bodyHash: "h4", head: "def", state: &state, runner: gh)
        #expect(r == .posted(502))
        #expect(gh.calls.contains { $0.method == "GET" && $0.path == "repos/\(repo)/issues/7/comments" })
        #expect(gh.writeCalls.map { "\($0.method) \($0.path)" } == ["PATCH repos/\(repo)/issues/comments/22", "POST repos/\(repo)/issues/7/comments"])
        #expect(state.comments[prURL] == RiskComment(id: 502, bodyHash: "h4", head: "def"))
    }

    @Test("rate limit waits")
    func rateLimitWaits() {
        let gh = FakeGh()
        gh.writes["POST repos/\(repo)/issues/7/comments"] = http(429, #"{"message":"rate limited"}"#, headers: ["Retry-After: 30"])
        var state = RiskState()
        let r = upsertRiskComment(repo: repo, number: 7, prURL: prURL, body: body, bodyHash: "h5", head: "abc", state: &state, runner: gh)
        #expect(r == .retryLater(30))
        #expect(gh.writeCalls.count == 1)
        #expect(state.comments[prURL] == nil)
        #expect(!gh.calls.contains { $0.args.contains("--edit-last") })

        // A stored id that hits a 403 with no Retry-After waits the default minute and does not search or post.
        let gh2 = FakeGh()
        gh2.writes["PATCH repos/\(repo)/issues/comments/22"] = http(403, #"{"message":"secondary rate limit"}"#)
        var state2 = RiskState(comments: [prURL: RiskComment(id: 22, bodyHash: "old", head: "abc")])
        let r2 = upsertRiskComment(repo: repo, number: 7, prURL: prURL, body: body, bodyHash: "h5", head: "abc", state: &state2, runner: gh2)
        #expect(r2 == .retryLater(60))
        #expect(gh2.writeCalls.count == 1)
        #expect(!gh2.calls.contains { $0.method == "GET" })
        #expect(state2.comments[prURL]?.bodyHash == "old")
    }
}
