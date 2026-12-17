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
private let head = String(repeating: "1a", count: 20)
private let mergeSHA = String(repeating: "9f", count: 20)
private let otherHead = String(repeating: "2b", count: 20)
private let green = #"[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"StatusContext","context":"ci/lint","state":"SUCCESS"}]"#

private func view(head: String = head, review: String = "", checks: String = green, state: String = "OPEN", base: String = "feature/saved-cart") -> String {
    #"{"headRefOid":"\#(head)","reviewDecision":"\#(review)","statusCheckRollup":\#(checks),"state":"\#(state)","baseRefName":"\#(base)"}"#
}

private func gh(_ prView: String, base: String = "main") -> FakeGh {
    FakeGh([(["gh", "repo", "view"], ok(#"{"defaultBranchRef":{"name":"\#(base)"}}"#)),
            (["gh", "pr", "view", "7", "--repo", repo, "--json", "headRefOid,reviewDecision,statusCheckRollup,state,baseRefName"], ok(prView)),
            (["gh", "api", "graphql"], ok(#"{"data":{"repository":{"mergeQueue":null}}}"#)),
            (["gh", "pr", "merge"], ok()),
            (["gh", "pr", "view", "7", "--repo", repo, "--json", "state,mergeCommit"], ok(#"{"state":"MERGED","mergeCommit":{"oid":"\#(mergeSHA)"}}"#))])
}

private func run(_ fake: FakeGh, singlePR: Bool = true, base: String? = nil, expected: String = head,
                 ledger: AutomergeLedger = MemoryAutomergeLedger()) -> TaskAutomergeOutcome {
    taskAutomerge(repo: repo, number: 7, expectedHead: expected, singlePR: singlePR, base: base, runner: fake, ledger: ledger)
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
        let fake = gh(view(head: otherHead))
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: head is \(otherHead), expected \(head)")
        #expect(!fake.merged)
    }

    @Test("CF-391 AC3 a closed PR is left alone", arguments: ["CLOSED"])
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

    @Test("CF-391 round 3 F10 a target with a merge queue, of any method, is never merged", arguments: ["MERGE", "SQUASH", "REBASE"])
    func queueNeverMerges(_ method: String) {
        let fake = gh(view())
        fake.rules.insert((["gh", "api", "graphql"], ok(#"{"data":{"repository":{"mergeQueue":{"configuration":{"mergeMethod":"\#(method)"}}}}}"#)), at: 0)
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: feature/saved-cart uses a merge queue")
        #expect(!fake.merged)
        let q = fake.commands.first { $0.starts(with: ["gh", "api", "graphql"]) } ?? []
        #expect(q.contains("branch=feature/saved-cart") && q.contains("owner=acme") && q.contains("name=garden-app"))
    }

    @Test("CF-391 round 3 F11 an attempt that cannot be recorded is never merged") func markFails() {
        final class Broken: AutomergeLedger, @unchecked Sendable {
            func mark(repo: String, number: Int, head: String) -> Bool { false }
            func has(repo: String, number: Int, head: String) -> Bool { false }
            func clear(repo: String, number: Int, head: String) {}
        }
        let fake = gh(view())
        let out = run(fake, ledger: Broken())
        #expect(!out.merged && !fake.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: the attempt could not be recorded")
    }

    @Test("CF-391 round 3 F11 the file ledger says when it cannot write") func fileMarkFails() throws {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("cf391-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        // The folder path is a file, so nothing can be written under it.
        #expect(FileAutomergeLedger(folder: blocker).mark(repo: repo, number: 7, head: head) == false)
        #expect(MemoryAutomergeLedger().mark(repo: repo, number: 7, head: head))
    }

    @Test("CF-391 round 1 F3 an unreadable merge queue holds the merge") func queueUnreadable() {
        let fake = gh(view())
        fake.rules.insert((["gh", "api", "graphql"], fail("HTTP 502")), at: 0)
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: the merge queue could not be read: HTTP 502")
        #expect(!fake.merged)
    }

    @Test("CF-391 round 1 F4 a merge that leaves the PR open is not Automerged") func stillOpenAfterMerge() {
        let fake = gh(view())
        fake.rules.insert((["gh", "pr", "view", "7", "--repo", repo, "--json", "state,mergeCommit"], ok(#"{"state":"OPEN","mergeCommit":null}"#)), at: 0)
        let out = run(fake)
        #expect(!out.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: gh pr merge returned, but the PR is OPEN")
    }

    @Test("CF-391 round 1 F4 a post-merge read that keeps failing gives no Automerged line and says to run it again") func unconfirmed() {
        let fake = gh(view())
        fake.rules.insert((["gh", "pr", "view", "7", "--repo", repo, "--json", "state,mergeCommit"], fail("HTTP 502")), at: 0)
        let out = run(fake)
        #expect(!out.merged)
        #expect(out.line == "Merge not confirmed: acme/garden-app#7: the merge commit could not be read (HTTP 502); run cherry-flow automerge again to record it")
        #expect(fake.commands.filter { $0.contains("state,mergeCommit") }.count == 3)
    }

    @Test("CF-391 round 1 F4 a run after an unconfirmed merge recovers the record, without merging again") func recovers() {
        // The first run sent the merge, then could not read it back.
        let ledger = MemoryAutomergeLedger()
        let first = gh(view())
        first.rules.insert((["gh", "pr", "view", "7", "--repo", repo, "--json", "state,mergeCommit"], fail("HTTP 502")), at: 0)
        #expect(run(first, ledger: ledger).line?.hasPrefix("Merge not confirmed:") == true)
        let fake = gh(view(state: "MERGED"))
        let out = run(fake, ledger: ledger)
        #expect(out.merged && !fake.merged)
        #expect(out.line == "Automerged: acme/garden-app#7@\(mergeSHA)")
        // Recorded once: a third run has nothing to recover.
        #expect(run(gh(view(state: "MERGED")), ledger: ledger).line == "Not automerged: acme/garden-app#7: the PR is MERGED, not OPEN")
    }

    @Test("CF-391 round 2 F9 a PR merged without an automerge attempt is never recorded as Automerged") func noAttemptNoRecovery() {
        let fake = gh(view(review: "CHANGES_REQUESTED", checks: "[]", state: "MERGED"))
        let out = run(fake)
        #expect(!out.merged && !fake.merged)
        #expect(out.line == "Not automerged: acme/garden-app#7: the PR is MERGED, not OPEN")
    }

    @Test("CF-391 round 2 F9 the attempt is bound to the PR and its head") func attemptBound() {
        let ledger = MemoryAutomergeLedger()
        _ = ledger.mark(repo: repo, number: 8, head: head)
        _ = ledger.mark(repo: repo, number: 7, head: otherHead)
        #expect(!run(gh(view(state: "MERGED")), ledger: ledger).merged)
    }

    @Test("CF-391 round 2 F9 the file ledger keeps an attempt across runs and forgets it when cleared") func fileLedger() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf391-ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = FileAutomergeLedger(folder: dir)
        #expect(a.mark(repo: repo, number: 7, head: head))
        #expect(FileAutomergeLedger(folder: dir).has(repo: repo, number: 7, head: head))
        #expect(!FileAutomergeLedger(folder: dir).has(repo: repo, number: 7, head: otherHead))
        a.clear(repo: repo, number: 7, head: head)
        #expect(!FileAutomergeLedger(folder: dir).has(repo: repo, number: 7, head: head))
    }

    @Test("CF-391 round 1 F4 a merged PR on another head, or into the base, is not recorded as Automerged") func noFalseRecovery() {
        #expect(run(gh(view(head: otherHead, state: "MERGED"))).line == "Not automerged: acme/garden-app#7: the PR is MERGED, not OPEN")
        #expect(run(gh(view(state: "MERGED", base: "main"))).merged == false)
    }

    @Test("CF-391 round 1 F5 a check that ends NEUTRAL is not green") func neutralCheck() {
        let checks = #"[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"NEUTRAL"}]"#
        let fake = gh(view(checks: checks))
        #expect(run(fake).line == "Not automerged: acme/garden-app#7: check test is NEUTRAL")
        #expect(!fake.merged)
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
        let r = runAutomergeCommand(["automerge", "acme/garden-app#7", "--head", head, "--single-pr", "on"], runner: fake, ledger: MemoryAutomergeLedger())
        #expect(r.code == 0 && r.output == "Automerged: acme/garden-app#7@\(mergeSHA)")
    }

    @Test("CF-391 cherry-flow automerge exits 1 with the reason when nothing merged") func held() {
        let fake = gh(view(base: "main"))
        let r = runAutomergeCommand(["automerge", "acme/garden-app#7", "--head", head, "--single-pr", "on", "--base", "main"], runner: fake, ledger: MemoryAutomergeLedger())
        #expect(r.code == 1 && r.output.hasPrefix("Not automerged: acme/garden-app#7: it targets the base branch main"))
        #expect(!fake.merged)
    }

    @Test("CF-391 AC4 cherry-flow automerge with --single-pr off runs nothing") func off() {
        let fake = gh(view())
        let r = runAutomergeCommand(["automerge", "acme/garden-app#7", "--head", head, "--single-pr", "off"], runner: fake, ledger: MemoryAutomergeLedger())
        #expect(r.code == 1 && fake.commands.isEmpty)
        #expect(!r.output.hasPrefix("Automerged:"))
    }

    @Test("CF-391 wrong use exits 2 and runs nothing", arguments: [
        ["automerge"], ["automerge", "acme/garden-app#7"], ["automerge", "acme/garden-app", "--head", "abc", "--single-pr", "on"],
        ["automerge", "acme/garden-app#7", "--head", "abc"], ["automerge", "acme/garden-app#7", "--head", "abc", "--single-pr", "maybe"],
        ["automerge", "acme/garden-app#x", "--head", "abc", "--single-pr", "on"], ["automerge", "acme/garden-app#7", "--head", "--single-pr", "on"],
        ["automerge", "acme/garden-app#7", "--head", "1a1a1a1", "--single-pr", "on"],
        ["automerge", "acme/garden-app#7", "--head", String(repeating: "1A", count: 20), "--single-pr", "on"],
    ])
    func usage(_ args: [String]) {
        let fake = gh(view())
        #expect(runAutomergeCommand(args, runner: fake, ledger: MemoryAutomergeLedger()).code == 2)
        #expect(fake.commands.isEmpty)
    }
}
