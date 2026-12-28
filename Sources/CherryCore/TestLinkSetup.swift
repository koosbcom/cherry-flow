import Foundation

// CF-630: `cherry-flow env setup` checks and deploys the test link's shared stacks in the sandbox account:
// login, the domain's hosted zone, the kit bucket and code zips, validate-template, the edge then the ops stack,
// the SES receipt rule set CloudFormation leaves inactive, the cost tag, and environment.json for the app.
// Every AWS call goes through the `aws` CLI with the named profile, so the credentials stay in the profile.

public let testLinkRegion = "us-east-1"
public let testLinkEdgeStack = "cherry-preview-edge"
public let testLinkOpsStack = "cherry-preview-ops"
public let testLinkCostTag = "cherry-preview-id"

let envUsage = """
Usage: cherry-flow env setup --profile <aws profile> --domain <preview subdomain> [--billing-profile <aws profile>] [--kit <folder>]
       cherry-flow env setup --check [--profile <aws profile>] [--domain <preview subdomain>] [--billing-profile <aws profile>]
Deploys cherry-preview-edge and cherry-preview-ops in the sandbox account (us-east-1) and writes
~/Library/Application Support/Cherry Flow/test-link/environment.json. --check only reads and says what is missing.
--billing-profile is a profile in the organization's management account, which alone can turn on cost allocation
tags. Without it, setup leaves the cost tag off and says how to turn it on; the sandbox profile is never used for it.
Without --profile, --domain or --billing-profile, the values come from environment.json.
"""

/// Runs `cherry-flow env …`. Exit codes: 0 done, 1 failed or something missing, 2 wrong use.
/// `support` is ~/Library/Application Support/Cherry Flow; `bundledKit` is the app's Resources/kits/test-link.
public func runEnvCommand(_ args: [String], runner: CommandRunner, support: URL, bundledKit: URL?) -> (code: Int32, output: String) {
    guard args.count >= 2, args[0] == "env" else { return (2, envUsage) }
    if ["--help", "-h", "help"].contains(args[1]) { return (0, envUsage) }
    guard args[1] == "setup" else { return (2, envUsage) }
    var options: [String: String] = [:]
    var check = false
    var tokens = args.dropFirst(2).makeIterator()
    while let option = tokens.next() {
        switch option {
        case "--check": check = true
        case "--help", "-h": return (0, envUsage)
        case "--profile", "--domain", "--kit", "--billing-profile":
            guard options[option] == nil, let value = tokens.next(), !value.isEmpty, !value.hasPrefix("--") else { return (2, envUsage) }
            options[option] = value
        default: return (2, envUsage)
        }
    }
    let file = testLinkEnvironmentFile(support: support)
    let saved = readTestLinkEnvironment(file)
    // A check is valid with no flags at all; then it needs the saved settings, and their absence is a missing file, not wrong use.
    if check, saved == nil, options["--profile"] == nil || options["--domain"] == nil {
        return (1, "missing: \(file.path) does not exist or cannot be read, so there is no saved profile and domain to check. Run env setup first, or pass --profile and --domain.")
    }
    let profilePattern = #"^[A-Za-z0-9][A-Za-z0-9_.+@=-]*$"#
    guard let profile = options["--profile"] ?? saved?["profile"] as? String,
          let domain = options["--domain"] ?? saved?["domain"] as? String,
          profile.range(of: profilePattern, options: .regularExpression) != nil,
          domain.range(of: #"^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]$"#, options: .regularExpression) != nil
    else { return (2, envUsage) }
    let savedBilling = (saved?["billingProfile"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let billingProfile = options["--billing-profile"] ?? savedBilling
    if let billingProfile, billingProfile.range(of: profilePattern, options: .regularExpression) == nil { return (2, envUsage) }

    let work = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-env-setup-\(UUID().uuidString)", isDirectory: true)
    do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) } catch {
        return (1, "Could not make a temporary folder for the setup: \(error.localizedDescription)")
    }
    defer { try? FileManager.default.removeItem(at: work) }
    let aws = TestLinkAWS(runner: runner, profile: profile, work: work)
    // Cost Explorer is asked only with the management account's profile, never with the sandbox profile.
    let billing = billingProfile.map { TestLinkAWS(runner: runner, profile: $0, work: work) }
    if check { return checkTestLinkEnvironment(aws: aws, billing: billing, domain: domain, file: file, saved: saved) }

    let kit = options["--kit"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? bundledKit
    guard let kit, testLinkKitMissing(kit).isEmpty else {
        let place = kit?.path ?? "the app's Resources/kits/test-link"
        return (1, "The test-link kit is not complete at \(place). Pass the kit's folder with --kit <folder> (kits/test-link in the repo).")
    }
    var log = TestLinkLog()
    do {
        try setUpTestLinkEnvironment(aws: aws, billing: billing, domain: domain, kit: kit, file: file, log: &log)
        return (0, log.text)
    } catch let error as TestLinkSetupError {
        log.say(error.sentence)
        return (1, log.text)
    } catch {
        log.say("Setup stopped: \(error.localizedDescription)")
        return (1, log.text)
    }
}

struct TestLinkSetupError: Error { var sentence: String }

struct TestLinkLog {
    var lines: [String] = []
    mutating func say(_ line: String) { lines.append(line) }
    var text: String { lines.joined(separator: "\n") }
}

/// The `aws` CLI with the profile and region on every call, in JSON, never paging.
struct TestLinkAWS {
    var runner: CommandRunner
    var profile: String
    var region = testLinkRegion
    var work: URL

    func call(_ words: [String]) -> CommandResult {
        runner.run(["aws"] + words + ["--profile", profile, "--region", region, "--output", "json", "--no-cli-pager"], in: work)
    }

    func json(_ words: [String]) -> (result: CommandResult, object: [String: Any]?) {
        let result = call(words)
        let object = result.status == 0 ? (try? JSONSerialization.jsonObject(with: Data(result.out.utf8))) as? [String: Any] : nil
        return (result, object)
    }

    var loginSentence: String {
        "AWS did not accept the profile \(profile). Sign in with `aws sso login --profile \(profile)` (or fix the profile in ~/.aws/config), then run this again."
    }
}

/// AWS's own words for a failed call: the stderr lines, without the "An error occurred (…) when calling …:" prefix.
func awsMessage(_ result: CommandResult) -> String {
    let lines = (result.err.isEmpty ? result.out : result.err).split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let text = lines.joined(separator: " ")
    if let range = text.range(of: #"An error occurred \([^)]*\) when calling the [A-Za-z]+ operation: "#, options: .regularExpression) {
        return String(text[range.upperBound...])
    }
    return text.isEmpty ? "exit status \(result.status)" : text
}

/// True when AWS said the bucket or object is not there (as opposed to not readable).
func awsNotFound(_ result: CommandResult) -> Bool {
    result.err.contains("(404)") || result.err.contains("Not Found") || result.err.contains("NoSuchBucket") || result.err.contains("NoSuchKey")
}

func testLinkEnvironmentFile(support: URL) -> URL {
    support.appendingPathComponent("test-link", isDirectory: true).appendingPathComponent("environment.json")
}

func readTestLinkEnvironment(_ file: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: file) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

/// Files setup needs from the kit; empty when the kit is complete.
func testLinkKitMissing(_ kit: URL) -> [String] {
    ["shared-edge.json", "shared-ops.json", "gate/handler.py", "gate/requirements.txt", "builder/build.py", "reaper/handler.py"]
        .filter { !FileManager.default.fileExists(atPath: kit.appendingPathComponent($0).path) }
}

func testLinkKitBucket(account: String) -> String { "cherry-preview-kit-\(account)" }

// MARK: - Steps shared by setup and --check

func testLinkAccount(_ aws: TestLinkAWS) throws -> String {
    let (_, object) = aws.json(["sts", "get-caller-identity"])
    guard let account = object?["Account"] as? String, !account.isEmpty else { throw TestLinkSetupError(sentence: aws.loginSentence) }
    return account
}

/// The public hosted zone named exactly `domain`, as its bare id (no /hostedzone/), or nil when there is none.
func testLinkHostedZone(_ aws: TestLinkAWS, domain: String) throws -> String? {
    let (result, object) = aws.json(["route53", "list-hosted-zones-by-name", "--dns-name", domain])
    guard let object else { throw TestLinkSetupError(sentence: "Could not list the Route 53 hosted zones: \(awsMessage(result))") }
    let zones = object["HostedZones"] as? [[String: Any]] ?? []
    let zone = zones.first { zone in
        let config = zone["Config"] as? [String: Any]
        return (zone["Name"] as? String) == domain + "." && (config?["PrivateZone"] as? Bool) != true
    }
    return (zone?["Id"] as? String).map { $0.replacingOccurrences(of: "/hostedzone/", with: "") }
}

func noZoneSentence(_ domain: String) -> String {
    "There is no public hosted zone for \(domain) in this account. Delegate the subdomain first: create the hosted zone \(domain) in the sandbox account and add its NS records at the parent domain, then run this again."
}

struct TestLinkStackState {
    var status: String
    var outputs: [String: String]
    var parameters: [String: String]
    /// The last create or update finished and was not rolled back.
    var isClean: Bool { status.hasSuffix("_COMPLETE") && !status.contains("ROLLBACK") && !status.hasPrefix("DELETE") }
}

/// A stack's status, outputs and parameters, or nil when it does not exist.
func testLinkStack(_ aws: TestLinkAWS, _ name: String) throws -> TestLinkStackState? {
    let (result, object) = aws.json(["cloudformation", "describe-stacks", "--stack-name", name])
    guard let object else {
        if result.err.contains("does not exist") { return nil }
        throw TestLinkSetupError(sentence: "Could not read the stack \(name): \(awsMessage(result))")
    }
    guard let stack = (object["Stacks"] as? [[String: Any]])?.first else { return nil }
    var outputs: [String: String] = [:]
    for output in stack["Outputs"] as? [[String: Any]] ?? [] {
        if let key = output["OutputKey"] as? String, let value = output["OutputValue"] as? String { outputs[key] = value }
    }
    var parameters: [String: String] = [:]
    for parameter in stack["Parameters"] as? [[String: Any]] ?? [] {
        if let key = parameter["ParameterKey"] as? String, let value = parameter["ParameterValue"] as? String { parameters[key] = value }
    }
    return TestLinkStackState(status: stack["StackStatus"] as? String ?? "", outputs: outputs, parameters: parameters)
}

/// True when the stack's deployed (original) template is the same JSON as `local`; a template that differs or does not
/// parse answers false, so setup deploys. A template AWS will not give back throws: deploying blind would leave an
/// empty change set behind whenever nothing changed.
func deployedTemplateMatches(_ aws: TestLinkAWS, stack: String, local: Data) throws -> Bool {
    let (result, object) = aws.json(["cloudformation", "get-template", "--stack-name", stack, "--template-stage", "Original"])
    guard result.status == 0 else {
        throw TestLinkSetupError(sentence: "Could not read the deployed template of the stack \(stack): \(awsMessage(result)) Setup stopped before deploying, so nothing changed. Give the profile cloudformation:GetTemplate, then run this again.")
    }
    // The CLI prints a JSON template's body as an object; a YAML or older answer is a string.
    var body = object?["TemplateBody"]
    if let text = body as? String { body = try? JSONSerialization.jsonObject(with: Data(text.utf8)) }
    guard let body, let mine = try? JSONSerialization.jsonObject(with: local) else { return false }
    let canonical = { (value: Any) in try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
    guard let theirs = canonical(body), let ours = canonical(mine) else { return false }
    return theirs == ours
}

func activeRuleSet(_ aws: TestLinkAWS) throws -> String? {
    let result = aws.call(["ses", "describe-active-receipt-rule-set"])
    guard result.status == 0 else { throw TestLinkSetupError(sentence: "Could not read the active SES receipt rule set: \(awsMessage(result))") }
    let object = (try? JSONSerialization.jsonObject(with: Data(result.out.utf8))) as? [String: Any]
    return (object?["Metadata"] as? [String: Any])?["Name"] as? String
}

/// True when AWS refused the call for lack of rights, as Cost Explorer does for a member account's profile.
func awsAccessDenied(_ result: CommandResult) -> Bool {
    result.status != 0 && ["AccessDenied", "UnauthorizedOperation", "not authorized", "Linked account"].contains { result.err.contains($0) }
}

/// What setup and --check say when no billing profile is known.
let costTagOffSentence = "The cost tag \(testLinkCostTag) is off: only the organization's management account can turn it on. Run env setup again with --billing-profile <management account profile> to turn it on."

func costTagDeniedSentence(_ billing: TestLinkAWS, _ result: CommandResult) -> String {
    "AWS refused the cost tag call for profile \(billing.profile): \(awsMessage(result)) Cost allocation tags are turned on from the organization's management account, not from a member account: run again with --billing-profile <management account profile>."
}

/// Proves the billing profile is the organization's management account before any Cost Explorer call: it must sign in
/// to an account other than the sandbox, and the organization must name that account as its management account.
func confirmManagementAccount(_ billing: TestLinkAWS, sandboxAccount: String) throws {
    let (who, identity) = billing.json(["sts", "get-caller-identity"])
    guard let account = identity?["Account"] as? String, !account.isEmpty else {
        throw TestLinkSetupError(sentence: "AWS did not accept the billing profile \(billing.profile): \(awsMessage(who)) Sign in with `aws sso login --profile \(billing.profile)`, then run this again.")
    }
    guard account != sandboxAccount else {
        throw TestLinkSetupError(sentence: "The billing profile \(billing.profile) signs in to the sandbox account \(account), so it was not used for the cost tag. Cost allocation tags are turned on from the organization's management account: run again with --billing-profile <management account profile>.")
    }
    let (result, object) = billing.json(["organizations", "describe-organization"])
    let organization = object?["Organization"] as? [String: Any]
    guard let management = organization?["MasterAccountId"] as? String, !management.isEmpty else {
        throw TestLinkSetupError(sentence: "Could not confirm that the billing profile \(billing.profile) is the organization's management account: \(awsMessage(result)) Run again with --billing-profile <management account profile>.")
    }
    guard management == account else {
        throw TestLinkSetupError(sentence: "The billing profile \(billing.profile) signs in to account \(account), but the organization's management account is \(management). Only the management account can turn on cost allocation tags: run again with --billing-profile <a profile in \(management)>.")
    }
}

/// Whether the cost tag is active, read with the billing profile. A refusal or an error throws a plain sentence.
func costTagActive(_ billing: TestLinkAWS) throws -> Bool {
    let (result, object) = billing.json(["ce", "list-cost-allocation-tags", "--tag-keys", testLinkCostTag])
    if awsAccessDenied(result) { throw TestLinkSetupError(sentence: costTagDeniedSentence(billing, result)) }
    guard let object else { throw TestLinkSetupError(sentence: "Could not read the cost tag \(testLinkCostTag): \(awsMessage(result))") }
    let tags = object["CostAllocationTags"] as? [[String: Any]] ?? []
    return tags.contains { ($0["TagKey"] as? String) == testLinkCostTag && ($0["Status"] as? String) == "Active" }
}

// MARK: - Setup

func setUpTestLinkEnvironment(aws: TestLinkAWS, billing: TestLinkAWS?, domain: String, kit: URL, file: URL, log: inout TestLinkLog) throws {
    // 1. Who we are; a profile that is not signed in stops here.
    let account = try testLinkAccount(aws)
    log.say("Signed in to account \(account) with profile \(aws.profile).")

    // 2. The subdomain must already be delegated to this account.
    guard let zone = try testLinkHostedZone(aws, domain: domain) else { throw TestLinkSetupError(sentence: noZoneSentence(domain)) }
    log.say("Hosted zone \(zone) holds \(domain).")

    // 3. The code zips, built before anything is created so a failed build leaves the account as it was; then the bucket.
    let zips = try testLinkCodeZips(kit: kit, work: aws.work, runner: aws.runner)
    let bucket = testLinkKitBucket(account: account)
    let head = aws.call(["s3api", "head-bucket", "--bucket", bucket])
    if head.status != 0 {
        guard awsNotFound(head) else {
            throw TestLinkSetupError(sentence: "The bucket \(bucket) exists but this profile cannot use it: \(awsMessage(head))")
        }
        let made = aws.call(["s3api", "create-bucket", "--bucket", bucket])
        guard made.status == 0 else { throw TestLinkSetupError(sentence: "Could not create the bucket \(bucket): \(awsMessage(made))") }
        let blocked = aws.call(["s3api", "put-public-access-block", "--bucket", bucket, "--public-access-block-configuration",
                                "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"])
        guard blocked.status == 0 else { throw TestLinkSetupError(sentence: "Could not block public access on \(bucket): \(awsMessage(blocked))") }
        log.say("Created the bucket \(bucket).")
    }
    var keys: [String: String] = [:]
    var uploaded: [String] = []
    for zip in zips {
        if try uploadIfMissing(aws, bucket: bucket, key: zip.key, file: zip.file, log: &log) { uploaded.append(zip.key) }
        keys[zip.name] = zip.key
    }

    // 4. validate-template reads the templates from the bucket: shared-ops.json is over the 51,200-byte limit for an inline body.
    let templates = [(name: "shared-edge.json", stack: testLinkEdgeStack), (name: "shared-ops.json", stack: testLinkOpsStack)]
    var templateKeys: [String: String] = [:]
    for template in templates {
        let path = kit.appendingPathComponent(template.name)
        let data: Data
        do { data = try Data(contentsOf: path) } catch { throw TestLinkSetupError(sentence: "Could not read \(path.path): \(error.localizedDescription)") }
        let stem = template.name.replacingOccurrences(of: ".json", with: "")
        let key = "templates/\(stem)-\(judgeSHA256Hex(bytes: [UInt8](data))).json"
        if try uploadIfMissing(aws, bucket: bucket, key: key, file: path, log: &log) { uploaded.append(key) }
        templateKeys[template.name] = key
    }
    for template in templates {
        let url = "https://\(bucket).s3.\(aws.region).amazonaws.com/\(templateKeys[template.name] ?? "")"
        let result = aws.call(["cloudformation", "validate-template", "--template-url", url])
        guard result.status == 0 else { throw TestLinkSetupError(sentence: "The template \(template.name) is not valid: \(awsMessage(result))") }
        log.say("\(template.name) is valid.")
    }

    // 5. The edge stack, then the ops stack, which imports the edge's exports. A stack already deployed cleanly with the
    // same template and parameters is left alone: `deploy` would still make an empty change set and leave it behind.
    let parameters: [String: KeyValuePairs<String, String>] = [
        testLinkEdgeStack: ["PreviewDomain": domain, "HostedZoneId": zone, "KitBucket": bucket, "GateCodeKey": keys["gate"] ?? ""],
        testLinkOpsStack: ["KitBucket": bucket, "BuilderCodeKey": keys["builder"] ?? "", "ReaperCodeKey": keys["reaper"] ?? ""],
    ]
    // Every existing stack is read and its template compared before the first deploy, whatever its parameters, so a
    // read that fails changes no stack.
    var outputs: [String: [String: String]] = [:]
    do {
        for template in templates {
            guard let current = try testLinkStack(aws, template.stack) else { continue }
            let path = kit.appendingPathComponent(template.name)
            let local: Data
            do { local = try Data(contentsOf: path) } catch {
                throw TestLinkSetupError(sentence: "Could not read \(path.path): \(error.localizedDescription)")
            }
            let sameTemplate = try deployedTemplateMatches(aws, stack: template.stack, local: local)
            let wanted = parameters[template.stack] ?? [:]
            if sameTemplate, current.isClean, wanted.allSatisfy({ current.parameters[$0.key] == $0.value }) {
                outputs[template.stack] = current.outputs
            }
        }
    } catch let error as TestLinkSetupError {
        let uploads = uploaded.isEmpty ? "Nothing was uploaded in this run."
            : "Already uploaded in this run: \(uploaded.joined(separator: ", ")) (they stay in the bucket and the next run reuses them)."
        throw TestLinkSetupError(sentence: "\(error.sentence) No stack was deployed. \(uploads)")
    }
    for template in templates {
        let wanted = parameters[template.stack] ?? [:]
        if outputs[template.stack] != nil {
            log.say("\(template.stack) is up to date.")
            continue
        }
        let result = aws.call(["cloudformation", "deploy", "--stack-name", template.stack,
                               "--template-file", kit.appendingPathComponent(template.name).path,
                               "--s3-bucket", bucket, "--s3-prefix", "templates/deploy",
                               "--capabilities", "CAPABILITY_IAM", "CAPABILITY_NAMED_IAM", "--no-fail-on-empty-changeset",
                               "--parameter-overrides"] + wanted.map { "\($0.key)=\($0.value)" } + ["--tags", "cherry-preview=shared"])
        guard result.status == 0 else {
            throw TestLinkSetupError(sentence: "The stack \(template.stack) did not deploy: \(awsMessage(result)) See its events with `aws cloudformation describe-stack-events --stack-name \(template.stack) --profile \(aws.profile) --region \(aws.region)`.")
        }
        guard let stack = try testLinkStack(aws, template.stack) else {
            throw TestLinkSetupError(sentence: "The stack \(template.stack) deployed but AWS does not list it. Run this again.")
        }
        outputs[template.stack] = stack.outputs
        log.say(result.out.contains("No changes to deploy") ? "\(template.stack) is up to date." : "Deployed \(template.stack).")
    }

    // 6. CloudFormation makes the receipt rule set but cannot make it the active one.
    guard let ruleSet = outputs[testLinkEdgeStack]?["ReceiptRuleSet"], !ruleSet.isEmpty else {
        throw TestLinkSetupError(sentence: "The stack \(testLinkEdgeStack) has no ReceiptRuleSet output, so e-mail receiving was not turned on.")
    }
    if try activeRuleSet(aws) != ruleSet {
        let result = aws.call(["ses", "set-active-receipt-rule-set", "--rule-set-name", ruleSet])
        guard result.status == 0 else { throw TestLinkSetupError(sentence: "Could not turn on the e-mail rule set \(ruleSet): \(awsMessage(result))") }
        log.say("Turned on the e-mail rule set \(ruleSet).")
    }

    // 7. The cost tag, only with the management account's billing profile. Without one, the tag stays off with a note.
    // With one, a refusal or a per-tag error other than "not seen yet" fails setup, after environment.json is written.
    var tagActive = false
    var tagFailure: TestLinkSetupError?
    if let billing {
        do {
            try confirmManagementAccount(billing, sandboxAccount: account)
            tagActive = try turnOnCostTag(billing, log: &log)
        } catch let error as TestLinkSetupError {
            tagFailure = error
        }
    } else {
        log.say(costTagOffSentence)
    }

    // 8. environment.json: names and outputs only, no credentials.
    let environment: [String: Any] = [
        "profile": aws.profile, "region": aws.region, "domain": domain, "account": account, "hostedZoneId": zone,
        "kitBucket": bucket, "code": keys, "receiptRuleSet": ruleSet,
        "costAllocationTag": ["key": testLinkCostTag, "active": tagActive],
        "stacks": [
            "edge": ["name": testLinkEdgeStack, "outputs": outputs[testLinkEdgeStack] ?? [:]],
            "ops": ["name": testLinkOpsStack, "outputs": outputs[testLinkOpsStack] ?? [:]],
        ],
    ]
    var record = environment
    if let billing { record["billingProfile"] = billing.profile }
    try writeTestLinkEnvironment(record, to: file)
    log.say("Wrote \(file.path).")
    if let tagFailure { throw tagFailure }
    log.say("The sandbox account is ready for test links on \(domain).")
}

/// Turns on the cost tag with the billing profile; true when it is on. "Not seen yet" is a note, anything else throws.
func turnOnCostTag(_ billing: TestLinkAWS, log: inout TestLinkLog) throws -> Bool {
    if try costTagActive(billing) { return true }
    let (result, object) = billing.json(["ce", "update-cost-allocation-tags-status", "--cost-allocation-tags-status", "TagKey=\(testLinkCostTag),Status=Active"])
    if awsAccessDenied(result) { throw TestLinkSetupError(sentence: costTagDeniedSentence(billing, result)) }
    guard let object else { throw TestLinkSetupError(sentence: "Could not turn on the cost tag \(testLinkCostTag): \(awsMessage(result))") }
    let errors = object["Errors"] as? [[String: Any]] ?? []
    // Only "AWS has not seen this key yet" is a wait; any other per-tag error is a failure.
    if let failure = errors.first(where: { ($0["Code"] as? String) != "TagKeysNotFoundException" }) {
        let code = failure["Code"] as? String ?? "no error code"
        throw TestLinkSetupError(sentence: "AWS did not turn on the cost tag \(testLinkCostTag): \(code): \(failure["Message"] as? String ?? "no message")")
    }
    if errors.isEmpty {
        log.say("Turned on the cost tag \(testLinkCostTag).")
        return true
    }
    let reason = errors.first.flatMap { $0["Message"] as? String } ?? "no reason given"
    log.say("The cost tag \(testLinkCostTag) is not on yet (\(reason)). AWS turns it on only after a test link has used it; run env setup again after the first one.")
    return false
}

/// Uploads the file unless the key is already there; true when it uploaded.
@discardableResult
func uploadIfMissing(_ aws: TestLinkAWS, bucket: String, key: String, file: URL, log: inout TestLinkLog) throws -> Bool {
    let head = aws.call(["s3api", "head-object", "--bucket", bucket, "--key", key])
    if head.status == 0 { return false }
    guard awsNotFound(head) else { throw TestLinkSetupError(sentence: "Could not read s3://\(bucket)/\(key): \(awsMessage(head))") }
    let put = aws.call(["s3api", "put-object", "--bucket", bucket, "--key", key, "--body", file.path])
    guard put.status == 0 else { throw TestLinkSetupError(sentence: "Could not upload s3://\(bucket)/\(key): \(awsMessage(put))") }
    log.say("Uploaded \(key).")
    return true
}

/// Writes the file 0600 in a 0700 folder, through a temporary file and a rename. An unchanged 0600 file is left alone;
/// an unchanged file with other permissions is set back to 0600, and a failure to do so is an error.
func writeTestLinkEnvironment(_ environment: [String: Any], to file: URL,
                              setOwnerOnly: (String) throws -> Void = { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: $0) }) throws {
    let data: Data
    do { data = try JSONSerialization.data(withJSONObject: environment, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8) } catch {
        throw TestLinkSetupError(sentence: "Could not write environment.json: \(error.localizedDescription)")
    }
    let manager = FileManager.default
    if (try? Data(contentsOf: file)) == data {
        let mode = ((try? manager.attributesOfItem(atPath: file.path))?[.posixPermissions] as? NSNumber)?.intValue
        if mode == 0o600 { return }
        do { try setOwnerOnly(file.path) } catch {
            throw TestLinkSetupError(sentence: "\(file.path) is readable by others and could not be set to owner-only (0600): \(error.localizedDescription)")
        }
        return
    }
    let folder = file.deletingLastPathComponent()
    do {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = folder.appendingPathComponent(".environment-\(UUID().uuidString).json")
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw TestLinkSetupError(sentence: "Could not write \(temporary.path).")
        }
        if rename(temporary.path, file.path) != 0 {
            try? manager.removeItem(at: temporary)
            throw TestLinkSetupError(sentence: "Could not put environment.json in place at \(file.path).")
        }
    } catch let error as TestLinkSetupError {
        throw error
    } catch {
        throw TestLinkSetupError(sentence: "Could not write \(file.path): \(error.localizedDescription)")
    }
}

// MARK: - Check

func checkTestLinkEnvironment(aws: TestLinkAWS, billing: TestLinkAWS?, domain: String, file: URL, saved: [String: Any]?) -> (code: Int32, output: String) {
    var log = TestLinkLog()
    var missing = 0
    func lack(_ line: String) { log.say("missing: " + line); missing += 1 }
    if let saved {
        let savedDomain = saved["domain"] as? String ?? ""
        if savedDomain == domain { log.say("ok: \(file.path) is for \(domain)") } else {
            lack("\(file.path) is for \(savedDomain.isEmpty ? "no domain" : savedDomain), not \(domain) (run env setup --domain \(domain))")
        }
    } else {
        lack("\(file.path) (run env setup)")
    }
    // The saved file is judged before any AWS call, so a signed-out profile does not hide a broken file.
    var savedBucket: String?
    if let saved {
        if let text = saved["kitBucket"] as? String, !text.isEmpty { savedBucket = text } else {
            lack("\(file.path) has no usable kitBucket (it is missing, empty or not text) (run env setup)")
        }
    }
    do {
        let account = try testLinkAccount(aws)
        log.say("ok: signed in to account \(account) with profile \(aws.profile)")
        if let savedAccount = saved?["account"] as? String, savedAccount != account {
            lack("\(file.path) is for account \(savedAccount), but profile \(aws.profile) signs in to \(account)")
        }
        if let zone = try testLinkHostedZone(aws, domain: domain) {
            log.say("ok: hosted zone \(zone) for \(domain)")
        } else {
            lack(noZoneSentence(domain))
        }
        let bucket = testLinkKitBucket(account: account)
        let head = aws.call(["s3api", "head-bucket", "--bucket", bucket])
        if head.status == 0 {
            log.say("ok: bucket \(bucket)")
        } else {
            lack("bucket \(bucket) (\(awsMessage(head)))")
        }
        var ruleSet: String?
        var deployed: [String: TestLinkStackState] = [:]
        for name in [testLinkEdgeStack, testLinkOpsStack] {
            guard let stack = try testLinkStack(aws, name) else { lack("stack \(name) (run env setup)"); continue }
            deployed[name] = stack
            if stack.isClean {
                log.say("ok: stack \(name) is \(stack.status)")
            } else {
                lack("stack \(name) is \(stack.status), not deployed cleanly (run env setup)")
            }
            guard name == testLinkEdgeStack else { continue }
            let served = stack.outputs["Domain"] ?? ""
            if served == domain { log.say("ok: stack \(name) serves \(domain)") } else {
                lack("stack \(name) serves \(served.isEmpty ? "no domain" : served), not \(domain) (run env setup --domain \(domain))")
            }
            let name = stack.outputs["ReceiptRuleSet"]?.trimmingCharacters(in: .whitespaces) ?? ""
            if name.isEmpty { lack("stack \(testLinkEdgeStack) has no ReceiptRuleSet output, so no e-mail rule set can be turned on") } else { ruleSet = name }
        }
        // The code the stacks run, read from their parameters: each zip must be in the bucket the stack names, and be the
        // one environment.json recorded. A stack that is not deployed falls back to the recorded key.
        let savedCode = saved?["code"] as? [String: String] ?? [:]
        for (name, stackName, parameter) in [("gate", testLinkEdgeStack, "GateCodeKey"), ("builder", testLinkOpsStack, "BuilderCodeKey"),
                                             ("reaper", testLinkOpsStack, "ReaperCodeKey")] {
            let recorded = savedCode[name] ?? ""
            var codeBucket = savedBucket ?? bucket
            var key = recorded
            if let stack = deployed[stackName] {
                codeBucket = stack.parameters["KitBucket"] ?? ""
                key = stack.parameters[parameter] ?? ""
                if codeBucket.isEmpty || key.isEmpty { lack("stack \(stackName) names no \(name) code (\(parameter)) (run env setup)"); continue }
                if saved != nil, key != recorded {
                    lack("stack \(stackName) runs \(name) code \(key), but \(file.path) records \(recorded.isEmpty ? "none" : recorded) (run env setup)")
                }
                if let savedBucket, savedBucket != codeBucket {
                    lack("stack \(stackName) reads code from \(codeBucket), but \(file.path) records \(savedBucket) (run env setup)")
                }
            } else if saved == nil {
                continue
            } else if recorded.isEmpty {
                lack("\(file.path) records no \(name) code (run env setup)")
                continue
            }
            let object = aws.call(["s3api", "head-object", "--bucket", codeBucket, "--key", key])
            if object.status == 0 { log.say("ok: s3://\(codeBucket)/\(key), the \(name) code") } else {
                lack("s3://\(codeBucket)/\(key), the \(name) code \(deployed[stackName] == nil ? "recorded" : "stack \(stackName) runs") (\(awsMessage(object))) (run env setup)")
            }
        }
        if let ruleSet {
            if try activeRuleSet(aws) == ruleSet { log.say("ok: the e-mail rule set \(ruleSet) is active") } else {
                lack("the e-mail rule set \(ruleSet) is not active, so test-link e-mail is not received (run env setup)")
            }
        }
        // Without a billing profile the tag is knowingly off: a note, not something missing.
        if let billing {
            do {
                try confirmManagementAccount(billing, sandboxAccount: account)
                if try costTagActive(billing) { log.say("ok: the cost tag \(testLinkCostTag) is active") } else {
                    lack("the cost tag \(testLinkCostTag) is not active (run env setup after the first test link)")
                }
            } catch let error as TestLinkSetupError {
                lack(error.sentence)
            }
        } else {
            log.say("note: " + costTagOffSentence)
        }
    } catch let error as TestLinkSetupError {
        lack(error.sentence)
    } catch {
        lack(error.localizedDescription)
    }
    log.say(missing == 0 ? "Everything is in place." : "\(missing) thing(s) missing.")
    return (missing == 0 ? 0 : 1, log.text)
}

// MARK: - Code zips

/// One code zip for the stacks: its name, its S3 key (`<name>/<sha256 of the zip>.zip`) and the file.
struct TestLinkCodeZip: Equatable, Sendable { var name: String; var key: String; var file: URL }

/// Builds the gate (handler.py and its packages), builder (build.py) and reaper (reaper.py) zips under `work`.
/// The bytes depend only on the files' names, contents and executable bit, so unchanged code gets the same key.
func testLinkCodeZips(kit: URL, work: URL, runner: CommandRunner) throws -> [TestLinkCodeZip] {
    let manager = FileManager.default
    let stage = work.appendingPathComponent("code", isDirectory: true)
    try? manager.removeItem(at: stage)
    let layout: [(name: String, files: [(from: String, to: String)])] = [
        ("gate", [("gate/handler.py", "handler.py")]),
        ("builder", [("builder/build.py", "build.py")]),
        ("reaper", [("reaper/handler.py", "reaper.py")]),
    ]
    var zips: [TestLinkCodeZip] = []
    for part in layout {
        let folder = stage.appendingPathComponent(part.name, isDirectory: true)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in part.files { try manager.copyItem(at: kit.appendingPathComponent(file.from), to: folder.appendingPathComponent(file.to)) }
        } catch {
            throw TestLinkSetupError(sentence: "Could not copy the \(part.name) code from the kit: \(error.localizedDescription)")
        }
        if part.name == "gate" {
            // Lambda's python3.12 boto3 has no awscrt, so the gate ships its own (see gate/requirements.txt).
            let pip = runner.run(["python3", "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "--no-compile",
                                  "--target", folder.path, "--platform", "manylinux2014_x86_64", "--implementation", "cp",
                                  "--python-version", "3.12", "--only-binary=:all:",
                                  "-r", kit.appendingPathComponent("gate/requirements.txt").path], in: work)
            guard pip.status == 0 else {
                throw TestLinkSetupError(sentence: "Could not fetch the gate's Python packages with pip: \(awsMessage(pip))")
            }
        }
        let data = try deterministicZip(folder: folder)
        let file = stage.appendingPathComponent("\(part.name).zip")
        do { try data.write(to: file) } catch { throw TestLinkSetupError(sentence: "Could not write \(file.path): \(error.localizedDescription)") }
        zips.append(TestLinkCodeZip(name: part.name, key: "\(part.name)/\(testLinkSHA256Hex(data)).zip", file: file))
    }
    return zips
}

func testLinkSHA256Hex(_ data: Data) -> String { judgeSHA256Hex(bytes: [UInt8](data)) }

/// A zip of every regular file under `folder`, sorted by path, with a fixed date and no extra fields.
/// Compiled Python caches are left out, since they differ from run to run.
func deterministicZip(folder: URL) throws -> Data {
    let manager = FileManager.default
    let base = folder.resolvingSymlinksInPath().path
    guard let walker = manager.enumerator(at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey], options: []) else {
        throw TestLinkSetupError(sentence: "Could not read \(folder.path).")
    }
    var entries: [(name: String, url: URL)] = []
    for case let url as URL in walker {
        let path = url.resolvingSymlinksInPath().path
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true, path.hasPrefix(base + "/") else { continue }
        let name = String(path.dropFirst(base.count + 1))
        if name.contains("__pycache__/") || name.hasSuffix(".pyc") { continue }
        entries.append((name, url))
    }
    entries.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    var writer = ZipWriter()
    for entry in entries {
        let data: Data
        do { data = try Data(contentsOf: entry.url) } catch { throw TestLinkSetupError(sentence: "Could not read \(entry.url.path): \(error.localizedDescription)") }
        let mode = ((try? manager.attributesOfItem(atPath: entry.url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        writer.add(entry.name, data, executable: mode & 0o111 != 0)
    }
    return writer.finish()
}

struct ZipWriter {
    private var body = Data()
    private var central = Data()
    private var count = 0

    mutating func add(_ name: String, _ data: Data, executable: Bool) {
        let bytes = [UInt8](data)
        let crc = crc32(bytes)
        var method: UInt16 = 0
        var stored = data
        if let deflated = rawDeflate(data), deflated.count < data.count { method = 8; stored = deflated }
        let nameBytes = Data(name.utf8)
        let offset = UInt32(body.count)
        // DOS date 1980-01-01, time 00:00; bit 11 says the name is UTF-8.
        var local = Data()
        local.le32(0x0403_4b50); local.le16(20); local.le16(0x0800); local.le16(method); local.le16(0); local.le16(0x21)
        local.le32(crc); local.le32(UInt32(stored.count)); local.le32(UInt32(bytes.count)); local.le16(UInt16(nameBytes.count)); local.le16(0)
        body.append(local); body.append(nameBytes); body.append(stored)
        var entry = Data()
        entry.le32(0x0201_4b50); entry.le16(0x031E); entry.le16(20); entry.le16(0x0800); entry.le16(method); entry.le16(0); entry.le16(0x21)
        entry.le32(crc); entry.le32(UInt32(stored.count)); entry.le32(UInt32(bytes.count)); entry.le16(UInt16(nameBytes.count))
        entry.le16(0); entry.le16(0); entry.le16(0); entry.le16(0)
        entry.le32(UInt32(executable ? 0o100755 : 0o100644) << 16); entry.le32(offset)
        central.append(entry); central.append(nameBytes)
        count += 1
    }

    func finish() -> Data {
        var out = body
        out.append(central)
        var end = Data()
        end.le32(0x0605_4b50); end.le16(0); end.le16(0); end.le16(UInt16(count)); end.le16(UInt16(count))
        end.le32(UInt32(central.count)); end.le32(UInt32(body.count)); end.le16(0)
        out.append(end)
        return out
    }
}

/// Raw DEFLATE where Foundation has it (Apple's zlib option writes no header); elsewhere files are stored.
private func rawDeflate(_ data: Data) -> Data? {
    #if canImport(Darwin)
    guard !data.isEmpty else { return nil }
    return try? (data as NSData).compressed(using: .zlib) as Data
    #else
    return nil
    #endif
}

private let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
    var c = UInt32(n)
    for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    return c
}

func crc32(_ bytes: [UInt8]) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in bytes { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
}

private extension Data {
    mutating func le16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func le32(_ v: UInt32) { for i in 0..<4 { append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) } }
}
