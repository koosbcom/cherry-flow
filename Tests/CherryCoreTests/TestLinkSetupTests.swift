import Foundation
import Testing
@testable import CherryCore

// CF-630: `cherry-flow env setup` against a fake AWS CLI. Every account, domain and profile here is invented.

/// A fake `aws` that remembers what setup created, so a second run sees the first run's bucket, objects and settings.
private final class FakeAWS: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var account = "111122223333"
    var signedIn = true
    var zones: [(name: String, id: String, isPrivate: Bool)] = [("preview.example.test.", "/hostedzone/ZFAKE123", false)]
    var bucketExists = false
    var objects: Set<String> = []
    var invalid: [String: String] = [:]
    var deployFailure: [String: String] = [:]
    /// Deployed stacks: the template text and parameters of the last deploy, and its status.
    var stacks: [String: (template: String, parameters: [String: String], status: String)] = [:]
    /// Deploys that found nothing to change: the real CLI leaves a FAILED empty change set behind each one.
    var emptyChangeSets = 0
    var edgeHasRuleSetOutput = true
    var deployedDomain = "preview.example.test"
    /// Cost Explorer answers only the payer account: a member account's profile gets AccessDenied.
    var billingProfile = "cherry-billing"
    var memberProfile = "cherry-sandbox"
    var activeRuleSet: String?
    var costTagActive = false
    var pipFails = false
    var costTagUnknown = false
    /// A per-tag error code other than "not seen yet", returned in a successful UpdateCostAllocationTagsStatus answer.
    var costTagErrorCode: String?
    /// Reading the tags works, but turning one on is refused (a role that may only read billing data).
    var costTagUpdateDenied = false
    var getTemplateDenied = false
    var getTemplateDeniedFor: Set<String> = []
    /// Accounts other profiles sign in to; any other profile signs in to `account`, the sandbox.
    var profileAccounts = ["cherry-billing": "999988887777", "cherry-member": "444455556666"]
    var managementAccount = "999988887777"

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        let ok = { (out: String) in CommandResult(status: 0, out: out, err: "") }
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if args.first == "python3" { return pipFails ? CommandResult(status: 1, out: "", err: "ERROR: No matching distribution found") : ok("") }
        guard args.first == "aws", args.count > 2 else { return CommandResult(status: 127, out: "", err: "unexpected \(args)") }
        switch (args[1], args[2]) {
        case ("sts", "get-caller-identity"):
            guard signedIn else { return CommandResult(status: 255, out: "", err: "Error when retrieving token from sso: Token has expired and refresh failed") }
            let who = profileAccounts[value("--profile") ?? ""] ?? account
            return ok(#"{"UserId":"AROAFAKE:someone","Account":"\#(who)","Arn":"arn:aws:sts::\#(who):assumed-role/Admin/someone"}"#)
        case ("organizations", "describe-organization"):
            // Member accounts may read their organization too, so this tells who the management account is.
            return ok(#"{"Organization":{"Id":"o-fake","MasterAccountId":"\#(managementAccount)"}}"#)
        case ("route53", "list-hosted-zones-by-name"):
            let list = zones.map { #"{"Id":"\#($0.id)","Name":"\#($0.name)","Config":{"PrivateZone":\#($0.isPrivate)}}"# }
            return ok(#"{"HostedZones":[\#(list.joined(separator: ","))]}"#)
        case ("s3api", "head-bucket"):
            return bucketExists ? ok("{}") : CommandResult(status: 254, out: "", err: "An error occurred (404) when calling the HeadBucket operation: Not Found")
        case ("s3api", "create-bucket"):
            bucketExists = true
            return ok("{}")
        case ("s3api", "put-public-access-block"):
            return ok("")
        case ("s3api", "head-object"):
            return objects.contains(value("--key") ?? "") ? ok("{}") : CommandResult(status: 254, out: "", err: "An error occurred (404) when calling the HeadObject operation: Not Found")
        case ("s3api", "put-object"):
            objects.insert(value("--key") ?? "")
            return ok("{}")
        case ("cloudformation", "validate-template"):
            let url = value("--template-url") ?? ""
            if let bad = invalid.first(where: { url.contains($0.key) }) {
                return CommandResult(status: 254, out: "", err: "An error occurred (ValidationError) when calling the ValidateTemplate operation: \(bad.value)")
            }
            return ok(#"{"Parameters":[]}"#)
        case ("cloudformation", "deploy"):
            let stack = value("--stack-name") ?? ""
            if let message = deployFailure[stack] { return CommandResult(status: 255, out: "", err: message) }
            let template = (try? String(contentsOfFile: value("--template-file") ?? "", encoding: .utf8)) ?? ""
            var parameters: [String: String] = [:]
            if let start = args.firstIndex(of: "--parameter-overrides") {
                for word in args[(start + 1)...] {
                    if word.hasPrefix("--") { break }
                    let pair = word.split(separator: "=", maxSplits: 1).map(String.init)
                    if pair.count == 2 { parameters[pair[0]] = pair[1] }
                }
            }
            if let old = stacks[stack], old.template == template, old.parameters == parameters, old.status.hasSuffix("_COMPLETE"), !old.status.contains("ROLLBACK") {
                emptyChangeSets += 1
                return ok("\nNo changes to deploy. Stack \(stack) is up to date\n")
            }
            if stack == "cherry-preview-edge", let domain = parameters["PreviewDomain"] { deployedDomain = domain }
            stacks[stack] = (template, parameters, stacks[stack] == nil ? "CREATE_COMPLETE" : "UPDATE_COMPLETE")
            return ok("Waiting for changeset to be created..\nSuccessfully created/updated stack - \(stack)\n")
        case ("cloudformation", "describe-stacks"):
            let stack = value("--stack-name") ?? ""
            guard let found = stacks[stack] else { return CommandResult(status: 254, out: "", err: "An error occurred (ValidationError) when calling the DescribeStacks operation: Stack with id \(stack) does not exist") }
            let ruleSet = edgeHasRuleSetOutput ? #",{"OutputKey":"ReceiptRuleSet","OutputValue":"cherry-preview"}"# : ""
            let outputs = stack == "cherry-preview-edge"
                ? #"[{"OutputKey":"Domain","OutputValue":"\#(deployedDomain)"}\#(ruleSet),{"OutputKey":"DistributionId","OutputValue":"EFAKE1"}]"#
                : #"[{"OutputKey":"SandboxesTable","OutputValue":"cherry-preview-sandboxes"},{"OutputKey":"BuilderProject","OutputValue":"cherry-preview-builder"}]"#
            let parameters = found.parameters.sorted { $0.key < $1.key }.map { #"{"ParameterKey":"\#($0.key)","ParameterValue":"\#($0.value)"}"# }
            return ok(#"{"Stacks":[{"StackName":"\#(stack)","StackStatus":"\#(found.status)","Parameters":[\#(parameters.joined(separator: ","))],"Outputs":\#(outputs)}]}"#)
        case ("cloudformation", "get-template"):
            let stack = value("--stack-name") ?? ""
            if getTemplateDenied || getTemplateDeniedFor.contains(stack) {
                return CommandResult(status: 254, out: "", err: "An error occurred (AccessDenied) when calling the GetTemplate operation: User is not authorized to perform: cloudformation:GetTemplate")
            }
            guard let found = stacks[stack] else { return CommandResult(status: 254, out: "", err: "An error occurred (ValidationError) when calling the GetTemplate operation: Stack with id \(stack) does not exist") }
            // The CLI prints a JSON template's body as an object, not a string.
            return ok(#"{"TemplateBody":\#(found.template),"StagesAvailable":["Original","Processed"]}"#)
        case ("ses", "describe-active-receipt-rule-set"):
            guard let activeRuleSet else { return ok("") }
            return ok(#"{"Metadata":{"Name":"\#(activeRuleSet)"},"Rules":[]}"#)
        case ("ses", "set-active-receipt-rule-set"):
            activeRuleSet = value("--rule-set-name")
            return ok("")
        case ("ce", _) where value("--profile") != billingProfile:
            return CommandResult(status: 254, out: "", err: "An error occurred (AccessDeniedException) when calling the \(args[2]) operation: Linked account doesn't have access to cost allocation tags.")
        case ("ce", "list-cost-allocation-tags"):
            let status = costTagActive ? "Active" : "Inactive"
            return ok(#"{"CostAllocationTags":[{"TagKey":"cherry-preview-id","Type":"UserDefined","Status":"\#(status)"}]}"#)
        case ("ce", "update-cost-allocation-tags-status"):
            if costTagUpdateDenied {
                return CommandResult(status: 254, out: "", err: "An error occurred (AccessDeniedException) when calling the UpdateCostAllocationTagsStatus operation: User is not authorized to perform: ce:UpdateCostAllocationTagsStatus")
            }
            if let code = costTagErrorCode { return ok(#"{"Errors":[{"TagKey":"cherry-preview-id","Code":"\#(code)","Message":"Tag status could not be changed"}]}"#) }
            if costTagUnknown { return ok(#"{"Errors":[{"TagKey":"cherry-preview-id","Code":"TagKeysNotFoundException","Message":"Tag key not found"}]}"#) }
            costTagActive = true
            return ok(#"{"Errors":[]}"#)
        default:
            return CommandResult(status: 254, out: "", err: "unexpected \(args)")
        }
    }

    /// The command's first words, such as `cloudformation deploy cherry-preview-edge`.
    var steps: [String] {
        commands.compactMap { args -> String? in
            guard args.first == "aws", args.count > 2 else { return args.first }
            var step = "\(args[1]) \(args[2])"
            if let i = args.firstIndex(of: "--stack-name"), i + 1 < args.count { step += " " + args[i + 1] }
            if args[2] == "validate-template", let i = args.firstIndex(of: "--template-url"), i + 1 < args.count {
                step += args[i + 1].contains("shared-edge") ? " edge" : " ops"
            }
            return step
        }
    }

    func ran(_ words: String) -> Bool { steps.contains { $0.hasPrefix(words) } }
}

/// A throwaway kit folder with the files setup reads, and a support folder for environment.json.
private struct Sandbox {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf630-\(UUID().uuidString)")
    var kit: URL { root.appendingPathComponent("kit/test-link") }
    var support: URL { root.appendingPathComponent("support/Cherry Flow") }
    var environment: URL { support.appendingPathComponent("test-link/environment.json") }

    init() throws {
        let files = [
            "shared-edge.json": #"{"Parameters":{"PreviewDomain":{},"HostedZoneId":{},"KitBucket":{},"GateCodeKey":{}}}"#,
            "shared-ops.json": #"{"Parameters":{"KitBucket":{},"BuilderCodeKey":{},"ReaperCodeKey":{}}}"#,
            "gate/handler.py": "def handler(event, context):\n    return {}\n",
            "gate/requirements.txt": "boto3==1.0.0\n",
            "builder/build.py": "print('build')\n",
            "reaper/handler.py": "def handler(event, context):\n    return {}\n",
        ]
        for (path, text) in files {
            let url = kit.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func setup(_ aws: FakeAWS, _ extra: [String] = []) -> (code: Int32, output: String) {
        runEnvCommand(["env", "setup", "--profile", "cherry-sandbox", "--billing-profile", "cherry-billing", "--domain", "preview.example.test", "--kit", kit.path] + extra,
                      runner: aws, support: support, bundledKit: nil)
    }
}

@Suite struct TestLinkSetupTests {
    @Test("CF-630 setup runs its steps in order: login, zone, bucket and code, validate, deploy edge then ops, rules, cost tag")
    func order() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        let result = box.setup(aws)
        #expect(result.code == 0, "\(result.output)")
        let steps = aws.steps.filter { !$0.hasPrefix("s3api head") && !$0.hasPrefix("python3") && !$0.hasPrefix("s3api put-public") }
        func index(_ words: String) -> Int { steps.firstIndex { $0.hasPrefix(words) } ?? -1 }
        #expect(steps.first == "sts get-caller-identity")
        #expect(index("route53 list-hosted-zones-by-name") == 1)
        #expect(index("s3api create-bucket") == 2)
        #expect(index("s3api put-object") > index("s3api create-bucket"))
        let lastUpload = steps.lastIndex { $0.hasPrefix("s3api put-object") } ?? -1
        #expect(index("cloudformation validate-template edge") > lastUpload)
        #expect(index("cloudformation validate-template ops") > lastUpload)
        #expect(index("cloudformation validate-template edge") < index("cloudformation deploy cherry-preview-edge"))
        #expect(index("cloudformation validate-template ops") < index("cloudformation deploy cherry-preview-edge"))
        #expect(index("cloudformation deploy cherry-preview-edge") < index("cloudformation deploy cherry-preview-ops"))
        #expect(index("ses set-active-receipt-rule-set") > index("cloudformation deploy cherry-preview-edge"))
        #expect(index("ses set-active-receipt-rule-set") > index("cloudformation deploy cherry-preview-ops"))
        #expect(index("ce update-cost-allocation-tags-status") > index("ses set-active-receipt-rule-set"))
        #expect(aws.activeRuleSet == "cherry-preview")
        #expect(aws.costTagActive)
        // Every AWS call names the profile and the stacks' region.
        for args in aws.commands where args.first == "aws" {
            let billingCall = args[1] == "ce" || args[1] == "organizations"
            let profile = billingCall ? "cherry-billing" : "cherry-sandbox"
            #expect(args.contains("--profile") && (args.contains(profile) || args[1] == "sts"), "\(args)")
            #expect(args.contains("--region") && args.contains("us-east-1"), "\(args)")
        }
    }

    @Test("CF-630 the deploys carry KitBucket and the code keys, and the code keys are the zips' SHA-256")
    func deployParameters() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        let bucket = "cherry-preview-kit-111122223333"
        let edge = try #require(aws.commands.first { $0.contains("deploy") && $0.contains("cherry-preview-edge") })
        let ops = try #require(aws.commands.first { $0.contains("deploy") && $0.contains("cherry-preview-ops") })
        #expect(edge.contains("KitBucket=\(bucket)"))
        #expect(edge.contains("PreviewDomain=preview.example.test"))
        #expect(edge.contains("HostedZoneId=ZFAKE123"))
        #expect(edge.contains("CAPABILITY_NAMED_IAM"))
        #expect(edge.contains("--no-fail-on-empty-changeset"))
        #expect(ops.contains("KitBucket=\(bucket)"))
        let gate = try #require(edge.first { $0.hasPrefix("GateCodeKey=") }).dropFirst("GateCodeKey=".count)
        let builder = try #require(ops.first { $0.hasPrefix("BuilderCodeKey=") }).dropFirst("BuilderCodeKey=".count)
        let reaper = try #require(ops.first { $0.hasPrefix("ReaperCodeKey=") }).dropFirst("ReaperCodeKey=".count)
        for key in [gate, builder, reaper] {
            #expect(aws.objects.contains(String(key)))
            #expect(key.range(of: #"^(gate|builder|reaper)/[0-9a-f]{64}\.zip$"#, options: .regularExpression) != nil, "\(key)")
        }
        // validate-template reads the templates from the kit bucket, since shared-ops.json is over the 51,200-byte inline limit.
        let validate = aws.commands.filter { $0.contains("validate-template") }
        #expect(validate.count == 2)
        for args in validate {
            let url = try #require(args.firstIndex(of: "--template-url").map { args[$0 + 1] })
            #expect(url.hasPrefix("https://\(bucket).s3.us-east-1.amazonaws.com/templates/"))
            #expect(aws.objects.contains(url.components(separatedBy: ".amazonaws.com/").last ?? ""))
        }
        #expect(edge.contains("--s3-bucket") && edge.contains(bucket))
    }

    @Test("CF-630 the code zips are the same bytes every time, and hold the files the stacks expect")
    func zipsAreStable() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let one = try testLinkCodeZips(kit: box.kit, work: box.root.appendingPathComponent("w1"), runner: FakeAWS())
        // Another folder and later file dates must not change a byte.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000_000_000)],
                                              ofItemAtPath: box.kit.appendingPathComponent("builder/build.py").path)
        let two = try testLinkCodeZips(kit: box.kit, work: box.root.appendingPathComponent("w2"), runner: FakeAWS())
        #expect(one.map(\.key) == two.map(\.key))
        #expect(one.map(\.name) == ["gate", "builder", "reaper"])
        let names = try one.map { try zipEntryNames(Data(contentsOf: $0.file)) }
        try #require(names.count == 3)
        #expect(names[0].contains("handler.py"))
        #expect(names[1] == ["build.py"])
        #expect(names[2] == ["reaper.py"])
        for zip in one {
            #expect(zip.key == "\(zip.name)/\(testLinkSHA256Hex(try Data(contentsOf: zip.file))).zip")
        }
    }

    @Test("CF-630 a code zip keeps nested paths and the executable bit, leaves Python caches out, and unzip accepts it")
    func zipIsValid() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let folder = box.root.appendingPathComponent("pkg")
        let files = ["handler.py": String(repeating: "print('x')\n", count: 200), "lib/a/b.py": "B = 1\n", "lib/bin/run": "#!/bin/sh\n",
                     "lib/__pycache__/b.cpython-312.pyc": "cache", "empty.txt": ""]
        for (path, text) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("lib/bin/run").path)
        let data = try deterministicZip(folder: folder)
        #expect(try zipEntryNames(data) == ["empty.txt", "handler.py", "lib/a/b.py", "lib/bin/run"])
        let unzip = URL(fileURLWithPath: "/usr/bin/unzip")
        guard FileManager.default.isExecutableFile(atPath: unzip.path) else { return }
        let zip = box.root.appendingPathComponent("pkg.zip")
        try data.write(to: zip)
        let out = box.root.appendingPathComponent("out")
        let test = ProcessRunner().run([unzip.path, "-q", zip.path, "-d", out.path], in: box.root)
        #expect(test.status == 0, "\(test.err)")
        #expect(try String(contentsOf: out.appendingPathComponent("handler.py"), encoding: .utf8) == files["handler.py"])
        let mode = try FileManager.default.attributesOfItem(atPath: out.appendingPathComponent("lib/bin/run").path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o755)
        #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("lib/__pycache__").path))
    }

    @Test("CF-630 a profile that is not signed in says how to sign in, exits 1 and touches nothing else")
    func notSignedIn() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.signedIn = false
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("aws sso login --profile cherry-sandbox"))
        #expect(aws.steps == ["sts get-caller-identity"])
        #expect(!FileManager.default.fileExists(atPath: box.environment.path))
    }

    @Test("CF-630 without the domain's hosted zone, setup says to delegate the subdomain before any upload or deploy")
    func noHostedZone() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        // A private zone and a zone for the parent domain do not count.
        aws.zones = [("example.test.", "/hostedzone/ZPARENT", false), ("preview.example.test.", "/hostedzone/ZPRIVATE", true)]
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("preview.example.test"))
        #expect(result.output.lowercased().contains("delegate"))
        #expect(!aws.ran("s3api"))
        #expect(!aws.ran("cloudformation"))
        #expect(!aws.commands.contains { $0.first == "python3" })
        #expect(!FileManager.default.fileExists(atPath: box.environment.path))
    }

    @Test("CF-630 a template that fails validate-template stops before any deploy and shows AWS's message")
    func invalidTemplate() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.invalid = ["shared-ops": "Template format error: Unresolved resource dependencies [Missing] in the Resources block of the template"]
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("shared-ops.json"))
        #expect(result.output.contains("Unresolved resource dependencies [Missing]"))
        #expect(!aws.ran("cloudformation deploy"))
        #expect(!aws.ran("ses set-active"))
        #expect(!FileManager.default.fileExists(atPath: box.environment.path))
    }

    @Test("CF-630 a failed deploy of the edge stack stops before the ops stack and the rule set, with a plain sentence")
    func failedDeploy() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.deployFailure = ["cherry-preview-edge": "\nFailed to create/update the stack. Run the following command\nto fetch the list of events leading up to the failure\naws cloudformation describe-stack-events --stack-name cherry-preview-edge\n"]
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("cherry-preview-edge"))
        #expect(!aws.ran("cloudformation deploy cherry-preview-ops"))
        #expect(!aws.ran("ses set-active"))
    }

    @Test("CF-630 the gate's packages that cannot be fetched stop setup before any upload")
    func pipFails() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.pipFails = true
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("No matching distribution found"))
        #expect(!aws.ran("s3api put-object"))
        #expect(!aws.ran("cloudformation deploy"))
    }

    @Test("CF-630 a cost tag AWS has not seen yet is a note, not a failure, and the next run turns it on")
    func costTagNotSeenYet() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.costTagUnknown = true
        let first = box.setup(aws)
        #expect(first.code == 0, "\(first.output)")
        #expect(first.output.contains("Tag key not found"))
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        #expect((saved["costAllocationTag"] as? [String: Any])?["active"] as? Bool == false)
        aws.costTagUnknown = false
        #expect(box.setup(aws).code == 0)
        let again = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        #expect((again["costAllocationTag"] as? [String: Any])?["active"] as? Bool == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: box.environment.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("CF-630 a second run sends no zip again and changes nothing")
    func secondRun() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        let first = try Data(contentsOf: box.environment)
        let firstDate = try FileManager.default.attributesOfItem(atPath: box.environment.path)[.modificationDate] as? Date
        aws.commands = []
        let again = box.setup(aws)
        #expect(again.code == 0, "\(again.output)")
        #expect(!aws.ran("s3api create-bucket"))
        #expect(!aws.ran("s3api put-object"))
        #expect(!aws.ran("s3api put-public-access-block"))
        #expect(!aws.ran("ses set-active-receipt-rule-set"))
        #expect(!aws.ran("ce update-cost-allocation-tags-status"))
        #expect(aws.ran("cloudformation validate-template"))
        // F2: an unchanged stack gets no deploy, so no empty change set is left behind.
        #expect(!aws.ran("cloudformation deploy"))
        #expect(aws.emptyChangeSets == 0)
        #expect(again.output.contains("cherry-preview-edge is up to date"))
        #expect(try Data(contentsOf: box.environment) == first)
        let secondDate = try FileManager.default.attributesOfItem(atPath: box.environment.path)[.modificationDate] as? Date
        #expect(firstDate == secondDate)
    }

    @Test("CF-630 F2 a deployed stack whose template cannot be read stops setup before any deploy")
    func getTemplateDeniedStops() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        aws.getTemplateDenied = true
        aws.commands = []
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("cherry-preview-edge"))
        #expect(result.output.contains("cloudformation:GetTemplate"))
        #expect(!aws.ran("cloudformation deploy"))
        #expect(aws.emptyChangeSets == 0)
    }

    @Test("CF-630 F1 a billing profile that may read but not turn on the cost tag fails with the --billing-profile sentence")
    func costTagUpdateDenied() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.costTagUpdateDenied = true
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("--billing-profile"))
        #expect(!result.output.contains("not on yet"))
        #expect(FileManager.default.fileExists(atPath: box.environment.path))
    }

    @Test("CF-630 F7 a per-tag failure other than TagKeysNotFoundException fails setup")
    func costTagOtherError() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.costTagErrorCode = "TooManyTagsException"
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("TooManyTagsException"))
        #expect(!result.output.contains("is ready"))
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        #expect((saved["costAllocationTag"] as? [String: Any])?["active"] as? Bool == false)
    }

    @Test("CF-630 F6 --check verifies the code the deployed stacks name, and a key that differs from environment.json")
    func checkDeployedCode() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        let missing = "builder/0000000000000000000000000000000000000000000000000000000000000000.zip"
        aws.stacks["cherry-preview-ops"]?.parameters["BuilderCodeKey"] = missing
        let result = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains(missing))
        #expect(result.output.contains("cherry-preview-ops"))
        // A deployed key that exists but is not the one environment.json recorded is still a mismatch.
        aws.objects.insert(missing)
        let differs = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(differs.code == 1)
        #expect(differs.output.contains(missing))
        #expect(differs.output.contains("environment.json"))
    }

    @Test("CF-630 F2 a changed template or parameter deploys only that stack; a stack whose last update rolled back deploys again")
    func deployOnlyWhatChanged() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        try Data(#"{"Parameters":{"KitBucket":{},"BuilderCodeKey":{},"ReaperCodeKey":{}},"Description":"changed"}"#.utf8)
            .write(to: box.kit.appendingPathComponent("shared-ops.json"))
        aws.commands = []
        #expect(box.setup(aws).code == 0)
        #expect(!aws.ran("cloudformation deploy cherry-preview-edge"))
        #expect(aws.ran("cloudformation deploy cherry-preview-ops"))
        try Data("print('build 2')\n".utf8).write(to: box.kit.appendingPathComponent("builder/build.py"))
        aws.commands = []
        #expect(box.setup(aws).code == 0)
        #expect(!aws.ran("cloudformation deploy cherry-preview-edge"))
        #expect(aws.ran("cloudformation deploy cherry-preview-ops"))
        aws.stacks["cherry-preview-edge"]?.status = "UPDATE_ROLLBACK_COMPLETE"
        aws.commands = []
        #expect(box.setup(aws).code == 0)
        #expect(aws.ran("cloudformation deploy cherry-preview-edge"))
        #expect(aws.emptyChangeSets == 0)
    }

    @Test("CF-630 F1 the cost tag from a member account's profile is AccessDenied: a plain sentence naming --billing-profile and exit 1")
    func costTagDenied() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        // A billing profile that turns out to be in a member account: Cost Explorer refuses it.
        let result = runEnvCommand(["env", "setup", "--profile", "cherry-sandbox", "--billing-profile", "cherry-member", "--domain", "preview.example.test", "--kit", box.kit.path],
                                   runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains("--billing-profile"))
        #expect(result.output.contains("management account"))
        #expect(!result.output.contains("not on yet"))
        #expect(!aws.costTagActive)
        // Sergio, round 3: a refusal exits 1 only after environment.json is written, with the tag inactive.
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        #expect((saved["costAllocationTag"] as? [String: Any])?["active"] as? Bool == false)
        #expect(saved["billingProfile"] as? String == "cherry-member")
        let mode = try FileManager.default.attributesOfItem(atPath: box.environment.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test("CF-630 F1 round 5: a --billing-profile that signs in to the sandbox account is never used for Cost Explorer")
    func billingProfileIsTheSandbox() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        // Both the same profile and another profile into the same sandbox account are refused.
        aws.profileAccounts["cherry-sandbox-admin"] = aws.account
        for billing in ["cherry-sandbox", "cherry-sandbox-admin"] {
            aws.commands = []
            let result = runEnvCommand(["env", "setup", "--profile", "cherry-sandbox", "--billing-profile", billing, "--domain", "preview.example.test", "--kit", box.kit.path],
                                       runner: aws, support: box.support, bundledKit: nil)
            #expect(result.code == 1, "\(result.output)")
            #expect(result.output.contains("management account"))
            #expect(!aws.commands.contains { $0.first == "aws" && $0[1] == "ce" }, "\(billing)")
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
            #expect((saved["costAllocationTag"] as? [String: Any])?["active"] as? Bool == false)
        }
    }

    @Test("CF-630 F1 round 5: a --billing-profile outside the management account is refused before any Cost Explorer call; --check says so")
    func billingProfileNotManagement() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        let result = runEnvCommand(["env", "setup", "--profile", "cherry-sandbox", "--billing-profile", "cherry-member", "--domain", "preview.example.test", "--kit", box.kit.path],
                                   runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains("444455556666"))
        #expect(result.output.contains("999988887777"))
        #expect(!aws.commands.contains { $0.first == "aws" && $0[1] == "ce" })
        aws.commands = []
        let check = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(check.code == 1)
        #expect(check.output.contains("missing:") && check.output.contains("management account"))
        #expect(!aws.commands.contains { $0.first == "aws" && $0[1] == "ce" })
    }

    @Test("CF-630 F1 round 5: the management account's profile refused by Cost Explorer is a denial, not a pending tag")
    func managementProfileDenied() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        aws.billingProfile = "nobody"  // Cost Explorer refuses every profile
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(result.output.contains("AWS refused the cost tag call"))
        #expect(!result.output.contains("not on yet"))
    }

    @Test("CF-630 F1 without --billing-profile setup never calls Cost Explorer, notes the tag is off, writes environment.json and exits 0")
    func noBillingProfileSkipsCostTag() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        // Even an account whose own profile could reach Cost Explorer is not asked: the sandbox profile is never used for it.
        aws.billingProfile = "cherry-sandbox"
        let result = runEnvCommand(["env", "setup", "--profile", "cherry-sandbox", "--domain", "preview.example.test", "--kit", box.kit.path],
                                   runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 0, "\(result.output)")
        #expect(!aws.commands.contains { $0.first == "aws" && $0[1] == "ce" })
        #expect(result.output.contains("cost tag cherry-preview-id is off"))
        #expect(result.output.contains("--billing-profile"))
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        #expect((saved["costAllocationTag"] as? [String: Any])?["active"] as? Bool == false)
        #expect(saved["billingProfile"] == nil)
        // --check prints the same note and does not count it as missing.
        aws.commands = []
        let check = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(check.code == 0, "\(check.output)")
        #expect(check.output.contains("cost tag cherry-preview-id is off"))
        #expect(!check.output.contains("missing: the cost tag"))
        #expect(!aws.commands.contains { $0.first == "aws" && $0[1] == "ce" })
    }

    @Test("CF-630 F9 --check fails when environment.json has a missing, empty or non-text kitBucket", arguments: ["missing", "empty", "number"])
    func checkBadKitBucket(_ kind: String) throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        switch kind {
        case "missing": saved.removeValue(forKey: "kitBucket")
        case "empty": saved["kitBucket"] = ""
        default: saved["kitBucket"] = 42
        }
        try JSONSerialization.data(withJSONObject: saved).write(to: box.environment)
        let result = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1, "\(result.output)")
        #expect(result.output.contains("missing:") && result.output.contains("kitBucket"))
    }

    @Test("CF-630 F8 round 4: a changed edge template and builder zip still read the ops template before any deploy")
    func readOpsTemplateEvenWhenParametersChanged() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        try Data(#"{"Parameters":{"PreviewDomain":{},"HostedZoneId":{},"KitBucket":{},"GateCodeKey":{}},"Description":"v3"}"#.utf8)
            .write(to: box.kit.appendingPathComponent("shared-edge.json"))
        try Data("print('build 3')\n".utf8).write(to: box.kit.appendingPathComponent("builder/build.py"))
        aws.getTemplateDeniedFor = ["cherry-preview-ops"]
        aws.commands = []
        let result = box.setup(aws)
        #expect(result.code == 1, "\(result.output)")
        #expect(!aws.ran("cloudformation deploy"))
        #expect(aws.commands.contains { $0.contains("get-template") && $0.contains("cherry-preview-ops") })
        #expect(result.output.contains("cherry-preview-ops"))
        #expect(result.output.contains("Already uploaded in this run:"))
        #expect(result.output.contains("builder/"))
        #expect(result.output.contains("templates/shared-edge-"))
    }

    @Test("CF-630 F9 round 4: a bad saved kitBucket is reported even when the profile is signed out")
    func checkBadKitBucketSignedOut() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        saved.removeValue(forKey: "kitBucket")
        try JSONSerialization.data(withJSONObject: saved).write(to: box.environment)
        aws.signedIn = false
        aws.commands = []
        let result = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains("kitBucket"))
        #expect(result.output.contains("aws sso login --profile cherry-sandbox"))
        // The saved file is judged before any AWS call.
        let kitLine = result.output.components(separatedBy: "\n").firstIndex { $0.contains("kitBucket") } ?? .max
        let loginLine = result.output.components(separatedBy: "\n").firstIndex { $0.contains("aws sso login") } ?? -1
        #expect(kitLine < loginLine)
    }

    @Test("CF-630 F8 both stacks are read before the first deploy; a read failure names the uploads that already happened")
    func readBothStacksBeforeDeploy() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        // The edge template changed, and the ops stack's template cannot be read: nothing deploys, not even the edge.
        try Data(#"{"Parameters":{"PreviewDomain":{},"HostedZoneId":{},"KitBucket":{},"GateCodeKey":{}},"Description":"v2"}"#.utf8)
            .write(to: box.kit.appendingPathComponent("shared-edge.json"))
        aws.getTemplateDeniedFor = ["cherry-preview-ops"]
        aws.commands = []
        let result = box.setup(aws)
        #expect(result.code == 1)
        #expect(!aws.ran("cloudformation deploy"))
        #expect(result.output.contains("cherry-preview-ops"))
        let uploaded = try #require(aws.commands.first { $0.contains("put-object") }.flatMap { args in args.firstIndex(of: "--key").map { args[$0 + 1] } })
        #expect(uploaded.hasPrefix("templates/shared-edge-"))
        #expect(result.output.contains("Already uploaded in this run: \(uploaded)"))
        // With nothing uploaded, the sentence says so.
        aws.commands = []
        let again = box.setup(aws)
        #expect(again.code == 1)
        #expect(again.output.contains("Nothing was uploaded in this run"))
        #expect(!aws.ran("cloudformation deploy"))
    }

    @Test("CF-630 F1 the billing calls use --billing-profile, which environment.json keeps for the next run and --check")
    func billingProfileIsKept() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        for args in aws.commands where args.first == "aws" && args[1] == "ce" {
            #expect(args.contains("cherry-billing"), "\(args)")
        }
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: box.environment)) as? [String: Any])
        #expect(saved["billingProfile"] as? String == "cherry-billing")
        aws.commands = []
        let check = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(check.code == 0, "\(check.output)")
        #expect(aws.commands.filter { $0.first == "aws" && $0[1] == "ce" }.allSatisfy { $0.contains("cherry-billing") })
    }

    @Test("CF-630 F3 --check fails for another domain than the saved and deployed one")
    func checkOtherDomain() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        aws.zones.append(("other.example.test.", "/hostedzone/ZOTHER", false))
        let result = runEnvCommand(["env", "setup", "--check", "--domain", "other.example.test"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains("other.example.test"))
        #expect(result.output.contains("preview.example.test"))
        // The stack itself serving another domain than the saved one fails too.
        aws.deployedDomain = "stale.example.test"
        let stale = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(stale.code == 1)
        #expect(stale.output.contains("stale.example.test"))
    }

    @Test("CF-630 F3 --check fails when a recorded code zip is gone from the kit bucket")
    func checkMissingCode() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        let reaper = try #require(aws.objects.first { $0.hasPrefix("reaper/") })
        aws.objects.remove(reaper)
        let result = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains(reaper))
    }

    @Test("CF-630 F3 an edge stack without a ReceiptRuleSet output fails --check")
    func checkNoRuleSetOutput() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        aws.edgeHasRuleSetOutput = false
        let result = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains("ReceiptRuleSet"))
    }

    @Test("CF-630 F4 a bare --check without environment.json names the file and exits 1")
    func bareCheckWithoutFile() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        let result = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains(box.environment.path))
        #expect(aws.commands.isEmpty)
    }

    @Test("CF-630 F5 an unchanged environment.json that is too open is set back to 0600; a 0600 file is not touched")
    func environmentPermissionsRepaired() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: box.environment.path)
        #expect(box.setup(aws).code == 0)
        let mode = try FileManager.default.attributesOfItem(atPath: box.environment.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test("CF-630 F5 a permission repair that fails is a failure, and a 0600 file gets no repair")
    func environmentPermissionRepairFails() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let environment: [String: Any] = ["profile": "cherry-sandbox"]
        var repairs = 0
        let failing: (String) throws -> Void = { _ in repairs += 1; throw CocoaError(.fileWriteNoPermission) }
        try writeTestLinkEnvironment(environment, to: box.environment, setOwnerOnly: failing)
        #expect(repairs == 0)
        try writeTestLinkEnvironment(environment, to: box.environment, setOwnerOnly: failing)
        #expect(repairs == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: box.environment.path)
        #expect(throws: TestLinkSetupError.self) { try writeTestLinkEnvironment(environment, to: box.environment, setOwnerOnly: failing) }
        #expect(repairs == 1)
    }

    @Test("CF-630 environment.json is written 0600 with the profile, region, domain and stack outputs, and no keys")
    func environmentFile() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        let attributes = try FileManager.default.attributesOfItem(atPath: box.environment.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let text = try String(contentsOf: box.environment, encoding: .utf8)
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["profile"] as? String == "cherry-sandbox")
        #expect(object["region"] as? String == "us-east-1")
        #expect(object["domain"] as? String == "preview.example.test")
        #expect(object["kitBucket"] as? String == "cherry-preview-kit-111122223333")
        let stacks = try #require(object["stacks"] as? [String: Any])
        let edge = try #require(stacks["edge"] as? [String: Any])
        #expect(edge["name"] as? String == "cherry-preview-edge")
        #expect((edge["outputs"] as? [String: String])?["ReceiptRuleSet"] == "cherry-preview")
        let ops = try #require(stacks["ops"] as? [String: Any])
        #expect((ops["outputs"] as? [String: String])?["SandboxesTable"] == "cherry-preview-sandboxes")
        for word in ["AccessKey", "SecretAccessKey", "SessionToken", "aws_secret", "aws_access", "Token"] {
            #expect(!text.localizedCaseInsensitiveContains(word), "\(word)")
        }
    }

    @Test("CF-630 env setup --check only reads, and names what is missing, inactive rule set included")
    func check() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(box.setup(aws).code == 0)
        aws.activeRuleSet = nil
        aws.commands = []
        // Without flags it reads the profile and the domain from environment.json.
        let result = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(result.code == 1)
        #expect(result.output.contains("cherry-preview"))
        #expect(result.output.lowercased().contains("rule set"))
        let writes = ["create", "put", "set-", "update", "deploy", "validate"]
        for args in aws.commands where args.first == "aws" {
            #expect(!writes.contains { args[2].hasPrefix($0) }, "\(args)")
        }
        #expect(!aws.commands.contains { $0.first == "python3" })
        aws.activeRuleSet = "cherry-preview"
        let healthy = runEnvCommand(["env", "setup", "--check"], runner: aws, support: box.support, bundledKit: nil)
        #expect(healthy.code == 0, "\(healthy.output)")
    }

    @Test("CF-630 --check before any setup says the stacks are missing")
    func checkBeforeSetup() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        let result = box.setup(aws, ["--check"])
        #expect(result.code == 1)
        #expect(result.output.contains("cherry-preview-edge"))
        #expect(result.output.contains("cherry-preview-ops"))
        #expect(!aws.ran("s3api create-bucket"))
        #expect(!FileManager.default.fileExists(atPath: box.environment.path))
    }

    @Test("CF-630 wrong use exits 2", arguments: [
        ["env"], ["env", "deploy"], ["env", "setup"], ["env", "setup", "--profile", "p"],
        ["env", "setup", "--profile", "p", "--domain", "bad domain"], ["env", "setup", "--profile", "p", "--domain", "a.test", "--what"],
        ["env", "setup", "--profile", "", "--domain", "a.test"],
    ])
    func wrongUse(_ args: [String]) throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        #expect(runEnvCommand(args, runner: aws, support: box.support, bundledKit: nil).code == 2)
        #expect(aws.commands.isEmpty)
    }

    @Test("CF-630 the kit comes from --kit or the app's Resources/kits/test-link; a missing kit is a plain failure")
    func kitLocation() throws {
        let box = try Sandbox()
        defer { box.cleanup() }
        let aws = FakeAWS()
        let bundled = runEnvCommand(["env", "setup", "--profile", "cherry-sandbox", "--domain", "preview.example.test"],
                                    runner: aws, support: box.support, bundledKit: box.kit)
        #expect(bundled.code == 0, "\(bundled.output)")
        let missing = runEnvCommand(["env", "setup", "--profile", "cherry-sandbox", "--domain", "preview.example.test"],
                                    runner: FakeAWS(), support: box.support, bundledKit: box.root.appendingPathComponent("nowhere"))
        #expect(missing.code == 1)
        #expect(missing.output.contains("--kit"))
    }
}

/// Names in a zip's central directory, in order.
private func zipEntryNames(_ data: Data) throws -> [String] {
    let bytes = [UInt8](data)
    func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
    func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
    let end = try #require((0...(bytes.count - 22)).reversed().first { u32($0) == 0x0605_4b50 })
    var at = u32(end + 16)
    var names: [String] = []
    for _ in 0..<u16(end + 10) {
        #expect(u32(at) == 0x0201_4b50)
        let length = u16(at + 28), extra = u16(at + 30), comment = u16(at + 32)
        names.append(String(decoding: bytes[(at + 46)..<(at + 46 + length)], as: UTF8.self))
        at += 46 + length + extra + comment
    }
    return names
}
