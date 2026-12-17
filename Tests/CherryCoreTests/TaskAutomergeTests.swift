import Foundation
import Testing
@testable import CherryCore

// CF-391: in a single PR deliverable, a task PR whose target is not the repo's base merges by itself once every check is
// green. The shell is faked; every command is recorded.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    init(_ rules: [([String], CommandResult)]) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 0, out: "", err: "")
    }
    func ran(_ prefix: [String]) -> Bool { commands.contains { $0.starts(with: prefix) } }
    var merged: Bool { ran(["gh", "pr", "merge"]) }
}
private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }

private let repo = "acme/garden-app"
private let head = "1111111aaaaaaa"
private let mergeSHA = "9999999fffffff"
private let green = #"[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"StatusContext","context":"ci/lint","state":"SUCCESS"}]"#

private func view(head: String = head, review: String = "", checks: String = green, state: String = "OPEN", base: String = "feature/saved-cart") -> String {
    #"{"headRefOid":"\#(head)","reviewDecision":"\#(review)","statusCheckRollup":\#(checks),"state":"\#(state)","baseRefName":"\#(base)"}"#
}

private func gh(_ prView: String, base: String = "main") -> FakeGh {
    FakeGh([(["gh", "repo", "view"], ok(#"{"defaultBranchRef":{"name":"\#(base)"}}"#)),
            (["gh", "pr", "view", "7", "--repo", repo, "--json", "headRefOid,reviewDecision,statusCheckRollup,state,baseRefName"], ok(prView)),
            (["gh", "pr", "merge"], ok()),
            (["gh", "pr", "view", "7", "--repo", repo, "--json", "state,mergeCommit"], ok(#"{"state":"MERGED","mergeCommit":{"oid":"\#(mergeSHA)"}}"#))])
}

private func run(_ fake: FakeGh, singlePR: Bool = true, base: String? = nil, expected: String = head) -> TaskAutomergeOutcome {
    taskAutomerge(repo: repo, number: 7, expectedHead: expected, singlePR: singlePR, base: base, runner: fake)
}

@Suite struct TaskAutomergeTests {
    @Test("CF-391 AC1 a task PR into the feature branch with green checks merges with --merge and --match-head-commit")
    func mergesGreenTaskPR() {
        let fake = gh(view())
        let out = run(fake)
        #expect(out.merged)
        #expect(fake.commands.contains(["gh", "pr", "merge", "7", "--repo", repo, "--merge", "--match-head-commit", head]))
        #expect(out.line == "Automerged: acme/garden-app#7@\(mergeSHA)")
        // It read the PR before merging, with exactly the fields the card names.
        let read = fake.commands.firstIndex { $0.contains("headRefOid,reviewDecision,statusCheckRollup,state,baseRefName") }
        let merge = fake.commands.firstIndex { $0.starts(with: ["gh", "pr", "merge"]) }
        #expect(read != nil && merge != nil && read! < merge!)
    }

    @Test("CF-391 AC1 never --admin, --squash, --rebase or --auto") func onlyMergeCommit() {
        let fake = gh(view())
        _ = run(fake)
        let merge = fake.commands.first { $0.starts(with: ["gh", "pr", "merge"]) } ?? []
        for flag in ["--admin", "--squash", "--rebase", "--auto", "-s", "-r"] { #expect(!merge.contains(flag), "\(flag)") }
    }

    @Test("CF-391 AC1 the configured base wins over the default branch") func configuredBase() {
        // The repo's default branch is develop, but the config says release: a PR into develop is a task PR.
        let fake = gh(view(base: "develop"), base: "develop")
        let out = run(fake, base: "release")
        #expect(out.merged)
        #expect(!fake.ran(["gh", "repo", "view"]))
    }

    @Test("CF-391 AC2 a PR into the configured base never merges, even when green", arguments: [nil, "main"] as [String?])
    func baseNeverMerges(_ configured: String?) {
        let fake = gh(view(base: "main"))
        let out = run(fake, base: configured)
        #expect(!out.merged && !fake.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: it targets the base branch main, so it waits for approve acme/garden-app@<sha>")
    }

    @Test("CF-391 AC2 the base is read with gh repo view --json defaultBranchRef when no base is configured") func readsDefaultBranch() {
        let fake = gh(view())
        _ = run(fake)
        #expect(fake.commands.contains(["gh", "repo", "view", repo, "--json", "defaultBranchRef"]))
    }

    @Test("CF-391 AC2 an unknown base never merges") func unknownBase() {
        let fake = FakeGh([(["gh", "repo", "view"], fail("Could not resolve to a Repository")),
                           (["gh", "pr", "view"], ok(view()))])
        let out = run(fake)
        #expect(!fake.merged)
        #expect(out.line?.hasPrefix("Not automerged: acme/garden-app#7: the base branch could not be read") == true)
    }

    @Test("CF-391 AC3 a red check holds the merge and says which") func redCheck() {
        let checks = #"[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"FAILURE"}]"#
        let fake = gh(view(checks: checks))
        let out = run(fake)
        #expect(!fake.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: check test is FAILURE")
    }

    @Test("CF-391 AC3 a red status context holds the merge") func redStatus() {
        let checks = #"[{"__typename":"StatusContext","context":"ci/lint","state":"ERROR"}]"#
        let fake = gh(view(checks: checks))
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: check ci/lint is ERROR")
        #expect(!fake.merged)
    }

    @Test("CF-391 AC3 a pending check holds the merge", arguments: [
        #"[{"__typename":"CheckRun","name":"test","status":"IN_PROGRESS","conclusion":""}]"#,
        #"[{"__typename":"CheckRun","name":"test","status":"QUEUED","conclusion":null}]"#,
        #"[{"__typename":"StatusContext","context":"test","state":"PENDING"}]"#,
    ])
    func pendingCheck(_ checks: String) {
        let fake = gh(view(checks: checks))
        let out = run(fake)
        #expect(!fake.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: check test is still pending")
    }

    @Test("CF-391 AC3 a skipped check is not green") func skippedCheck() {
        let checks = #"[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SKIPPED"}]"#
        let fake = gh(view(checks: checks))
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: check test is SKIPPED")
        #expect(!fake.merged)
    }

    @Test("CF-391 AC3 no checks at all is not green", arguments: ["[]", "null"])
    func noChecks(_ checks: String) {
        let fake = gh(view(checks: checks))
        let out = run(fake)
        #expect(!fake.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: the repo has no checks on this PR, and an empty green does not count")
    }

    @Test("CF-391 AC3 CHANGES_REQUESTED holds the merge") func changesRequested() {
        let fake = gh(view(review: "CHANGES_REQUESTED"))
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: a review requested changes")
        #expect(!fake.merged)
    }

    @Test("CF-391 AC3 a head other than the expected one holds the merge") func headMoved() {
        let fake = gh(view(head: "2222222bbbbbbb"))
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: head is 2222222bbbbbbb, expected \(head)")
        #expect(!fake.merged)
    }

    @Test("CF-391 AC3 a closed or merged PR is left alone", arguments: ["CLOSED", "MERGED"])
    func notOpen(_ state: String) {
        let fake = gh(view(state: state))
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: the PR is \(state), not OPEN")
        #expect(!fake.merged)
    }

    @Test("CF-391 AC3 an unreadable PR view holds the merge") func unreadable() {
        let fake = FakeGh([(["gh", "repo", "view"], ok(#"{"defaultBranchRef":{"name":"main"}}"#)),
                           (["gh", "pr", "view"], fail("HTTP 502"))])
        let out = run(fake)
        #expect(!fake.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: the PR could not be read: HTTP 502")
    }

    @Test("CF-391 AC3 a failed gh pr merge is reported, not retried") func mergeFails() {
        let fake = gh(view())
        fake.rules.insert((["gh", "pr", "merge"], fail("Head branch was modified")), at: 0)
        let out = run(fake)
        #expect(!out.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: gh pr merge failed: Head branch was modified")
        #expect(fake.commands.filter { $0.starts(with: ["gh", "pr", "merge"]) }.count == 1)
    }

    @Test("CF-391 AC4 with Single PR off nothing runs and nothing is written") func modeOff() {
        let fake = gh(view())
        let out = run(fake, singlePR: false)
        #expect(!out.merged && out.line == nil)
        #expect(fake.commands.isEmpty)
    }

    @Test("CF-391 the decision alone, in the card's order") func decisionOrder() {
        let v = TaskPRView(headRefOid: head, reviewDecision: "CHANGES_REQUESTED", checks: [], state: "OPEN", baseRefName: "main")
        // Base wins over every other reason: such a PR is never a task PR to merge.
        #expect(taskAutomergeDecision(singlePR: true, base: "main", expectedHead: "other", view: v) == .targetsBase("main"))
        #expect(taskAutomergeDecision(singlePR: false, base: "main", expectedHead: head, view: v) == .modeOff)
        let ready = TaskPRView(headRefOid: head, reviewDecision: "APPROVED",
                               checks: [TaskPRCheck(name: "test", status: "COMPLETED", conclusion: "SUCCESS", state: nil)],
                               state: "OPEN", baseRefName: "feature/x")
        #expect(taskAutomergeDecision(singlePR: true, base: "main", expectedHead: head, view: ready) == .merge)
    }
}

@Suite struct TaskAutomergeTextTests {
    @Test("CF-391 the card lines stay English and are listed as machine-read") func machineRead() throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/TaskAutomerge.swift"), allow: "TaskAutomerge")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/TaskAutomerge.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}

@Suite struct TaskAutomergeCommandTests {
    @Test("CF-391 cherry-flow automerge prints the card line and exits 0 when merged") func merged() {
        let fake = gh(view())
        let r = runAutomergeCommand(["automerge", "acme/garden-app#7", "--head", head, "--single-pr", "on"], runner: fake)
        #expect(r.code == 0 && r.output == "Automerged: acme/garden-app#7@\(mergeSHA)")
    }

    @Test("CF-391 cherry-flow automerge exits 1 with the reason when nothing merged") func held() {
        let fake = gh(view(base: "main"))
        let r = runAutomergeCommand(["automerge", "acme/garden-app#7", "--head", head, "--single-pr", "on", "--base", "main"], runner: fake)
        #expect(r.code == 1 && r.output.hasPrefix("Not automerged: acme/garden-app#7: it targets the base branch main"))
        #expect(!fake.merged)
    }

    @Test("CF-391 AC4 cherry-flow automerge with --single-pr off runs nothing") func off() {
        let fake = gh(view())
        let r = runAutomergeCommand(["automerge", "acme/garden-app#7", "--head", head, "--single-pr", "off"], runner: fake)
        #expect(r.code == 1 && fake.commands.isEmpty)
        #expect(!r.output.hasPrefix("Automerged:"))
    }

    @Test("CF-391 wrong use exits 2 and runs nothing", arguments: [
        ["automerge"], ["automerge", "acme/garden-app#7"], ["automerge", "acme/garden-app", "--head", "abc", "--single-pr", "on"],
        ["automerge", "acme/garden-app#7", "--head", "abc"], ["automerge", "acme/garden-app#7", "--head", "abc", "--single-pr", "maybe"],
        ["automerge", "acme/garden-app#x", "--head", "abc", "--single-pr", "on"], ["automerge", "acme/garden-app#7", "--head", "--single-pr", "on"],
    ])
    func usage(_ args: [String]) {
        let fake = gh(view())
        #expect(runAutomergeCommand(args, runner: fake).code == 2)
        #expect(fake.commands.isEmpty)
    }
}
