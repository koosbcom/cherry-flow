import Foundation
import Testing
@testable import CherryCore

// CF-631: deploy, extend, redeploy, delete, status and cost of a test link against a fake aws, git and account.
// Every id, account, address and repo here is invented.

/// A fake shell: git makes the clone folder and the zip, aws answers from a small in-memory account.
private final class FakeCloud: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    /// The text of every `file://` argument, read while the file still existed.
    var files: [String: String] = [:]
    /// cherry-preview-sandboxes, raw DynamoDB JSON per id.
    var items: [String: [String: Any]] = [:]
    var counter = 41
    var stackExists = true
    var stackStatus = "CREATE_COMPLETE"
    var kvsValue: String? = #"{"exp":1796904000,"mode":"emails"}"#
    var accessExists = true
    /// exp on the access-table entry; nil while the builder has not written it.
    var accessExp: Int?
    /// The stack's cherry-preview-expires tag and the schedule's expression, as the last write left them.
    var stackExpiresTag = "2026-12-10T12:00:00Z"
    var scheduleExpression: String? = "at(2026-12-10T12:00:00)"
    /// Runs after each aws call, by "service operation": another process acting in between.
    var after: [String: (FakeCloud) -> Void] = [:]
    var costAnswer = #"{"ResultsByTime":[]}"#
    /// "service operation" -> how many more calls fail, and with what.
    var failing: [String: (times: Int, err: String)] = [:]
    /// The final expiresAt write is applied, but its answer is lost (an ambiguous failure).
    var loseFinalAnswer = 0
    /// Commits GitHub knows: a short sha resolves to the one full sha it starts.
    var commits = ["0123456789abcdef0123456789abcdef01234567", "89abcdef0123456789abcdef0123456789abcdef",
                   "0123abc456789abcdef0123456789abcdef01234"]

    func run(_ args: [String], in dir: URL) -> CommandResult {
        let result = answer(args)
        if args.first == "aws", args.count > 2, let hook = after["\(args[1]) \(args[2])"] { hook(self) }
        return result
    }

    /// Puts the tag, the schedule and both access records at `date`, as a finished deploy or extend leaves them.
    func align(_ date: Date) {
        stackExpiresTag = isoTime(date)
        scheduleExpression = "at(\(scheduleTime(date)))"
        kvsValue = #"{"exp":\#(Int(date.timeIntervalSince1970)),"mode":"emails"}"#
        accessExp = Int(date.timeIntervalSince1970)
    }

    func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        for arg in args where arg.hasPrefix("file://") {
            files[arg] = (try? String(contentsOfFile: String(arg.dropFirst(7)), encoding: .utf8)) ?? ""
        }
        let ok = { (out: String) in CommandResult(status: 0, out: out, err: "") }
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        func text(_ flag: String) -> String {
            let raw = value(flag) ?? ""
            return raw.hasPrefix("file://") ? files[raw] ?? "" : raw
        }
        func object(_ flag: String) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(text(flag).utf8))) as? [String: Any] ?? [:]
        }
        let key = args.count > 2 ? "\(args[1]) \(args[2])" : args.joined(separator: " ")
        if args.first == "git" { return git(args) }
        if args.first == "gh" { return gh(args) }
        if var f = failing[key], f.times > 0 {
            f.times -= 1
            failing[key] = f
            return CommandResult(status: 254, out: "", err: f.err)
        }
        guard args.first == "aws" else { return CommandResult(status: 127, out: "", err: "unexpected \(args)") }
        switch key {
        case "s3api put-object": return ok(#"{"ETag":"\"e1\""}"#)
        case "dynamodb update-item":
            let id = ((object("--key")["id"] as? [String: Any])?["S"] as? String) ?? ""
            if id == "counter#rulePriority" {
                counter += 1
                return ok(#"{"Attributes":{"rulePriority":{"N":"\#(counter)"}}}"#)
            }
            guard value("--table-name") == "cherry-preview-sandboxes" else {
                let failed = CommandResult(status: 254, out: "", err: "An error occurred (ConditionalCheckFailedException) when calling the UpdateItem operation: The conditional request failed")
                let values = object("--expression-attribute-values")
                let exp = ((values[":exp"] as? [String: Any])?["N"] as? String).flatMap { Int($0) }
                if (value("--condition-expression") ?? "").contains("attribute_exists") {
                    guard accessExists else { return failed }
                    if let have = accessExp, let exp, have > exp { return failed }
                }
                if let exp { accessExp = exp }
                return ok("{}")
            }
            let values = object("--expression-attribute-values")
            let expression = value("--update-expression") ?? ""
            let failed = CommandResult(status: 254, out: "", err: "An error occurred (ConditionalCheckFailedException) when calling the UpdateItem operation: The conditional request failed")
            func field(_ name: String) -> String? {
                guard let v = items[id]?[name] as? [String: Any] else { return nil }
                return (v["N"] ?? v["S"]) as? String
            }
            func given(_ name: String) -> String? {
                guard let v = values[name] as? [String: Any] else { return nil }
                return (v["N"] ?? v["S"]) as? String
            }
            let live = items[id] != nil && field("status") == "ready" && items[id]?["deleteRun"] == nil
            if expression.hasPrefix("SET extendTo") {
                // A new lease: only on a ready, unclaimed item still at the expiry it was read with, with no lease on it.
                guard live, field("expiresAt") == given(":old"), field("extendTo") == nil else { return failed }
                items[id]?["extendTo"] = values[":to"]; items[id]?["extendFrom"] = values[":old"]; items[id]?["extendRequest"] = values[":req"]
                items[id]?["extendHolder"] = values[":req"]; items[id]?["extendLeaseUntil"] = values[":until"]
                items[id]?["extendTokens"] = values[":tokens"]
                items[id]?["extendSeq"] = ["N": "1"]
                return ok("{}")
            }
            if expression.hasPrefix("SET extendHolder") {
                // Holding the lease: its own, or one that lapsed, and always for the date already on it. extendRequest stays.
                let lapsed = (Int(field("extendLeaseUntil") ?? "0") ?? 0) < (Int(given(":now") ?? "0") ?? 0)
                guard live, field("extendTo") == given(":to"), field("extendHolder") == given(":me") || lapsed else { return failed }
                items[id]?["extendHolder"] = values[":me"]; items[id]?["extendLeaseUntil"] = values[":until"]
                let tokens = Set(((items[id]?["extendTokens"] as? [String: Any])?["SS"] as? [String]) ?? [])
                    .union(((values[":tokens"] as? [String: Any])?["SS"] as? [String]) ?? [])
                items[id]?["extendTokens"] = ["SS": tokens.sorted()]
                let seq = (Int(field("extendSeq") ?? "0") ?? 0) + 1
                items[id]?["extendSeq"] = ["N": String(seq)]
                return ok("{}")
            }
            if expression.hasPrefix("SET extendLeaseUntil") {
                guard field("extendHolder") == given(":me") else { return failed }
                items[id]?["extendLeaseUntil"] = values[":zero"]
                return ok("{}")
            }
            if expression.contains("SET expiresAt") {
                guard live, field("extendHolder") == given(":me"), field("expiresAt") == given(":old"),
                      field("extendSeq") == given(":seq") else { return failed }
                items[id]?["expiresAt"] = values[":to"]
                let done = Set(((items[id]?["extendDone"] as? [String: Any])?["SS"] as? [String]) ?? [])
                    .union(((values[":done"] as? [String: Any])?["SS"] as? [String]) ?? [])
                items[id]?["extendDone"] = ["SS": done.sorted()]
                for name in ["extendTo", "extendFrom", "extendRequest", "extendHolder", "extendLeaseUntil", "extendTokens", "extendSeq"] { items[id]?.removeValue(forKey: name) }
                if loseFinalAnswer > 0 {
                    loseFinalAnswer -= 1
                    return CommandResult(status: 255, out: "", err: "Could not connect to the endpoint URL: \"https://dynamodb.us-east-1.amazonaws.com/\"")
                }
                return ok("{}")
            }
            if let status = values[":deleting"] { items[id]?["status"] = status; items[id]?["deletingAt"] = values[":now"] }
            return ok("{}")
        case "dynamodb put-item":
            let item = object("--item")
            if let id = (item["id"] as? [String: Any])?["S"] as? String { items[id] = item }
            return ok("{}")
        case "dynamodb get-item":
            let id = ((object("--key")["id"] as? [String: Any])?["S"] as? String) ?? ""
            if value("--table-name") != "cherry-preview-sandboxes" {
                guard accessExists else { return ok("{}") }
                let exp = accessExp.map { #","exp":{"N":"\#($0)"}"# } ?? ""
                return ok(#"{"Item":{"id":{"S":"\#(id)"}\#(exp)}}"#)
            }
            guard let item = items[id] else { return ok("{}") }
            let data = try? JSONSerialization.data(withJSONObject: ["Item": item])
            return ok(String(data: data ?? Data(), encoding: .utf8) ?? "{}")
        case "scheduler get-schedule":
            guard let scheduleExpression else {
                return CommandResult(status: 254, out: "", err: "An error occurred (ResourceNotFoundException) when calling the GetSchedule operation: Schedule not found")
            }
            return ok(#"{"Name":"\#(value("--name") ?? "")","ScheduleExpression":"\#(scheduleExpression)"}"#)
        case "scheduler create-schedule", "scheduler update-schedule":
            scheduleExpression = value("--schedule-expression")
            return ok(#"{"ScheduleArn":"arn:aws:scheduler:us-east-1:111122223333:schedule/cherry-preview/x"}"#)
        case "codebuild start-build": return ok(#"{"build":{"id":"cherry-preview-builder:0001"}}"#)
        case "lambda invoke": return ok(#"{"StatusCode":202}"#)
        case "cloudformation describe-stacks":
            guard stackExists else {
                return CommandResult(status: 254, out: "", err: "An error occurred (ValidationError) when calling the DescribeStacks operation: Stack with id \(value("--stack-name") ?? "") does not exist")
            }
            return ok(#"""
            {"Stacks":[{"StackName":"\#(value("--stack-name") ?? "")","StackStatus":"\#(stackStatus)","Capabilities":["CAPABILITY_IAM"],
              "Parameters":[{"ParameterKey":"EnvId","ParameterValue":"x"},{"ParameterKey":"RulePriority","ParameterValue":"42"}],
              "Tags":[{"Key":"cherry-preview-id","Value":"x"},{"Key":"cherry-preview-expires","Value":"\#(stackExpiresTag)"}]}]}
            """#)
        case "cloudformation update-stack":
            if let tags = try? JSONSerialization.jsonObject(with: Data(text("--tags").utf8)) as? [[String: String]],
               let tag = tags.first(where: { $0["Key"] == "cherry-preview-expires" })?["Value"] { stackExpiresTag = tag }
            return ok(#"{"StackId":"arn:aws:cloudformation:us-east-1:111122223333:stack/x/1"}"#)
        case "cloudformation wait": return ok("")
        case "cloudfront-keyvaluestore describe-key-value-store": return ok(#"{"ETag":"KV1"}"#)
        case "cloudfront-keyvaluestore get-key":
            guard let kvsValue else {
                return CommandResult(status: 254, out: "", err: "An error occurred (ResourceNotFoundException) when calling the GetKey operation: key not found")
            }
            let data = try? JSONSerialization.data(withJSONObject: ["Key": value("--key") ?? "", "Value": kvsValue])
            return ok(String(data: data ?? Data(), encoding: .utf8) ?? "{}")
        case "cloudfront-keyvaluestore put-key":
            kvsValue = text("--value")
            return ok(#"{"ETag":"KV2"}"#)
        case "ce get-cost-and-usage": return ok(costAnswer)
        default: return CommandResult(status: 127, out: "", err: "unexpected \(args)")
        }
    }

    var ghFails = false
    /// `gh api repos/<owner>/<repo>/commits/<sha> --jq .sha`: the full sha, or GitHub's 422.
    func gh(_ args: [String]) -> CommandResult {
        let path = args.count > 2 ? args[2] : ""
        let short = String(path.split(separator: "/").last ?? "").lowercased()
        guard !ghFails, args.count > 2, args[1] == "api", path.contains("/commits/"),
              let full = commits.first(where: { $0.hasPrefix(short) }) else {
            return CommandResult(status: 1, out: "", err: "gh: No commit found for SHA: \(short) (HTTP 422)")
        }
        return CommandResult(status: 0, out: full + "\n", err: "")
    }

    func git(_ args: [String]) -> CommandResult {
        if args.count > 2, args[1] == "init" {
            try? FileManager.default.createDirectory(atPath: args.last ?? "", withIntermediateDirectories: true)
        }
        let key = args.count > 3 ? "git \(args[3])" : "git \(args[1])"
        if var f = failing[key], f.times > 0 {
            f.times -= 1
            failing[key] = f
            return CommandResult(status: 128, out: "", err: f.err)
        }
        if args.count > 3, args[3] == "archive", let i = args.firstIndex(of: "--output") {
            FileManager.default.createFile(atPath: args[i + 1], contents: Data("PK".utf8))
        }
        return CommandResult(status: 0, out: "", err: "")
    }

    /// "service operation" of each aws call, and "git <verb>" of each git call, in order.
    var operations: [String] {
        commands.map { $0.first == "git" ? "git " + ($0[1] == "init" ? "init" : $0[3]) : $0.first == "gh" ? "gh api" : "\($0[1]) \($0[2])" }
    }
    func calls(_ operation: String) -> [[String]] { zip(operations, commands).filter { $0.0 == operation }.map(\.1) }
}

private let fixedID = "abcdefghijklmnopqrstuvwxyz"
private let otherID = "zyxwvutsrqponmlkjihgfedcba"
private let pins = ["acme/web@0123456789abcdef0123456789abcdef01234567", "acme/api@89abcdef0123456789abcdef0123456789abcdef"]
private let addresses = ["ana.lima@example.test", "Bruno@Example.Test"]

private let environment = TestLinkEnvironment(
    profile: "sandbox-test", region: "us-east-1", domain: "preview.example.test",
    artifactsBucket: "cherry-preview-artifacts-111122223333", sandboxesTable: "cherry-preview-sandboxes",
    accessTable: "cherry-preview-access", accessKvsArn: "arn:aws:cloudfront::111122223333:key-value-store/kvs-1",
    reaper: "arn:aws:lambda:us-east-1:111122223333:function:cherry-preview-reaper",
    schedulerRoleArn: "arn:aws:iam::111122223333:role/cherry-preview-scheduler",
    builderProject: "cherry-preview-builder", scheduleGroup: "cherry-preview")

private func scratchFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cf631-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func cloud(_ fake: FakeCloud, scratch: URL = scratchFolder(), ids: [String] = [fixedID, otherID]) -> TestLinkCloud {
    let box = IDBox(ids)
    return TestLinkCloud(runner: fake, environment: environment, scratch: scratch, makeID: { box.next() })
}

private final class IDBox: @unchecked Sendable {
    var ids: [String]
    init(_ ids: [String]) { self.ids = ids }
    func next() -> String { ids.isEmpty ? "qqqqqqqqqqqqqqqqqqqqqqqqqq" : ids.removeFirst() }
}

private func epoch(_ date: Date) -> String { String(Int(date.timeIntervalSince1970)) }

/// A sandbox item as the builder would leave it.
private func item(_ id: String = fixedID, status: String = "ready", created: Date = noon, expires: Date? = nil,
                  extra: [String: Any] = [:]) -> [String: Any] {
    var item: [String: Any] = [
        "id": ["S": id], "status": ["S": status], "mode": ["S": "emails"], "project": ["S": "Storefront"],
        "deliverable": ["S": "Checkout"], "createdAt": ["N": epoch(created)],
        "expiresAt": ["N": epoch(expires ?? created.addingTimeInterval(48 * 3600))],
        "maxExpiresAt": ["N": epoch(created.addingTimeInterval(7 * 24 * 3600))],
        "previewDomain": ["S": "preview.example.test"],
    ]
    for (k, v) in extra { item[k] = v }
    return item
}

@Suite struct TestLinkAWSTests {
    // MARK: deploy

    @Test("deploy: clone, zip, upload, item, access, schedule before start-build, then the link")
    func deployOrder() throws {
        let fake = FakeCloud()
        let link = try cloud(fake).deploy(pins: pins, project: "Storefront", deliverable: "Checkout", expiry: .h48,
                                          mode: .emails, emails: addresses, now: noon)
        let ops = fake.operations
        #expect(ops == ["git init", "git fetch", "git archive", "git init", "git fetch", "git archive",
                        "s3api put-object", "s3api put-object",
                        "dynamodb update-item", "dynamodb put-item", "dynamodb update-item",
                        "scheduler create-schedule", "codebuild start-build"])
        let schedule = try #require(ops.firstIndex(of: "scheduler create-schedule"))
        let build = try #require(ops.firstIndex(of: "codebuild start-build"))
        #expect(schedule < build)

        #expect(link.id == fixedID)
        #expect(link.url == "https://\(fixedID).preview.example.test")
        #expect(link.state == .building)
        #expect(link.mode == .emails && link.emailCount == 2)
        #expect(link.pins == pins)
        #expect(link.expiresAt == noon.addingTimeInterval(48 * 3600))

        let keys = fake.calls("s3api put-object").compactMap { call in call.firstIndex(of: "--key").map { call[$0 + 1] } }
        #expect(keys == ["\(fixedID)/acme-web.zip", "\(fixedID)/acme-api.zip"])
        let fetch = fake.calls("git fetch")[0]
        #expect(fetch.contains("https://github.com/acme/web.git") && fetch.contains("0123456789abcdef0123456789abcdef01234567"))

        let stored = try #require(fake.items[fixedID])
        #expect((stored["status"] as? [String: String])?["S"] == "building")
        #expect((stored["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)))
        #expect((stored["rulePriority"] as? [String: String])?["N"] == "42")
        #expect((stored["mode"] as? [String: String])?["S"] == "emails")
        #expect((stored["project"] as? [String: String])?["S"] == "Storefront")

        let create = fake.calls("scheduler create-schedule")[0]
        #expect(create.contains("cherry-preview-\(fixedID)"))
        #expect(create.contains("at(2026-12-10T12:00:00)"))
        #expect(create.joined(separator: " ").contains(environment.reaper))
        let start = fake.calls("codebuild start-build")[0].joined(separator: " ")
        #expect(start.contains("ENV_ID") && start.contains(fixedID) && start.contains("PINS"))
    }

    @Test("deploy: emailHashes go to the access table by update-item SET, never put-item")
    func emailHashesByUpdate() throws {
        let fake = FakeCloud()
        _ = try cloud(fake).deploy(pins: pins, project: "Storefront", deliverable: "Checkout", expiry: .h48,
                                   mode: .emails, emails: addresses, now: noon)
        let access = fake.commands.filter { $0.contains(environment.accessTable) }
        #expect(!access.isEmpty)
        #expect(access.allSatisfy { $0[2] == "update-item" })
        #expect(!fake.commands.contains { $0.contains("put-item") && $0.contains(environment.accessTable) })
        let update = try #require(access.first)
        let expression = update[try #require(update.firstIndex(of: "--update-expression")) + 1]
        #expect(expression.contains("SET") && expression.contains("emailHashes"))
        #expect(!expression.contains("mode") && !expression.contains("exp"))
        let valuesArg = update[try #require(update.firstIndex(of: "--expression-attribute-values")) + 1]
        let values = try #require(fake.files[valuesArg])
        for hash in emailHashes(addresses) { #expect(values.contains(hash)) }
    }

    @Test("no command argument carries an e-mail, in deploy, redeploy or the CLI")
    func noEmailInArguments() throws {
        let fake = FakeCloud()
        let c = cloud(fake)
        _ = try c.deploy(pins: pins, project: "Storefront", deliverable: "Checkout", expiry: .h48, mode: .emails, emails: addresses, now: noon)
        _ = try c.redeploy(id: fixedID, pins: pins, emails: addresses, now: noon.addingTimeInterval(3600))

        let support = scratchFolder()
        try writeEnvironment(support)
        let list = support.appendingPathComponent("emails.txt")
        try addresses.joined(separator: "\n").write(to: list, atomically: true, encoding: .utf8)
        let result = runEnvCommand(["env", "deploy", "--pins", pins.joined(separator: ","), "--project", "Storefront",
                                    "--deliverable", "Checkout", "--mode", "emails", "--emails-file", list.path],
                                   runner: fake, support: support, bundledKit: nil)
        #expect(result.code == 0, "\(result.output)")
        let all = fake.commands.flatMap { $0 }.joined(separator: "\n").lowercased()
        for address in addresses { #expect(!all.contains(address.lowercased())) }
        #expect(!all.contains("@example.test"))
        #expect(!result.output.lowercased().contains("@example.test"))
    }

    @Test("deploy: the temporary clone folder is removed after success and after a failure")
    func cloneRemoved() throws {
        let scratch = scratchFolder()
        let fake = FakeCloud()
        _ = try cloud(fake, scratch: scratch).deploy(pins: pins, project: "P", deliverable: "D", expiry: .h1, mode: .link, emails: [], now: noon)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)

        let failing = FakeCloud()
        failing.failing["git archive"] = (1, "fatal: not a valid object name")
        #expect(throws: TestLinkError.self) {
            _ = try cloud(failing, scratch: scratch).deploy(pins: pins, project: "P", deliverable: "D", expiry: .h1, mode: .link, emails: [], now: noon)
        }
        #expect(failing.commands.contains { $0.first == "git" && $0[1] == "init" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        #expect(!failing.operations.contains("codebuild start-build"))
    }

    @Test("deploy: a failed start-build hands the id to the reaper and says what happened")
    func deployFailureCleansUp() throws {
        let fake = FakeCloud()
        fake.failing["codebuild start-build"] = (1, "An error occurred (AccessDeniedException) when calling the StartBuild operation: not allowed")
        do {
            _ = try cloud(fake).deploy(pins: pins, project: "P", deliverable: "D", expiry: .h1, mode: .link, emails: [], now: noon)
            Issue.record("deploy should fail")
        } catch let error as TestLinkError {
            #expect(error.sentence.contains("not allowed"))
        }
        let invoke = try #require(fake.calls("lambda invoke").first)
        #expect(invoke.contains("Event"))
        #expect(invoke.joined(separator: " ").contains(fixedID))
    }

    @Test("deploy: e-mails mode with no readable address, or a bad pin, fails before any AWS call")
    func deployRefusals() {
        let fake = FakeCloud()
        #expect(throws: TestLinkError.self) {
            _ = try cloud(fake).deploy(pins: pins, project: "P", deliverable: "D", expiry: .h1, mode: .emails, emails: ["not an address"], now: noon)
        }
        #expect(throws: TestLinkError.self) {
            _ = try cloud(fake).deploy(pins: ["acme/web"], project: "P", deliverable: "D", expiry: .h1, mode: .link, emails: [], now: noon)
        }
        #expect(fake.commands.isEmpty)
    }

    // MARK: extend

    @Test("extend: the five places get the same date, the tag before expiresAt, and the date comes back")
    func extendFivePlaces() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        let to = try cloud(fake).extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(3600))
        let expected = noon.addingTimeInterval(72 * 3600)
        #expect(to == expected)
        let ops = fake.operations
        let tag = try #require(ops.firstIndex(of: "cloudformation update-stack"))
        let lastItemWrite = try #require(Array(zip(ops.indices, fake.commands)).last {
            $0.1.count > 2 && $0.1[2] == "update-item" && $0.1.contains("cherry-preview-sandboxes")
        }?.0)
        #expect(tag < lastItemWrite)
        #expect(lastItemWrite == ops.count - 1)

        let update = fake.calls("cloudformation update-stack")[0].joined(separator: " ")
        #expect(update.contains("cherry-preview-expires") && update.contains("2026-12-11T12:00:00Z"))
        #expect(update.contains("UsePreviousValue") && update.contains("--use-previous-template"))
        #expect(fake.calls("scheduler update-schedule")[0].contains("at(2026-12-11T12:00:00)"))
        let access = fake.commands.first { $0.contains(environment.accessTable) }?.joined(separator: " ") ?? ""
        #expect(access.contains(epoch(expected)))
        #expect(!access.contains("mode") && !access.contains("emailHashes"))
        #expect(fake.kvsValue?.contains(epoch(expected)) == true)
        #expect(fake.kvsValue?.contains(#""mode":"emails""#) == true)
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(expected))
    }

    @Test("extend past 7 days sends maxExpiresAt to all five")
    func extendCapped() throws {
        let fake = FakeCloud()
        let created = noon.addingTimeInterval(-6 * 24 * 3600)
        fake.items[fixedID] = item(created: created, expires: noon.addingTimeInterval(12 * 3600))
        fake.align(noon.addingTimeInterval(12 * 3600))
        let to = try cloud(fake).extend(id: fixedID, by: .d7, now: noon)
        let cap = created.addingTimeInterval(7 * 24 * 3600)
        #expect(to == cap)
        #expect(fake.calls("cloudformation update-stack")[0].joined(separator: " ").contains("2026-12-09T12:00:00Z"))
        #expect(fake.calls("scheduler update-schedule")[0].contains("at(2026-12-09T12:00:00)"))
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(cap))
        #expect(fake.kvsValue?.contains(epoch(cap)) == true)
    }

    @Test("extend: a failed tag update is not a success, writes no expiresAt, and running it again completes the five")
    func extendTagFailsThenRetry() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        fake.failing["cloudformation update-stack"] = (1, "An error occurred (Throttling) when calling the UpdateStack operation: Rate exceeded")
        let c = cloud(fake)
        do {
            _ = try c.extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(3600))
            Issue.record("extend should fail")
        } catch let error as TestLinkError {
            #expect(error.sentence.contains("Rate exceeded"))
            #expect(!error.sentence.contains("2026-12-11"))
        }
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)))
        #expect(!fake.commands.contains { $0.contains(environment.accessTable) })

        fake.commands = []
        let to = try c.extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(3700))
        #expect(to == noon.addingTimeInterval(72 * 3600))
        let ops = fake.operations
        #expect(ops.contains("cloudformation update-stack"))
        #expect(ops.contains("scheduler update-schedule"))
        #expect(ops.contains("cloudfront-keyvaluestore put-key"))
        #expect(fake.commands.contains { $0.contains(environment.accessTable) })
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(to))
    }

    @Test("extend: a failure on any later place is not a success either")
    func extendLaterFailures() throws {
        for op in ["scheduler update-schedule", "dynamodb update-item", "cloudfront-keyvaluestore put-key"] {
            let fake = FakeCloud()
            fake.items[fixedID] = item()
            fake.failing[op] = (99, "An error occurred (InternalServerError) when calling it: boom")
            #expect(throws: TestLinkError.self) { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
            #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)))
        }
    }

    @Test("extend: refused while deleting, while the stack does not exist yet, and at the cap")
    func extendRefusals() {
        let deleting = FakeCloud()
        deleting.items[fixedID] = item(status: "deleting")
        #expect(throws: TestLinkError.self) { _ = try cloud(deleting).extend(id: fixedID, by: .h24, now: noon) }

        let building = FakeCloud()
        building.items[fixedID] = item(status: "building")
        building.stackExists = false
        #expect(throws: TestLinkError.self) { _ = try cloud(building).extend(id: fixedID, by: .h24, now: noon) }

        let capped = FakeCloud()
        capped.items[fixedID] = item(expires: noon.addingTimeInterval(7 * 24 * 3600))
        #expect(throws: TestLinkError.self) { _ = try cloud(capped).extend(id: fixedID, by: .h24, now: noon) }
        for fake in [deleting, building, capped] {
            #expect(!fake.commands.contains { $0.count > 2 && $0[2] == "update-item" })
        }
    }

    // MARK: redeploy and delete

    @Test("redeploy: deletes the old id, then deploys the current pins under a new id with the old project and mode")
    func redeploy() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item(fixedID)
        let c = cloud(fake, ids: [otherID])
        let link = try c.redeploy(id: fixedID, pins: [pins[0]], emails: addresses, now: noon.addingTimeInterval(3600))
        #expect(link.id == otherID)
        #expect(link.pins == [pins[0]])
        #expect(link.mode == .emails)
        #expect(link.expiresAt == noon.addingTimeInterval(48 * 3600))
        let ops = fake.operations
        let invoke = try #require(ops.firstIndex(of: "lambda invoke"))
        #expect(fake.commands[invoke].joined(separator: " ").contains(fixedID))
        #expect(invoke < (ops.firstIndex(of: "git init") ?? -1))
        #expect((fake.items[fixedID]?["status"] as? [String: String])?["S"] == "deleting")
        #expect((fake.items[otherID]?["project"] as? [String: String])?["S"] == "Storefront")
        #expect((fake.items[otherID]?["deliverable"] as? [String: String])?["S"] == "Checkout")
    }

    @Test("redeploy in e-mails mode without the e-mails changes nothing")
    func redeployNeedsEmails() {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        #expect(throws: TestLinkError.self) { _ = try cloud(fake).redeploy(id: fixedID, pins: pins, emails: [], now: noon) }
        #expect(!fake.operations.contains("lambda invoke"))
        #expect(!fake.operations.contains("dynamodb update-item"))
    }

    @Test("delete: marks deleting, then invokes the reaper with --invocation-type Event")
    func deleteInvokesReaper() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        let state = try cloud(fake).delete(id: fixedID, now: noon)
        #expect(state == .deleting)
        #expect(fake.operations == ["dynamodb get-item", "dynamodb update-item", "lambda invoke"])
        let invoke = fake.calls("lambda invoke")[0]
        let type = try #require(invoke.firstIndex(of: "--invocation-type"))
        #expect(invoke[type + 1] == "Event")
        #expect(invoke.contains(environment.reaper))
        #expect(invoke.joined(separator: " ").contains(#"{"id":"\#(fixedID)"}"#))
        #expect((fake.items[fixedID]?["status"] as? [String: String])?["S"] == "deleting")
        #expect((fake.items[fixedID]?["deletingAt"] as? [String: String])?["N"] == epoch(noon))
    }

    @Test("delete: an already deleted link is not deleted again")
    func deleteDeleted() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item(status: "deleted")
        #expect(try cloud(fake).delete(id: fixedID, now: noon) == .deleted)
        #expect(!fake.operations.contains("lambda invoke"))
    }

    // MARK: status and cost

    @Test("status: delete-failed becomes deleteFailed with the reason; ready keeps readyAt; failed keeps failure")
    func statusMapping() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item(status: "delete-failed", extra: ["reason": ["S": "stack DELETE_FAILED: bucket not empty"]])
        let gone = try cloud(fake).status(id: fixedID)
        #expect(gone.state == .deleteFailed)
        #expect(gone.failure == "stack DELETE_FAILED: bucket not empty")
        #expect(gone.sandboxStatus.state == .deleteFailed)

        fake.items[fixedID] = item(status: "ready", extra: ["readyAt": ["N": epoch(noon.addingTimeInterval(600))]])
        let ready = try cloud(fake).status(id: fixedID)
        #expect(ready.state == .ready)
        #expect(ready.readyAt == noon.addingTimeInterval(600))
        #expect(ready.failure == nil)
        #expect(ready.expiresAt == noon.addingTimeInterval(48 * 3600))
        #expect(ready.url == "https://\(fixedID).preview.example.test")

        fake.items[fixedID] = item(status: "failed", extra: ["failure": ["S": "deploy of cherry-preview-x failed: Bucket: denied"]])
        let failed = try cloud(fake).status(id: fixedID)
        #expect(failed.state == .failed)
        #expect(failed.failure == "deploy of cherry-preview-x failed: Bucket: denied")
    }

    @Test("status: an unknown id is a readable error")
    func statusMissing() {
        let fake = FakeCloud()
        do {
            _ = try cloud(fake).status(id: fixedID)
            Issue.record("status should fail")
        } catch let error as TestLinkError {
            #expect(error.sentence.contains(fixedID))
        } catch { Issue.record("unexpected \(error)") }
    }

    @Test("cost: an empty answer is pending; an estimated one is estimated; filtered by the cherry-preview-id tag")
    func cost() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        #expect(try cloud(fake).cost(id: fixedID, now: noon.addingTimeInterval(3600)) == .pending)
        let call = fake.calls("ce get-cost-and-usage")[0].joined(separator: " ")
        #expect(call.contains("cherry-preview-id") && call.contains(fixedID))
        #expect(call.contains("Start=2026-12-08") && call.contains("End=2026-12-09"))

        fake.costAnswer = #"{"ResultsByTime":[{"TimePeriod":{"Start":"2026-12-08","End":"2026-12-09"},"Total":{"UnblendedCost":{"Amount":"0","Unit":"USD"}},"Estimated":true}]}"#
        #expect(try cloud(fake).cost(id: fixedID, now: noon) == .pending)

        fake.costAnswer = #"{"ResultsByTime":[{"Total":{"UnblendedCost":{"Amount":"1.25","Unit":"USD"}},"Estimated":true},{"Total":{"UnblendedCost":{"Amount":"0.5","Unit":"USD"}},"Estimated":false}]}"#
        #expect(try cloud(fake).cost(id: fixedID, now: noon) == .estimated(1.75))

        fake.costAnswer = #"{"ResultsByTime":[{"Total":{"UnblendedCost":{"Amount":"2.5","Unit":"USD"}},"Estimated":false}]}"#
        #expect(try cloud(fake).cost(id: fixedID, now: noon) == .final(2.5))
    }

    // MARK: CLI

    @Test("cherry-flow env status --id inexistente exits 1 with a readable sentence")
    func cliStatusMissing() throws {
        let support = scratchFolder()
        try writeEnvironment(support)
        let fake = FakeCloud()
        let result = runEnvCommand(["env", "status", "--id", "inexistente"], runner: fake, support: support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains("inexistente"))
        #expect(result.output.hasSuffix("."))
        #expect(!result.output.contains("{"))

        let valid = runEnvCommand(["env", "status", "--id", fixedID], runner: fake, support: support, bundledKit: nil)
        #expect(valid.code == 1)
        #expect(valid.output.contains(fixedID))
    }

    @Test("CLI: status, extend and delete print one line of JSON")
    func cliJSON() throws {
        let support = scratchFolder()
        try writeEnvironment(support)
        let fake = FakeCloud()
        // The CLI reads the real clock, so this link was made just now.
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        fake.items[fixedID] = item(created: start, extra: ["readyAt": ["N": epoch(start.addingTimeInterval(600))]])
        for args in [["env", "status", "--id", fixedID], ["env", "extend", "--id", fixedID, "--by", "24h"], ["env", "delete", "--id", fixedID]] {
            let result = runEnvCommand(args, runner: fake, support: support, bundledKit: nil)
            #expect(result.code == 0, "\(args): \(result.output)")
            #expect(!result.output.contains("\n"))
            let object = try #require((try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any])
            #expect(object["id"] as? String == fixedID)
        }
    }

    @Test("CLI: an e-mail on the command line is wrong use, and a missing environment.json is a readable failure")
    func cliRefusals() throws {
        let support = scratchFolder()
        let fake = FakeCloud()
        let missing = runEnvCommand(["env", "status", "--id", fixedID], runner: fake, support: support, bundledKit: nil)
        #expect(missing.code == 1)
        #expect(missing.output.contains("env setup"))
        try writeEnvironment(support)
        let wrong = runEnvCommand(["env", "deploy", "--pins", pins[0], "--project", "P", "--deliverable", "D", "--mode", "emails",
                                   "--emails", "ana.lima@example.test"], runner: fake, support: support, bundledKit: nil)
        #expect(wrong.code == 2)
        #expect(!wrong.output.contains("ana.lima"))
        #expect(fake.commands.isEmpty)
    }

    // MARK: verifier round 1

    @Test("F1 extend: a missing access-table entry or KeyValueStore entry is not a success, and a rerun completes the five")
    func extendNeedsBothAccessRecords() throws {
        for missing in ["table", "kvs"] {
            let fake = FakeCloud()
            fake.items[fixedID] = item()
            if missing == "table" { fake.accessExists = false } else { fake.kvsValue = nil }
            let c = cloud(fake)
            #expect(throws: TestLinkError.self) { _ = try c.extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(3600)) }
            #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)), "\(missing)")

            fake.accessExists = true
            fake.kvsValue = #"{"exp":1796904000,"mode":"emails"}"#
            let to = try c.extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(7200))
            #expect(to == noon.addingTimeInterval(72 * 3600), "the rerun keeps the date the first run chose")
            #expect(fake.kvsValue?.contains(epoch(to)) == true)
            #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(to))
        }
    }

    @Test("F1 extend: refused while the link is still building, before anything is written")
    func extendRefusedWhileBuilding() {
        let fake = FakeCloud()
        fake.items[fixedID] = item(status: "building")
        #expect(throws: TestLinkError.self) { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
        #expect(!fake.commands.contains { $0.count > 2 && ($0[2] == "update-item" || $0[2] == "update-stack" || $0[2] == "update-schedule") })
    }

    @Test("F2 extend: a lapsed lease of another extend is taken over and finished with its date, not a second one")
    func extendAdoptsPendingLease() throws {
        let fake = FakeCloud()
        let pending = noon.addingTimeInterval(72 * 3600)
        fake.items[fixedID] = item(extra: ["extendTo": ["N": epoch(pending)], "extendFrom": ["N": epoch(noon.addingTimeInterval(48 * 3600))],
                                           "extendRequest": ["S": "other-request"], "extendLeaseUntil": ["N": epoch(noon.addingTimeInterval(-1))]])
        var during: [String: Any] = [:]
        fake.after["cloudformation update-stack"] = { f in during = f.items[fixedID] ?? [:] }
        let to = try cloud(fake).extend(id: fixedID, by: .d7, now: noon, request: "run-b")
        #expect(to == pending)
        // A takeover keeps extendRequest and puts its own token in extendHolder.
        #expect((during["extendRequest"] as? [String: String])?["S"] == "other-request")
        #expect((during["extendHolder"] as? [String: String])?["S"] == "run-b")
        // Both ids are done: either one, asked again, gets the date back with nothing written.
        #expect(Set(((fake.items[fixedID]?["extendDone"] as? [String: Any])?["SS"] as? [String]) ?? []) == ["other-request", "run-b"])
        for token in ["other-request", "run-b"] {
            let before = fake.commands.count
            #expect(try cloud(fake).extend(id: fixedID, by: .d7, now: noon.addingTimeInterval(60), request: token) == pending)
            #expect(fake.operations[before...] == ["dynamodb get-item"])
        }
        #expect(fake.calls("cloudformation update-stack")[0].joined(separator: " ").contains(isoTime(pending)))
        #expect(fake.calls("scheduler update-schedule")[0].contains("at(\(scheduleTime(pending)))"))
        #expect(fake.kvsValue?.contains(epoch(pending)) == true)
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(pending))
        #expect(fake.items[fixedID]?["extendTo"] == nil)
    }

    @Test("F2 extend: the lease is taken before any outside write")
    func extendLeaseFirst() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon)
        let ops = fake.operations
        let lease = try #require(ops.firstIndex(of: "dynamodb update-item"))
        let tag = try #require(ops.firstIndex(of: "cloudformation update-stack"))
        #expect(lease < tag)
        #expect(fake.commands[lease].contains("cherry-preview-sandboxes"))
    }

    @Test("F2 extend: a lost answer to the last write is finished by the same request, without extending twice")
    func extendAmbiguousFinalWrite() throws {
        // One lost answer: the reread finds the write done, so the same run reports the date once.
        let once = FakeCloud()
        once.items[fixedID] = item()
        once.loseFinalAnswer = 1
        #expect(try cloud(once).extend(id: fixedID, by: .h24, now: noon) == noon.addingTimeInterval(72 * 3600))
        #expect(once.calls("cloudformation update-stack").count == 1)

        // A lost answer and then no reread: the error names the request, and running it again writes nothing.
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        fake.loseFinalAnswer = 1
        var armed = false
        fake.after["dynamodb update-item"] = { f in
            if !armed, f.items[fixedID]?["extendDone"] != nil {
                armed = true
                f.failing["dynamodb get-item"] = (1, "Could not connect to the endpoint URL")
            }
        }
        let c = cloud(fake)
        var token = ""
        do {
            _ = try c.extend(id: fixedID, by: .h24, now: noon)
            Issue.record("extend should report the lost answer")
        } catch let error as TestLinkError {
            token = error.sentence.firstMatch(of: /--request ([A-Za-z0-9-]+)/).map { String($0.1) } ?? ""
        }
        #expect(!token.isEmpty)
        fake.commands = []
        let to = try c.extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(60), request: token)
        #expect(to == noon.addingTimeInterval(72 * 3600))
        #expect(!fake.operations.contains("cloudformation update-stack"))
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(to))
    }

    @Test("F3 the schedule's event carries the expiry it was set for")
    func scheduleCarriesExpiry() throws {
        let fake = FakeCloud()
        _ = try cloud(fake).deploy(pins: pins, project: "P", deliverable: "D", expiry: .h48, mode: .link, emails: [], now: noon)
        let create = fake.calls("scheduler create-schedule")[0]
        let target = create[try #require(create.firstIndex(of: "--target")) + 1]
        let object = try #require((try? JSONSerialization.jsonObject(with: Data(target.utf8))) as? [String: Any])
        let input = try #require((try? JSONSerialization.jsonObject(with: Data((object["Input"] as? String ?? "").utf8))) as? [String: Any])
        #expect(input["id"] as? String == fixedID)
        #expect(input["expiresAt"] as? Int == Int(noon.addingTimeInterval(48 * 3600).timeIntervalSince1970))

        let moved = FakeCloud()
        moved.items[fixedID] = item()
        _ = try cloud(moved).extend(id: fixedID, by: .h24, now: noon)
        #expect(moved.calls("scheduler update-schedule")[0].joined(separator: " ").contains(#"\"expiresAt\":\#(epoch(noon.addingTimeInterval(72 * 3600)))"#))
        // A delete asked for by hand still goes at once: no expiry in its event.
        let invoke = try cloud(moved).delete(id: fixedID, now: noon)
        #expect(invoke == .deleting)
        #expect(moved.calls("lambda invoke")[0].joined(separator: " ").contains(#"{"id":"\#(fixedID)"}"#))
    }

    @Test("F4 extend: a KeyValueStore value that is not a JSON object is an error and is left as it was")
    func extendUnreadableKVS() {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        fake.kvsValue = "not json"
        #expect(throws: TestLinkError.self) { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
        #expect(fake.kvsValue == "not json")
        #expect(!fake.operations.contains("cloudfront-keyvaluestore put-key"))
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)))
    }

    @Test("F5 extend: the KeyValueStore value goes through a file, so a probe token stays out of arguments and output")
    func extendKVSValueByFile() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        fake.kvsValue = #"{"exp":1796904000,"mode":"emails","probe":"secret-probe-0042"}"#
        _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon)
        let put = try #require(fake.calls("cloudfront-keyvaluestore put-key").first)
        let value = put[try #require(put.firstIndex(of: "--value")) + 1]
        #expect(value.hasPrefix("file://"))
        #expect(!fake.commands.flatMap { $0 }.joined(separator: " ").contains("secret-probe-0042"))
        #expect(fake.kvsValue?.contains("secret-probe-0042") == true, "the other fields are kept")
        #expect(!FileManager.default.fileExists(atPath: String(value.dropFirst(7))))

        let support = scratchFolder()
        try writeEnvironment(support)
        let failing = FakeCloud()
        failing.items[fixedID] = item()
        failing.kvsValue = #"{"exp":1,"mode":"emails","probe":"secret-probe-0042"}"#
        failing.failing["cloudfront-keyvaluestore put-key"] = (9, "An error occurred (ValidationException) when calling the PutKey operation: bad")
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        failing.items[fixedID] = item(created: start)
        let result = runEnvCommand(["env", "extend", "--id", fixedID], runner: failing, support: support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(!result.output.contains("secret-probe-0042"))
    }

    @Test("F6 redeploy keeps the old expiry exactly, even under an hour")
    func redeployKeepsExpiry() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item(expires: noon.addingTimeInterval(30 * 60))
        let link = try cloud(fake, ids: [otherID]).redeploy(id: fixedID, pins: pins, emails: addresses, now: noon)
        #expect(link.expiresAt == noon.addingTimeInterval(30 * 60))
        #expect((fake.items[otherID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(30 * 60)))
    }

    @Test("F6 redeploy of an expired link is refused before anything is touched")
    func redeployExpired() {
        let fake = FakeCloud()
        fake.items[fixedID] = item(expires: noon.addingTimeInterval(-60))
        do {
            _ = try cloud(fake, ids: [otherID]).redeploy(id: fixedID, pins: pins, emails: addresses, now: noon)
            Issue.record("redeploy should fail")
        } catch let error as TestLinkError {
            #expect(error.sentence.contains("expired"))
        } catch { Issue.record("unexpected \(error)") }
        #expect(fake.operations == ["dynamodb get-item"])
    }

    @Test("F6 redeploy of a link left in deleting invokes the reaper again before the new id; a failed invoke publishes nothing")
    func redeployFromDeleting() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item(status: "deleting")
        _ = try cloud(fake, ids: [otherID]).redeploy(id: fixedID, pins: pins, emails: addresses, now: noon)
        let ops = fake.operations
        let invoke = try #require(ops.firstIndex(of: "lambda invoke"))
        #expect(invoke < (ops.firstIndex(of: "git init") ?? -1))

        let failing = FakeCloud()
        failing.items[fixedID] = item(status: "deleting")
        failing.failing["lambda invoke"] = (1, "An error occurred (TooManyRequestsException) when calling the Invoke operation: Rate exceeded")
        #expect(throws: TestLinkError.self) { _ = try cloud(failing, ids: [otherID]).redeploy(id: fixedID, pins: pins, emails: addresses, now: noon) }
        #expect(!failing.operations.contains("git init"))
        #expect(failing.items[otherID] == nil)
    }

    @Test("F7 short and upper-case pins are resolved to full shas before anything is fetched or deleted")
    func pinsResolved() throws {
        let fake = FakeCloud()
        let link = try cloud(fake).deploy(pins: ["acme/web@0123ABC", "acme/api@89abcdef0123456789abcdef0123456789abcdef"], project: "P",
                                          deliverable: "D", expiry: .h1, mode: .link, emails: [], now: noon)
        #expect(link.pins == ["acme/web@0123ABC", "acme/api@89abcdef0123456789abcdef0123456789abcdef"])
        let ops = fake.operations
        #expect(ops.first == "gh api")
        let fetch = fake.calls("git fetch")[0]
        #expect(fetch.contains("0123abc456789abcdef0123456789abcdef01234"))
        #expect(fake.calls("git archive")[0].contains("0123abc456789abcdef0123456789abcdef01234"))
        #expect(fake.calls("codebuild start-build")[0].joined(separator: " ").contains("acme/web@0123abc456789abcdef0123456789abcdef01234"))

        let old = FakeCloud()
        old.items[fixedID] = item()
        #expect(throws: TestLinkError.self) {
            _ = try cloud(old, ids: [otherID]).redeploy(id: fixedID, pins: ["acme/web@fffffff"], emails: addresses, now: noon)
        }
        #expect(!old.operations.contains("lambda invoke"))
        #expect(!old.operations.contains("dynamodb update-item"))
    }

    // MARK: verifier round 2

    @Test("F2 extend: a live lease of another extend is refused before any write")
    func extendRefusesLiveLease() {
        let fake = FakeCloud()
        fake.items[fixedID] = item(extra: ["extendTo": ["N": epoch(noon.addingTimeInterval(72 * 3600))], "extendRequest": ["S": "other-request"],
                                           "extendHolder": ["S": "other-request"], "extendLeaseUntil": ["N": epoch(noon.addingTimeInterval(300))]])
        do {
            _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon)
            Issue.record("extend should be refused")
        } catch let error as TestLinkError {
            #expect(error.sentence.contains("in progress"))
        } catch { Issue.record("unexpected \(error)") }
        #expect(!fake.operations.contains("cloudformation update-stack"))
        #expect(!fake.operations.contains("scheduler update-schedule"))
        #expect((fake.items[fixedID]?["extendHolder"] as? [String: String])?["S"] == "other-request")
    }

    @Test("F2 extend: a run that lost its lease writes nothing more, and does not take the lease back")
    func extendStopsAfterLosingLease() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        // While this run updates the tag, its lease lapses and another run takes it over.
        fake.after["cloudformation update-stack"] = { f in
            f.items[fixedID]?["extendHolder"] = ["S": "run-b"]
            f.items[fixedID]?["extendLeaseUntil"] = ["N": epoch(noon.addingTimeInterval(900))]
        }
        #expect(throws: TestLinkError.self) { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
        let ops = fake.operations
        let tag = try #require(ops.firstIndex(of: "cloudformation update-stack"))
        #expect(!ops[tag...].contains("scheduler update-schedule"))
        #expect(!ops[tag...].contains("cloudfront-keyvaluestore put-key"))
        #expect(!fake.commands[tag...].contains { $0.contains(environment.accessTable) })
        #expect((fake.items[fixedID]?["extendHolder"] as? [String: String])?["S"] == "run-b")
        #expect((fake.items[fixedID]?["extendLeaseUntil"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(900)))
    }

    @Test("F2 extend: the lease is held again right before each outside write")
    func extendHoldsLeaseBeforeEachWrite() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon)
        let ops = fake.operations
        // Right before: no read or other call between the hold and the write (the schedule's read comes first).
        for write in ["cloudformation update-stack", "scheduler update-schedule", "cloudfront-keyvaluestore put-key"] {
            let at = try #require(ops.firstIndex(of: write))
            #expect(ops[at - 1] == "dynamodb update-item", "\(write)")
            #expect(fake.commands[at - 1].joined(separator: " ").contains("SET extendHolder"), "\(write)")
        }
        let read = try #require(ops.firstIndex(of: "scheduler get-schedule"))
        #expect(read < (ops.firstIndex(of: "scheduler update-schedule") ?? -1) - 1)
    }

    @Test("F2 extend: a later date already in an outside place is never moved back")
    func extendNeverMovesBack() {
        for place in ["tag", "schedule", "access", "kvs"] {
            let fake = FakeCloud()
            fake.items[fixedID] = item()
            let later = noon.addingTimeInterval(96 * 3600)
            switch place {
            case "tag": fake.stackExpiresTag = isoTime(later)
            case "schedule": fake.scheduleExpression = "at(\(scheduleTime(later)))"
            case "access": fake.accessExp = Int(later.timeIntervalSince1970)
            default: fake.kvsValue = #"{"exp":\#(Int(later.timeIntervalSince1970)),"mode":"emails"}"#
            }
            #expect(throws: TestLinkError.self, "\(place)") { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
            #expect(fake.stackExpiresTag == (place == "tag" ? isoTime(later) : fake.stackExpiresTag))
            if place == "schedule" { #expect(fake.scheduleExpression == "at(\(scheduleTime(later)))") }
            if place == "access" { #expect(fake.accessExp == Int(later.timeIntervalSince1970)) }
            if place == "kvs" { #expect(fake.kvsValue?.contains(String(Int(later.timeIntervalSince1970))) == true) }
            #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)))
        }
    }

    @Test("F2 extend: a failed run gives its lease back at once, so a plain rerun finishes the same date")
    func extendReleasesLeaseOnFailure() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        fake.failing["scheduler update-schedule"] = (1, "An error occurred (ThrottlingException) when calling the UpdateSchedule operation: slow down")
        #expect(throws: TestLinkError.self) { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
        #expect((fake.items[fixedID]?["extendLeaseUntil"] as? [String: String])?["N"] == "0")
        #expect((fake.items[fixedID]?["extendTo"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(72 * 3600)))
        let to = try cloud(fake).extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(30))
        #expect(to == noon.addingTimeInterval(72 * 3600))
    }

    @Test("F3 extend: a link the reaper has claimed is not extended, and nothing is written")
    func extendRefusesClaimedLink() {
        let fake = FakeCloud()
        fake.items[fixedID] = item(extra: ["deleteRun": ["S": "run-1"]])
        #expect(throws: TestLinkError.self) { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
        #expect(!fake.commands.contains { $0.count > 2 && ["update-item", "update-stack", "update-schedule", "put-key"].contains($0[2]) })
    }

    @Test("F3 extend: a reaper claim landing mid-extend stops it before the next write")
    func extendStopsWhenReaperClaims() throws {
        let fake = FakeCloud()
        fake.items[fixedID] = item()
        fake.after["cloudformation update-stack"] = { f in f.items[fixedID]?["deleteRun"] = ["S": "run-1"] }
        #expect(throws: TestLinkError.self) { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
        let tag = try #require(fake.operations.firstIndex(of: "cloudformation update-stack"))
        #expect(!fake.operations[tag...].contains("scheduler update-schedule"))
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)))
    }

    // MARK: Sergio's decisions (round 3)

    @Test("F9 extend: the KeyValueStore exp is taken only as an exact integer; anything else is refused and left as it is")
    func extendRefusesInexactKVSExp() {
        for value in [#"{"exp":1796904000.5,"mode":"emails"}"#, #"{"exp":"1796904000","mode":"emails"}"#,
                      #"{"exp":true,"mode":"emails"}"#, #"{"mode":"emails"}"#, #"{"exp":1e30,"mode":"emails"}"#,
                      #"{"exp":1e100,"mode":"emails"}"#, #"{"exp":1796904000.00000001,"mode":"emails"}"#,
                      #"{"exp":1796904000.000000000000000000000000000000000000000001,"mode":"emails"}"#,
                      #"{"exp":9223372036854775808,"mode":"emails"}"#, #"{"exp":null,"mode":"emails"}"#,
                      #"{"mode":"emails","note":"\"exp\":1796904000"}"#] {
            let fake = FakeCloud()
            fake.items[fixedID] = item()
            fake.kvsValue = value
            #expect(throws: TestLinkError.self, "\(value)") { _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon) }
            #expect(fake.kvsValue == value)
            #expect(!fake.operations.contains("cloudfront-keyvaluestore put-key"))
            #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(noon.addingTimeInterval(48 * 3600)))
        }
    }

    @Test("F9 extend: an exp written as a whole number in decimal or exponent form is accepted")
    func extendAcceptsWholeDecimalExp() throws {
        for value in [#"{"exp":1796904000.0,"mode":"emails"}"#, #"{"exp":1.796904e9,"mode":"emails"}"#,
                      #"{"mode":"emails","note":"\"exp\":9e99","exp":1796904000}"#] {
            let fake = FakeCloud()
            fake.items[fixedID] = item()
            fake.kvsValue = value
            _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon)
            #expect(fake.kvsValue?.contains(epoch(noon.addingTimeInterval(72 * 3600))) == true, "\(value)")
        }
    }

    @Test("F2 every resume token of an extend stays until it is in extendDone: B takes over and fails, C finishes, B again writes nothing")
    func extendKeepsEveryResumeToken() throws {
        let fake = FakeCloud()
        let pending = noon.addingTimeInterval(72 * 3600)
        // A fixed 72 h and stopped; its lease lapsed.
        fake.items[fixedID] = item(extra: ["extendTo": ["N": epoch(pending)], "extendFrom": ["N": epoch(noon.addingTimeInterval(48 * 3600))],
                                           "extendRequest": ["S": "run-a"], "extendHolder": ["S": "run-a"], "extendTokens": ["SS": ["run-a"]],
                                           "extendLeaseUntil": ["N": epoch(noon.addingTimeInterval(-1))]])
        fake.failing["scheduler update-schedule"] = (1, "An error occurred (ThrottlingException) when calling the UpdateSchedule operation: slow down")
        var hint = ""
        do {
            _ = try cloud(fake).extend(id: fixedID, by: .h24, now: noon, request: "run-b")
            Issue.record("B should fail")
        } catch let error as TestLinkError {
            hint = error.sentence
        }
        #expect(hint.contains("--request run-b"))
        #expect(try cloud(fake).extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(60), request: "run-c") == pending)
        let done = Set(((fake.items[fixedID]?["extendDone"] as? [String: Any])?["SS"] as? [String]) ?? [])
        #expect(done.isSuperset(of: ["run-a", "run-b", "run-c"]))
        for token in ["run-a", "run-b", "run-c"] {
            let before = fake.commands.count
            #expect(try cloud(fake).extend(id: fixedID, by: .d7, now: noon.addingTimeInterval(120), request: token) == pending, "\(token)")
            #expect(fake.operations[before...] == ["dynamodb get-item"], "\(token)")
        }
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(pending))
    }

    @Test("F2 the finish is refused when the token set changed after it was read, and a reread keeps every token")
    func extendFinishRereadsChangedTokens() throws {
        let fake = FakeCloud()
        let pending = noon.addingTimeInterval(72 * 3600)
        fake.items[fixedID] = item()
        var reads = 0
        // B reads the tokens to finish and pauses; meanwhile C takes the lapsed lease over and gives it back, and a new
        // run with B's token takes it again: the holder is run-b once more, but run-c joined the tokens.
        fake.after["dynamodb get-item"] = { f in
            reads += 1
            guard reads == 2 else { return }
            let tokens = Set(((f.items[fixedID]?["extendTokens"] as? [String: Any])?["SS"] as? [String]) ?? []).union(["run-c"])
            f.items[fixedID]?["extendTokens"] = ["SS": tokens.sorted()]
            let seq = Int(((f.items[fixedID]?["extendSeq"] as? [String: String])?["N"]) ?? "0") ?? 0
            f.items[fixedID]?["extendSeq"] = ["N": String(seq + 2)]
            f.items[fixedID]?["extendHolder"] = ["S": "run-b"]
        }
        #expect(try cloud(fake).extend(id: fixedID, by: .h24, now: noon, request: "run-b") == pending)
        let done = Set(((fake.items[fixedID]?["extendDone"] as? [String: Any])?["SS"] as? [String]) ?? [])
        #expect(done.isSuperset(of: ["run-b", "run-c"]))
        let before = fake.commands.count
        #expect(try cloud(fake).extend(id: fixedID, by: .h24, now: noon.addingTimeInterval(60), request: "run-c") == pending)
        #expect(fake.operations[before...] == ["dynamodb get-item"])
        #expect((fake.items[fixedID]?["expiresAt"] as? [String: String])?["N"] == epoch(pending))
    }
}

private func writeEnvironment(_ support: URL) throws {
    let file = support.appendingPathComponent("test-link/environment.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let json: [String: Any] = [
        "profile": environment.profile, "region": environment.region, "domain": environment.domain,
        "stacks": [
            "edge": ["name": "cherry-preview-edge", "outputs": ["AccessTableName": environment.accessTable, "AccessKvsArn": environment.accessKvsArn]],
            "ops": ["name": "cherry-preview-ops", "outputs": [
                "ArtifactsBucket": environment.artifactsBucket, "SandboxesTable": environment.sandboxesTable,
                "ReaperArn": environment.reaper, "SchedulerRoleArn": environment.schedulerRoleArn, "BuilderProject": environment.builderProject,
            ]],
        ],
    ]
    try JSONSerialization.data(withJSONObject: json).write(to: file)
}
