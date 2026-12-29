import Foundation
import Testing
@testable import CherryCore

// CF-633: the five scenarios of "Link de teste na etapa dev" end to end, with no network. S1 goes from the planner's plan
// reply to the deliverable's infra diagram; S2 to S5 run the dev stage's panel (TestLinkScreen) over TestLinkCloud, whose
// aws, git and gh calls answer from a fake sandbox account. scripts/test-link-e2e.sh runs S2 to S5 against the real one.
// Every id, account, address and repo here is invented.

/// A fake sandbox account: the sandbox list, the access table, the expiry schedules and the stacks, plus the builder and
/// the reaper, which the test moves on by hand (the real ones run in the account, never on the Mac).
private final class FakeAccount: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    /// The text of every `file://` argument, read while the file still existed.
    var files: [String: String] = [:]
    /// cherry-preview-sandboxes, raw DynamoDB JSON per id.
    var items: [String: [String: Any]] = [:]
    /// emailHashes per id in the access table.
    var accessHashes: [String: [String]] = [:]
    /// cherry-preview-<id> -> when the schedule invokes the reaper.
    var schedules: [String: Date] = [:]
    /// Stacks cherry-preview-<id> the builder made and the reaper has not removed.
    var stacks: Set<String> = []
    var builds: [[String: String]] = []
    var reaperCalls: [String] = []
    var uploads: [String] = []
    var counter = 0
    var costAnswer = #"{"ResultsByTime":[]}"#
    let commits = ["aaaa1111bbbb2222cccc3333dddd4444eeee5555", "1234567890abcdef1234567890abcdef12345678"]

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        for arg in args where arg.hasPrefix("file://") {
            files[arg] = (try? String(contentsOfFile: String(arg.dropFirst(7)), encoding: .utf8)) ?? ""
        }
        switch args.first {
        case "git": return git(args)
        case "gh": return gh(args)
        case "aws": return aws(args)
        default: return CommandResult(status: 127, out: "", err: "unexpected \(args)")
        }
    }

    // MARK: what runs in the account

    /// The builder made the stack and wrote ready, `minutes` after the deploy began.
    func buildFinishes(_ id: String, minutes: Double) {
        guard let created = number(id, "createdAt") else { return }
        stacks.insert("cherry-preview-\(id)")
        items[id]?["status"] = ["S": "ready"]
        items[id]?["readyAt"] = ["N": String(Int(created) + Int(minutes * 60))]
    }

    /// The reaper removed the stack and everything tagged with the id, and marked the item deleted.
    func reap(_ id: String) {
        stacks.remove("cherry-preview-\(id)")
        schedules["cherry-preview-\(id)"] = nil
        accessHashes[id] = nil
        items[id]?["status"] = ["S": "deleted"]
    }

    /// The account's clock reached `date`: every schedule due by then invokes the reaper. No Mac is needed.
    func clockReaches(_ date: Date) {
        for (name, at) in schedules where at <= date { reap(String(name.dropFirst("cherry-preview-".count))) }
    }

    /// Every argument of every command, as one text.
    var everyArgument: String { commands.map { $0.joined(separator: " ") }.joined(separator: "\n") }

    // MARK: fakes

    private func number(_ id: String, _ key: String) -> Double? {
        ((items[id]?[key] as? [String: Any])?["N"] as? String).flatMap(Double.init)
    }

    private func git(_ args: [String]) -> CommandResult {
        if args.count > 3, args[1] == "init" {
            try? FileManager.default.createDirectory(atPath: args[3], withIntermediateDirectories: true)
        }
        if let i = args.firstIndex(of: "--output"), i + 1 < args.count {
            FileManager.default.createFile(atPath: args[i + 1], contents: Data("PK".utf8))
        }
        return CommandResult(status: 0, out: "", err: "")
    }

    private func gh(_ args: [String]) -> CommandResult {
        let short = args.first { $0.hasPrefix("repos/") }.map { String($0.split(separator: "/").last ?? "") } ?? ""
        guard let full = commits.first(where: { !short.isEmpty && $0.hasPrefix(short) }) else {
            return CommandResult(status: 1, out: "", err: "gh: Not Found (HTTP 404)")
        }
        return CommandResult(status: 0, out: full + "\n", err: "")
    }

    private func aws(_ args: [String]) -> CommandResult {
        let ok = { (out: String) in CommandResult(status: 0, out: out, err: "") }
        let conditionFailed = CommandResult(status: 254, out: "", err: "An error occurred (ConditionalCheckFailedException) when calling the UpdateItem operation: The conditional request failed")
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            let raw = args[i + 1]
            return raw.hasPrefix("file://") ? files[raw] : raw
        }
        func object(_ flag: String) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data((value(flag) ?? "").utf8))) as? [String: Any] ?? [:]
        }
        let key = args.count > 2 ? "\(args[1]) \(args[2])" : ""
        let id = ((object("--key")["id"] as? [String: Any])?["S"] as? String) ?? ""
        switch key {
        case "s3api put-object":
            uploads.append(value("--key") ?? "")
            return ok(#"{"ETag":"\"e1\""}"#)
        case "dynamodb update-item":
            if id == "counter#rulePriority" {
                counter += 1
                return ok(#"{"Attributes":{"rulePriority":{"N":"\#(counter)"}}}"#)
            }
            let values = object("--expression-attribute-values")
            if value("--table-name") != "cherry-preview-sandboxes" {
                accessHashes[id] = ((values[":h"] as? [String: Any])?["SS"] as? [String]) ?? []
                return ok("{}")
            }
            guard (value("--update-expression") ?? "").contains(":deleting") else { return CommandResult(status: 254, out: "", err: "unexpected \(args)") }
            guard let item = items[id], (item["status"] as? [String: Any])?["S"] as? String != "deleted" else { return conditionFailed }
            items[id]?["status"] = ["S": "deleting"]
            items[id]?["deletingAt"] = values[":now"]
            return ok("{}")
        case "dynamodb put-item":
            let item = object("--item")
            let newID = ((item["id"] as? [String: Any])?["S"] as? String) ?? ""
            guard items[newID] == nil else { return conditionFailed }
            items[newID] = item
            return ok("{}")
        case "dynamodb get-item":
            guard let item = items[id] else { return ok("{}") }
            let data = try! JSONSerialization.data(withJSONObject: ["Item": item])
            return ok(String(decoding: data, as: UTF8.self))
        case "scheduler create-schedule":
            let expression = value("--schedule-expression") ?? ""
            guard let m = expression.wholeMatch(of: #/at\((.+)\)/#), let at = scheduleDate(String(m.1)) else {
                return CommandResult(status: 254, out: "", err: "bad expression")
            }
            schedules[value("--name") ?? ""] = at
            return ok("{}")
        case "codebuild start-build":
            let list = (try? JSONSerialization.jsonObject(with: Data((value("--environment-variables-override") ?? "").utf8))) as? [[String: String]] ?? []
            builds.append(Dictionary(list.map { ($0["name"] ?? "", $0["value"] ?? "") }, uniquingKeysWith: { a, _ in a }))
            return ok(#"{"build":{"id":"cherry-preview-builder:1"}}"#)
        case "lambda invoke":
            let payload = (try? JSONSerialization.jsonObject(with: Data((value("--payload") ?? "").utf8))) as? [String: Any]
            reaperCalls.append(payload?["id"] as? String ?? "")
            return ok(#"{"StatusCode":202}"#)
        case "ce get-cost-and-usage":
            return ok(costAnswer)
        default:
            return CommandResult(status: 254, out: "", err: "unexpected \(args)")
        }
    }
}

private let environment = TestLinkEnvironment(
    profile: "sandbox-e2e", region: "us-east-1", domain: "preview.example.test",
    artifactsBucket: "cherry-preview-artifacts-111122223333", accessTable: "cherry-preview-access",
    accessKvsArn: "arn:aws:cloudfront::111122223333:key-value-store/kvs-1",
    reaper: "arn:aws:lambda:us-east-1:111122223333:function:cherry-preview-reaper",
    schedulerRoleArn: "arn:aws:iam::111122223333:role/cherry-preview-scheduler")

private let firstID = "aaaaaaaaaaaaaaaaaaaaaaaaaa"
private let secondID = "bbbbbbbbbbbbbbbbbbbbbbbbbb"
private let samplePins = ["horta/feira@aaaa111", "horta/api@1234567"]
private let inList = "e2e-a@inbox.preview.example.test"
private let outOfList = "e2e-b@inbox.preview.example.test"

/// A cloud over `account` that hands out `ids` in order, with its own scratch folder removed by `done()`.
private struct Rig {
    let account = FakeAccount()
    let scratch: URL
    let cloud: TestLinkCloud

    init(ids: [String] = [firstID, secondID]) {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cf633-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let next = IDs(ids)
        cloud = TestLinkCloud(runner: account, environment: environment, scratch: scratch, makeID: { next.take() })
    }

    func done() { try? FileManager.default.removeItem(at: scratch) }

    /// What the app does on a status tick: reads each link it follows and applies the answer.
    func tick(_ d: inout Deliverable, opening: Bool = false, now: Date) throws {
        for link in testLinksToRead(d, opening: opening, now: now) {
            let status = try cloud.status(id: link.id)
            d.applyTestLinkStatus(status.sandboxStatus, readAt: now, now: now)
        }
    }

    /// No working folder is left behind by any call.
    var scratchIsEmpty: Bool { ((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []).isEmpty }
}

private final class IDs: @unchecked Sendable {
    var ids: [String]
    init(_ ids: [String]) { self.ids = ids }
    func take() -> String { ids.isEmpty ? "" : ids.removeFirst() }
}

/// The sample app's deliverable with local approved and dev open, its card pinning `samplePins`.
private func sampleDeliverable() -> Deliverable {
    var d = Deliverable(id: "horta-1", project: "Horta do Bairro", feature: "Pedidos", name: "Pedidos")
    d.stages = [Stage(kind: .local, decided: .approved), Stage(kind: .dev, environment: "dev", card: "C7"),
                Stage(kind: .prod, environment: "production")]
    return d
}

private func screen(_ d: Deliverable, pins: [String] = samplePins, now: Date) throws -> TestLinkScreen {
    try #require(testLinkScreen(d.stages[1], currentPins: pins, hasEnvironment: true, now: now))
}

// MARK: S1

/// The sample app's infra: the eight kinds, each change, one fake, two support items.
private let sampleDiagramJSON = """
{"items":[{"id":"web","kind":"web","label":"Site da horta","detail":"Static page on CloudFront.","change":"changed","fake":false},
 {"id":"api","kind":"service","label":"API de pedidos","detail":"Container behind the load balancer.","change":"added","fake":false},
 {"id":"fn","kind":"function","label":"Recibo","detail":"Writes the receipt.","change":"added","fake":false},
 {"id":"q","kind":"queue","label":"Fila de pedidos","detail":"Orders wait here.","change":"added","fake":false},
 {"id":"db","kind":"database","label":"Pedidos","detail":"Gets a status column.","change":"changed","fake":false},
 {"id":"cache","kind":"cache","label":"Cache antigo","detail":"No longer read.","change":"removed","fake":false},
 {"id":"files","kind":"storage","label":"Recibos","detail":"Receipts as PDF.","change":"added","fake":false},
 {"id":"pay","kind":"external","label":"Pagamentos","detail":"A stub that always says yes.","change":"added","fake":true}],
 "links":[{"from":"web","to":"api","label":"HTTPS"},{"from":"api","to":"q"},{"from":"q","to":"fn"},{"from":"api","to":"db"},
 {"from":"fn","to":"files"},{"from":"api","to":"pay"}],
 "support":[{"label":"DNS record for the preview","change":"added"},{"label":"IAM role for the worker","change":"added"}]}
"""

@Suite struct TestLinkEndToEndTests {
    @Test("CF-633 S1 a plan reply with infraDiagram reaches the plan and the deliverable, with marks, the fake and support apart")
    func s1InfraDiagram() throws {
        let card = #"{"ref":"D1","title":"[Horta] Pedidos","repo":"horta/feira","desc":"Topic: Pedidos","scenarios":["S1"],"size":"small"}"#
        let json = #"{"kind":"plan","cards":[\#(card)],"checkChanges":[],"infraDiagram":\#(sampleDiagramJSON)}"#
        let reply = "Plano pronto.\n\(replyStart)\n\(json)\n\(replyEnd)\n"
        guard case let .success(.plan(plan)) = parseFeatureReply(reply, expecting: FeatureReplyKind.plan) else {
            Issue.record("the plan reply was not read as a plan")
            return
        }
        let diagram = try #require(plan.infraDiagram)
        #expect(diagram.validate().isEmpty)

        // Plan -> deliverable.
        var draft = FeatureDraft(id: "horta", project: "Horta do Bairro", description: "Pedidos", at: noon)
        draft.deliverable = DeliverableDraft(feature: "Pedidos", name: "Pedidos", promise: "Orders arrive.",
                                             scenarios: [AcceptanceScenario(id: "S1", text: "I see the infra diagram")])
        draft.lock(now: noon)
        let applied = draft.apply(.plan(plan), revision: draft.revision, now: noon)
        #expect(applied)
        #expect(draft.plan?.infraDiagram == diagram)
        let deliverable = draft.createdDeliverable(rollout: "CF-9", stageCards: [:], settings: nil, at: noon)
        #expect(deliverable.infraDiagram == diagram)

        // What the screen draws: every kind once, a mark per change, the fake flagged, support only in the list.
        let layout = InfraDiagramLayout(try #require(deliverable.infraDiagram))
        #expect(Set(layout.boxes.map(\.kind)) == Set(InfraDiagram.Item.Kind.allCases))
        let marks = Dictionary(uniqueKeysWithValues: layout.boxes.map { ($0.id, $0.mark) })
        #expect(marks["api"] == "+" && marks["db"] == "~" && marks["cache"] == "−")
        #expect(layout.boxes.filter(\.fake).map(\.id) == ["pay"])
        #expect(layout.support.map(\.label) == ["DNS record for the preview", "IAM role for the worker"])
        #expect(layout.support.allSatisfy { $0.mark == "+" })
        #expect(!layout.boxes.contains { $0.label.hasPrefix("DNS") || $0.label.hasPrefix("IAM") })
        #expect(layout.arrows.count == 6)
        #expect(layout.shownColumns == [.entry, .middle, .data, .outside])
        // Beside the user flow on a wide plan, under it on a narrow one.
        #expect(InfraDiagramLayout.arrangement(width: 1200) == .sideBySide)
        #expect(InfraDiagramLayout.arrangement(width: 700) == .stacked)
    }

    // MARK: S2

    @Test("CF-633 S2 Deploy test link in link mode: building, then ready with the link, expiry, Extend and Delete")
    func s2DeployLink() throws {
        let rig = Rig()
        defer { rig.done() }
        var d = sampleDeliverable()
        #expect(try screen(d, now: noon).actions == [.deploy])

        let link = try rig.cloud.deploy(pins: samplePins, project: d.project, deliverable: d.id, mode: .link, emails: [], now: noon)
        #expect(link.url == "https://\(firstID).preview.example.test")
        let recorded = d.recordTestLink(link, now: noon)
        #expect(recorded)
        var s = try screen(d, now: noon.addingTimeInterval(60))
        #expect(s.status == .building(elapsed: 60))
        #expect(s.actions.isEmpty && s.polls && !s.isError)

        // The account has what the builder needs: both repos zipped, the item, the expiry schedule, then the build.
        #expect(Set(rig.account.uploads) == ["\(firstID)/horta-feira.zip", "\(firstID)/horta-api.zip"])
        #expect(rig.account.schedules["cherry-preview-\(firstID)"] == link.expiresAt)
        let order = rig.account.commands.compactMap { $0.count > 2 && $0[0] == "aws" ? "\($0[1]) \($0[2])" : nil }
        let scheduled = try #require(order.firstIndex(of: "scheduler create-schedule"))
        let started = try #require(order.firstIndex(of: "codebuild start-build"))
        #expect(scheduled < started)
        #expect(rig.account.builds.first?["ENV_ID"] == firstID)
        #expect(rig.account.builds.first?["PINS"] == "horta/feira@\(rig.account.commits[0]) horta/api@\(rig.account.commits[1])")

        // A tick while it builds changes nothing; the builder finishes after 12 min and the next tick shows ready.
        try rig.tick(&d, now: noon.addingTimeInterval(120))
        #expect(d.stages[1].testLink?.state == .building)
        rig.account.buildFinishes(firstID, minutes: 12)
        try rig.tick(&d, now: noon.addingTimeInterval(13 * 60))
        s = try screen(d, now: noon.addingTimeInterval(13 * 60))
        #expect(s.status == .ready)
        #expect(s.actions == [.copy, .open, .extend, .delete])
        #expect(s.url == link.url && s.expiresAt == link.expiresAt)
        #expect(s.timeToReady == TimeInterval(12 * 60))
        #expect(!s.polls && !s.stale && !s.isError)
        #expect(rig.account.stacks == ["cherry-preview-\(firstID)"])
        #expect(rig.scratchIsEmpty)
    }

    // MARK: S3

    @Test("CF-633 S3 e-mails mode: only the list's hashes reach the account, never an address, and Redeploy asks for the list")
    func s3EmailAccess() throws {
        let rig = Rig()
        defer { rig.done() }
        var d = sampleDeliverable()
        let link = try rig.cloud.deploy(pins: samplePins, project: d.project, deliverable: d.id, mode: .emails,
                                        emails: [inList.uppercased()], now: noon)
        #expect(link.mode == .emails && link.emailCount == 1)
        let recorded = d.recordTestLink(link, now: noon)
        #expect(recorded)

        // The gate looks up sha256 of the lowercased address: a is listed, b is not.
        #expect(rig.account.accessHashes[firstID] == emailHashes([inList]))
        #expect(!(rig.account.accessHashes[firstID] ?? []).contains(emailHashes([outOfList]).first ?? "-"))
        // No address in any argument or file sent to the account, and none on the stage.
        #expect(!rig.account.everyArgument.lowercased().contains("e2e-a@"))
        #expect(!rig.account.files.values.joined().lowercased().contains("e2e-a@"))
        let stored = String(decoding: try JSONEncoder().encode(d), as: UTF8.self).lowercased()
        #expect(!stored.contains("e2e-a@"))
        #expect(testLinkFacts(d.stages[1].testLink!) == "Access: e-mail list (1). Time to ready: not ready. Cost: pending.")

        rig.account.buildFinishes(firstID, minutes: 9)
        try rig.tick(&d, now: noon.addingTimeInterval(10 * 60))
        let ready = try screen(d, now: noon.addingTimeInterval(10 * 60))
        #expect(ready.status == .ready && !ready.redeployAsksEmails)
        // New commits on an e-mail link: Redeploy asks for the list again before it runs.
        let stale = try screen(d, pins: ["horta/feira@1234567", "horta/api@1234567"], now: noon.addingTimeInterval(11 * 60))
        #expect(stale.stale && stale.actions.contains(.redeploy) && stale.redeployAsksEmails)
        // An e-mail list with no address is refused before anything reaches the account.
        let before = rig.account.commands.count
        #expect(throws: TestLinkError.self) {
            try rig.cloud.deploy(pins: samplePins, project: d.project, deliverable: d.id, mode: .emails, emails: [], now: noon)
        }
        #expect(rig.account.commands.count == before)
    }

    // MARK: S4

    @Test("CF-633 S4 new commits: stale, Redeploy under a new id; approving dev deletes the link until the account says deleted")
    func s4RedeployAndApprove() throws {
        let rig = Rig()
        defer { rig.done() }
        var d = sampleDeliverable()
        let first = try rig.cloud.deploy(pins: samplePins, project: d.project, deliverable: d.id, mode: .link, emails: [], now: noon)
        d.recordTestLink(first, now: noon)
        rig.account.buildFinishes(firstID, minutes: 8)
        try rig.tick(&d, now: noon.addingTimeInterval(9 * 60))

        // A new commit: the link is stale and Redeploy is offered.
        let newPins = ["horta/feira@1234567", "horta/api@1234567"]
        #expect(d.stages[1].testLink?.isStale(currentPins: newPins) == true)
        let s = try screen(d, pins: newPins, now: noon.addingTimeInterval(10 * 60))
        #expect(s.stale && s.actions.contains(.redeploy) && !s.isError)

        // Redeploy deletes the old link through the reaper and publishes a new id with the same expiry.
        let at = noon.addingTimeInterval(10 * 60)
        let second = try rig.cloud.redeploy(id: firstID, pins: newPins, emails: [], now: at)
        #expect(second.id == secondID && second.expiresAt == first.expiresAt)
        #expect(rig.account.reaperCalls == [firstID])
        let replaced = d.recordTestLink(second, now: at)
        #expect(replaced)
        #expect(try screen(d, pins: newPins, now: at).previous == [TestLinkScreen.Previous(id: firstID, deleting: true, failure: nil)])
        rig.account.reap(firstID)
        rig.account.buildFinishes(secondID, minutes: 7)
        try rig.tick(&d, now: at.addingTimeInterval(8 * 60))
        #expect(d.stages[1].outgoingTestLinks?.first?.state == .deleted)
        let fresh = try screen(d, pins: newPins, now: at.addingTimeInterval(8 * 60))
        #expect(fresh.status == .ready && !fresh.stale && fresh.previous.isEmpty)

        // Approving dev picks the live link in the same change, shows it deleting, and the app asks the account to delete it.
        let approval = at.addingTimeInterval(20 * 60)
        let picked = testLinkToDeleteOnApproval(d.stages[1])
        #expect(picked == secondID)
        d.stages[1].decided = .approved
        d.markTestLinkDeleting(now: approval)
        #expect(try rig.cloud.delete(id: secondID, now: approval) == .deleting)
        #expect(rig.account.reaperCalls == [firstID, secondID])
        let deleting = try screen(d, pins: newPins, now: approval)
        #expect(deleting.status == .deleting && deleting.actions.isEmpty && deleting.polls)

        // The reaper removes the stack; the next read shows Deleted with nothing to press, and the vault hears of it once.
        let before = d
        rig.account.reap(secondID)
        try rig.tick(&d, now: approval.addingTimeInterval(60))
        #expect(d.stages[1].testLink?.state == .deleted)
        #expect(rig.account.stacks.isEmpty)
        #expect(testLinksEnded(before: before, after: d).map(\.id) == [secondID])
        let gone = try screen(d, pins: newPins, now: approval.addingTimeInterval(60))
        #expect(gone.status == .deleted && gone.actions.isEmpty && !gone.polls && !gone.isError)
        // A second delete of a link already gone is not an error.
        #expect(try rig.cloud.delete(id: secondID, now: approval.addingTimeInterval(120)) == .deleted)
        #expect(rig.scratchIsEmpty)
    }

    // MARK: S5

    @Test("CF-633 S5 a 1 h link is removed by the account with the Mac off; time to ready and cost are noted, never failed")
    func s5ExpiryWithoutTheMac() throws {
        let rig = Rig()
        defer { rig.done() }
        var d = sampleDeliverable()
        let link = try rig.cloud.deploy(pins: samplePins, project: d.project, deliverable: d.id, expiry: .h1, mode: .link,
                                        emails: [], now: noon)
        #expect(link.expiresAt == noon.addingTimeInterval(3600))
        // The account holds the expiry, not the Mac.
        #expect(rig.account.schedules["cherry-preview-\(firstID)"] == noon.addingTimeInterval(3600))
        d.recordTestLink(link, now: noon)
        rig.account.buildFinishes(firstID, minutes: 25)
        try rig.tick(&d, now: noon.addingTimeInterval(26 * 60))
        #expect(d.stages[1].testLink?.state == .ready)

        // The Mac goes off: from here no command is run by the app until it comes back.
        let callsWhenOff = rig.account.commands.count
        rig.account.clockReaches(noon.addingTimeInterval(59 * 60))
        #expect(rig.account.stacks == ["cherry-preview-\(firstID)"])
        rig.account.clockReaches(noon.addingTimeInterval(3600))
        #expect(rig.account.stacks.isEmpty)
        #expect(rig.account.commands.count == callsWhenOff)

        // Back on: the panel shows the expired link as deleting with nothing to open, and the opening read shows deleted.
        let back = noon.addingTimeInterval(75 * 60)
        let expired = try screen(d, now: back)
        #expect(expired.status == .deleting && expired.actions.isEmpty && expired.polls)
        let before = d
        try rig.tick(&d, opening: true, now: back)
        #expect(d.stages[1].testLink?.state == .deleted)
        #expect(testLinksEnded(before: before, after: d).map(\.id) == [firstID])

        // Time to ready and cost are kept: pending first, then US$ 12 estimated, both over target as notes, not errors.
        #expect(try rig.cloud.cost(id: firstID, now: back) == .pending)
        rig.account.costAnswer = #"{"ResultsByTime":[{"Total":{"UnblendedCost":{"Amount":"12.0","Unit":"USD"}},"Estimated":true}]}"#
        let cost = try rig.cloud.cost(id: firstID, now: back)
        #expect(cost == .estimated(12))
        let costSet = d.setTestLinkCost(id: firstID, cost: cost)
        #expect(costSet)
        let ended = try #require(d.stages[1].testLink)
        #expect(ended.timeToReady == TimeInterval(25 * 60))
        #expect(TestLinkTargets.standard.notes(for: ended) == [.slowToReady(minutes: 25, target: 20), .overCost(usd: 12, target: 10)])
        #expect(testLinkFacts(ended) == "Access: link. Time to ready: 25 min. Cost: US$ 12.00 (estimated).")
        #expect(testLinkCostsSettled(before: before, after: d).map(\.id) == [firstID])
        #expect(rig.scratchIsEmpty)
    }

    @Test("CF-633 S5 a deploy that fails after its first upload hands the id to the reaper, so nothing is left running")
    func s5FailedDeployIsReaped() throws {
        let rig = Rig()
        defer { rig.done() }
        rig.account.items["counter#rulePriority"] = nil
        rig.account.counter = 4999 // the next priority is out of range: the deploy stops after the uploads
        #expect(throws: TestLinkError.self) {
            try rig.cloud.deploy(pins: samplePins, project: "Horta do Bairro", deliverable: "horta-1", mode: .link, emails: [], now: noon)
        }
        #expect(rig.account.reaperCalls == [firstID])
        #expect(rig.account.builds.isEmpty)
        #expect(rig.scratchIsEmpty)
    }
}
