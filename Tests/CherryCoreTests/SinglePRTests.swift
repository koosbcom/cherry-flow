import Foundation
import Testing
@testable import CherryCore

// CF-274: the single PR per repo. The shell is faked; every command is recorded.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    var bodies: [String] = []
    init(_ rules: [([String], CommandResult)]) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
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
