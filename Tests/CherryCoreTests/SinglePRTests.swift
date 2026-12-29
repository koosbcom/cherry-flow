import Foundation
import Testing
@testable import CherryCore

// CF-274: the single PR per repo. The shell is faked; every command is recorded.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    var bodies: [String] = []
    var handler: (([String]) -> CommandResult?)?
    init(_ rules: [([String], CommandResult)], handler: (([String]) -> CommandResult?)? = nil) { self.rules = rules; self.handler = handler }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        if let answer = handler?(args) { return answer }
        if let i = args.firstIndex(of: "--body-file"), i + 1 < args.count,
           let text = try? String(contentsOfFile: args[i + 1], encoding: .utf8) { bodies.append(text) }
        return rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 0, out: "", err: "")
    }
    func ran(_ prefix: [String]) -> Bool { commands.contains { $0.starts(with: prefix) } }
}
private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }

private let repo = "acme/garden-app"
private let branch = featureBranch("Saved cart")
private let openPR = #"[{"number":42,"url":"https://github.com/acme/garden-app/pull/42","headRefOid":"abc","isDraft":true}]"#

private func tasks() -> [SinglePRTask] {
    [SinglePRTask(card: "GA-1", title: "Cart table", pr: URL(string: "https://github.com/acme/garden-app/pull/7"),
                  commits: [SinglePRCommit(sha: "1111111aaaaaaa", subject: "test: cart table (red)"),
                            SinglePRCommit(sha: "2222222bbbbbbb", subject: "feat: cart table")],
                  reviews: 2, verdict: "approve"),
     SinglePRTask(card: "GA-2", title: "Cart screen", pr: URL(string: "https://github.com/acme/garden-app/pull/9"),
                  commits: [SinglePRCommit(sha: "3333333ccccccc", subject: "feat: cart screen")],
                  reviews: 1, verdict: "approve")]
}

@Suite struct SinglePRTests {
    @Test("S2 abre um PR draft por repo") func opensDraft() throws {
        let gh = FakeGh([(["gh", "pr", "list"], ok("[]")),
                         (["gh", "repo", "view"], ok(#"{"defaultBranchRef":{"name":"trunk"}}"#)),
                         (["gh", "pr", "create"], ok("https://github.com/acme/garden-app/pull/50\n"))])
        let body = singlePRBody(feature: "Saved cart", branch: branch, tasks: [])
        let url = try singlePREnsure(repo: repo, branch: branch, feature: "Saved cart", body: body, runner: gh)
        #expect(url.absoluteString == "https://github.com/acme/garden-app/pull/50")
        #expect(gh.ran(["gh", "pr", "list", "--repo", repo, "--head", "feature/saved-cart", "--state", "open",
                        "--json", "number,url,headRefOid,isDraft"]))
        #expect(gh.ran(["gh", "repo", "view", repo, "--json", "defaultBranchRef"]))
        let create = try #require(gh.commands.first { $0.starts(with: ["gh", "pr", "create"]) })
        #expect(create.contains("--draft"))
        #expect(create.starts(with: ["gh", "pr", "create", "--repo", repo, "--draft", "--base", "trunk", "--head", "feature/saved-cart",
                                     "--title", "Saved cart", "--body-file"]))
        #expect(gh.bodies == [body])
    }

    @Test("an accented branch reaches gh byte for byte") func accentedBranchIsExact() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("single-pr-gh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = dir.appendingPathComponent("gh"), seen = dir.appendingPathComponent("seen")
        try Data("#!/bin/sh\nprintf '%s' \"$6\" > \"$SEEN\"\necho '[]'\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let accented = "feature/decis\u{F5}es"
        let live = ProcessRunner(environment: ["PATH": dir.path + ":/usr/bin:/bin", "SEEN": seen.path])
        #expect(try singlePRFind(repo: repo, branch: accented, runner: live) == nil)
        // Bytes, not strings: Swift calls the composed and decomposed forms equal.
        #expect(try Data(contentsOf: seen) == Data(accented.utf8))
    }

    @Test("S2 não abre um segundo PR") func noSecondPR() throws {
        let gh = FakeGh([(["gh", "pr", "list"], ok(openPR))])
        let first = try singlePREnsure(repo: repo, branch: branch, feature: "Saved cart", body: "x", runner: gh)
        let second = try singlePREnsure(repo: repo, branch: branch, feature: "Saved cart", body: "x", runner: gh)
        #expect(first.absoluteString == "https://github.com/acme/garden-app/pull/42" && second == first)
        #expect(!gh.ran(["gh", "pr", "create"]))
        #expect(try singlePRFind(repo: repo, branch: branch, runner: gh)?.number == 42)
    }

    @Test("S2 corpo lista cada tarefa com commits e revisão do agente") func bodyListsTasks() throws {
        let body = singlePRBody(feature: "Saved cart", branch: branch, tasks: tasks())
        let one = try #require(body.range(of: "## GA-1: Cart table")), two = try #require(body.range(of: "## GA-2: Cart screen"))
        #expect(one.lowerBound < two.lowerBound)
        #expect(body.contains("- Task PR: https://github.com/acme/garden-app/pull/7"))
        #expect(body.contains("- Task PR: https://github.com/acme/garden-app/pull/9"))
        #expect(body.contains("`1111111` test: cart table (red)") && body.contains("`2222222` feat: cart table"))
        #expect(body.contains("`3333333` feat: cart screen"))
        #expect(!body.contains("1111111aaaaaaa"))
        #expect(body.contains("- Agent review: 2 rounds, verdict approve"))
        #expect(body.contains("- Agent review: 1 round, verdict approve"))
        #expect(body.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("Merge only at the production rollout."))
    }

    @Test("S2 commits de um PR de tarefa e corpo atualizado") func commitsAndEdit() throws {
        let json = #"{"commits":[{"oid":"1111111aaaaaaa","messageHeadline":"feat: cart table","authors":[]}]}"#
        let gh = FakeGh([(["gh", "pr", "view"], ok(json))])
        #expect(try singlePRTaskCommits(repo: repo, pr: 7, runner: gh) == [SinglePRCommit(sha: "1111111aaaaaaa", subject: "feat: cart table")])
        #expect(gh.ran(["gh", "pr", "view", "7", "--repo", repo, "--json", "commits"]))
        try singlePRUpdateBody(repo: repo, number: 42, body: "new body", runner: gh)
        #expect(gh.ran(["gh", "pr", "edit", "42", "--repo", repo, "--body-file"]))
        #expect(gh.bodies == ["new body"])
    }

    /// One GraphQL page of commits with whole messages.
    private static func graphqlPage(_ commits: [(String, String)]) -> String {
        let nodes = commits.map { sha, message in
            let text = String(decoding: try! JSONEncoder().encode(message), as: UTF8.self)
            return #"{"commit":{"oid":"\#(sha)","message":\#(text)}}"#
        }
        return #"{"data":{"repository":{"pullRequest":{"commits":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[\#(nodes.joined(separator: ","))]}}}}}"#
    }

    @Test("CF-274 a long commit subject is read whole") func longSubject() throws {
        let subject = "feat: single PR per repo, opened as a draft and updated with a section per task, never merged (GA-1)"
        let view = #"{"commits":[{"oid":"1111111aaaaaaa","messageHeadline":"feat: single PR per repo, opened as a draft and updated with a sectio…","messageBody":"…n per task, never merged (GA-1)\n\nCo-Authored-By: Someone"}]}"#
        let gh = FakeGh([(["gh", "pr", "view"], ok(view)),
                         (["gh", "api", "graphql"], ok(Self.graphqlPage([("1111111aaaaaaa", subject + "\n\nCo-Authored-By: Someone")])))])
        let commits = try singlePRTaskCommits(repo: repo, pr: 7, runner: gh)
        #expect(commits == [SinglePRCommit(sha: "1111111aaaaaaa", subject: subject)])
        let body = singlePRBody(feature: "Saved cart", branch: branch,
                                tasks: [SinglePRTask(card: "GA-1", title: "t", pr: nil, commits: commits, reviews: nil, verdict: nil)])
        #expect(body.contains("`1111111` \(subject)"))
    }

    @Test("CF-274 a subject that really ends in an ellipsis stays as written") func realEllipsis() throws {
        let view = #"{"commits":[{"oid":"2222222bbbbbbb","messageHeadline":"Update the cart…","messageBody":"…and explain the design below."}]}"#
        let gh = FakeGh([(["gh", "pr", "view"], ok(view)),
                         (["gh", "api", "graphql"], ok(Self.graphqlPage([("2222222bbbbbbb", "Update the cart…\n\n…and explain the design below.")])))])
        #expect(try singlePRTaskCommits(repo: repo, pr: 7, runner: gh) == [SinglePRCommit(sha: "2222222bbbbbbb", subject: "Update the cart…")])
    }

    @Test("CF-274 owner and name stay strings in the GraphQL call") func numericRepoName() throws {
        let view = #"{"commits":[{"oid":"3333333ccccccc","messageHeadline":"fix: cart…","messageBody":""}]}"#
        let gh = FakeGh([(["gh", "pr", "view"], ok(view)),
                         (["gh", "api", "graphql"], ok(Self.graphqlPage([("3333333ccccccc", "fix: cart…")])))])
        _ = try singlePRTaskCommits(repo: "456/123", pr: 7, runner: gh)
        let call = try #require(gh.commands.first { $0.starts(with: ["gh", "api", "graphql"]) })
        func flag(_ value: String) -> String? { call.firstIndex(of: value).map { call[$0 - 1] } }
        #expect(flag("owner=456") == "-f" && flag("name=123") == "-f" && flag("number=7") == "-F")
    }

    @Test("CF-274 a task PR with more than 100 commits lists them all") func manyCommits() throws {
        func node(_ i: Int) -> String { #"{"commit":{"oid":"\#(String(format: "%040x", i))","message":"feat: step \#(i)\nbody"}}"# }
        func page(_ range: Range<Int>, next: String?) -> String {
            let info = next.map { #"{"hasNextPage":true,"endCursor":"\#($0)"}"# } ?? #"{"hasNextPage":false,"endCursor":null}"#
            return #"{"data":{"repository":{"pullRequest":{"commits":{"pageInfo":\#(info),"nodes":[\#(range.map(node).joined(separator: ","))]}}}}}"#
        }
        let view = #"{"commits":["# + (0..<100).map { #"{"oid":"\#(String(format: "%040x", $0))","messageHeadline":"feat: step \#($0)","messageBody":""}"# }.joined(separator: ",") + "]}"
        let gh = FakeGh([(["gh", "pr", "view"], ok(view))]) { args in
            guard args.starts(with: ["gh", "api", "graphql"]) else { return nil }
            if args.contains("after=c2") { return ok(page(200..<230, next: nil)) }
            if args.contains("after=c1") { return ok(page(100..<200, next: "c2")) }
            return ok(page(0..<100, next: "c1"))
        }
        let commits = try singlePRTaskCommits(repo: repo, pr: 7, runner: gh)
        #expect(commits.count == 230)
        #expect(commits.first == SinglePRCommit(sha: String(format: "%040x", 0), subject: "feat: step 0"))
        #expect(commits.last == SinglePRCommit(sha: String(format: "%040x", 229), subject: "feat: step 229"))
        let graphql = gh.commands.filter { $0.starts(with: ["gh", "api", "graphql"]) }
        #expect(graphql.count == 3)
        #expect(graphql.allSatisfy { $0.contains("owner=acme") && $0.contains("name=garden-app") && $0.contains("number=7") })
    }

    @Test("CF-274 a task with no commits says so") func noCommits() {
        let body = singlePRBody(feature: "Saved cart", branch: branch,
                                tasks: [SinglePRTask(card: "GA-3", title: "Docs", pr: nil, commits: [], reviews: nil, verdict: nil)])
        #expect(body.contains("- Commits: none") && body.contains("- Task PR: none") && body.contains("- Agent review: not recorded"))
        #expect(machineReadStrings("SinglePR").contains("- Commits: none"))
    }

    @Test("S2 nenhum merge antes do rollout") func noMerge() throws {
        for list in ["[]", openPR] {
            let gh = FakeGh([(["gh", "pr", "list"], ok(list)),
                             (["gh", "repo", "view"], ok(#"{"defaultBranchRef":{"name":"main"}}"#)),
                             (["gh", "pr", "create"], ok("https://github.com/acme/garden-app/pull/50")),
                             (["gh", "pr", "view"], ok(#"{"commits":[]}"#))])
            let body = singlePRBody(feature: "Saved cart", branch: branch, tasks: tasks())
            _ = try singlePREnsure(repo: repo, branch: branch, feature: "Saved cart", body: body, runner: gh)
            _ = try singlePRTaskCommits(repo: repo, pr: 7, runner: gh)
            try singlePRUpdateBody(repo: repo, number: 42, body: body, runner: gh)
            #expect(!gh.commands.isEmpty)
            #expect(gh.commands.allSatisfy { !$0.contains("merge") && !$0.contains("ready") && !$0.contains("review") })
        }
        let source = try String(contentsOf: packageRoot.appendingPathComponent("Sources/CherryCore/SinglePR.swift"), encoding: .utf8)
        #expect(!source.contains("\"merge\""))
    }

    @Test("S2 erro do gh não derruba") func ghErrorsAreTyped() throws {
        let failing = FakeGh([(["gh"], fail("HTTP 401: Bad credentials"))])
        #expect(throws: SinglePRError.self) { try singlePREnsure(repo: repo, branch: branch, feature: "Saved cart", body: "x", runner: failing) }
        #expect(throws: SinglePRError.self) { try singlePRTaskCommits(repo: repo, pr: 7, runner: failing) }
        #expect(throws: SinglePRError.self) { try singlePRUpdateBody(repo: repo, number: 42, body: "x", runner: failing) }
        do { _ = try singlePRFind(repo: repo, branch: branch, runner: failing) } catch let e as SinglePRError {
            guard case .gh(_, let status, let message) = e else { Issue.record("wrong error \(e)"); return }
            #expect(status == 1 && message == "HTTP 401: Bad credentials")
        }
        let garbled = FakeGh([(["gh", "pr", "list"], ok("not json"))])
        #expect(throws: SinglePRError.self) { try singlePRFind(repo: repo, branch: branch, runner: garbled) }
        let noURL = FakeGh([(["gh", "pr", "list"], ok("[]")),
                            (["gh", "repo", "view"], ok(#"{"defaultBranchRef":{"name":"main"}}"#)),
                            (["gh", "pr", "create"], ok(""))])
        #expect(throws: SinglePRError.self) { try singlePREnsure(repo: repo, branch: branch, feature: "Saved cart", body: "x", runner: noURL) }
    }

    @Test("CF-274 the single PR's English text is listed as machine-read") func machineRead() throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/SinglePR.swift"), allow: "SinglePR")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/SinglePR.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
