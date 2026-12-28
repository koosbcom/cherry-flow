import Foundation

// CF-631: deploy, extend, redeploy, delete, status and cost of one test link in the sandbox account, through the aws
// CLI with the profile from environment.json. The app and `cherry-flow env deploy|extend|redeploy|delete|status` both
// call TestLinkCloud. The account keeps the expiry (an EventBridge schedule per link that invokes the reaper), so a
// link is removed with the Mac off. E-mail addresses never reach a command argument, a log line or the link: only
// their hashes go to the access table, through a file.
//
// The contract with the account (CF-625, CF-629, CF-627): the list cherry-preview-sandboxes, artifacts at
// s3://<bucket>/<id>/<owner>-<repo>.zip, the CodeBuild project cherry-preview-builder (ENV_ID, PINS), the reaper
// cherry-preview-reaper and the schedule group cherry-preview.

/// A step that failed, as one sentence for the person who asked.
public struct TestLinkError: Error, Equatable, Sendable {
    public var sentence: String
    public init(_ sentence: String) { self.sentence = sentence }
}

/// Where the shared stacks put things, read from environment.json (written by `cherry-flow env setup`).
public struct TestLinkEnvironment: Equatable, Sendable {
    public var profile: String
    public var region: String
    public var domain: String
    public var artifactsBucket: String
    public var sandboxesTable: String
    public var accessTable: String
    public var accessKvsArn: String
    /// The reaper's ARN: the schedule's target, and the function the app invokes.
    public var reaper: String
    public var schedulerRoleArn: String
    public var builderProject: String
    public var scheduleGroup: String

    public init(profile: String, region: String = testLinkRegion, domain: String, artifactsBucket: String,
                sandboxesTable: String = "cherry-preview-sandboxes", accessTable: String, accessKvsArn: String, reaper: String,
                schedulerRoleArn: String, builderProject: String = "cherry-preview-builder", scheduleGroup: String = "cherry-preview") {
        self.profile = profile; self.region = region; self.domain = domain; self.artifactsBucket = artifactsBucket
        self.sandboxesTable = sandboxesTable; self.accessTable = accessTable; self.accessKvsArn = accessKvsArn; self.reaper = reaper
        self.schedulerRoleArn = schedulerRoleArn; self.builderProject = builderProject; self.scheduleGroup = scheduleGroup
    }

    /// `support` is ~/Library/Application Support/Cherry Flow.
    public static func read(support: URL) throws -> TestLinkEnvironment {
        let file = testLinkEnvironmentFile(support: support)
        guard let saved = readTestLinkEnvironment(file) else {
            throw TestLinkError("There is no test-link environment at \(file.path). Run `cherry-flow env setup --profile <aws profile> --domain <preview subdomain>` first.")
        }
        let stacks = saved["stacks"] as? [String: Any]
        let edge = (stacks?["edge"] as? [String: Any])?["outputs"] as? [String: Any] ?? [:]
        let ops = (stacks?["ops"] as? [String: Any])?["outputs"] as? [String: Any] ?? [:]
        func text(_ object: [String: Any], _ key: String) -> String? {
            (object[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        let needed: [(String, String?)] = [
            ("profile", text(saved, "profile")), ("domain", text(saved, "domain")),
            ("AccessTableName", text(edge, "AccessTableName")), ("AccessKvsArn", text(edge, "AccessKvsArn")),
            ("ArtifactsBucket", text(ops, "ArtifactsBucket")), ("ReaperArn", text(ops, "ReaperArn")),
            ("SchedulerRoleArn", text(ops, "SchedulerRoleArn")),
        ]
        let missing = needed.filter { $0.1 == nil }.map(\.0)
        guard missing.isEmpty else {
            throw TestLinkError("\(file.path) lacks \(missing.joined(separator: ", ")). Run `cherry-flow env setup` again so it records the stacks' outputs.")
        }
        return TestLinkEnvironment(
            profile: text(saved, "profile") ?? "", region: text(saved, "region") ?? testLinkRegion, domain: text(saved, "domain") ?? "",
            artifactsBucket: text(ops, "ArtifactsBucket") ?? "", sandboxesTable: text(ops, "SandboxesTable") ?? "cherry-preview-sandboxes",
            accessTable: text(edge, "AccessTableName") ?? "", accessKvsArn: text(edge, "AccessKvsArn") ?? "",
            reaper: text(ops, "ReaperArn") ?? "", schedulerRoleArn: text(ops, "SchedulerRoleArn") ?? "",
            builderProject: text(ops, "BuilderProject") ?? "cherry-preview-builder")
    }
}

/// What the sandbox list says about one link, read from its item.
public struct TestLinkStatus: Equatable, Sendable {
    public var id: String
    public var url: String
    public var state: TestLinkState
    public var readyAt: Date?
    /// The build's failure, or the reaper's reason when deleting failed.
    public var failure: String?
    public var mode: TestLinkMode?
    public var project: String?
    public var deliverable: String?
    public var pins: [String]
    public var createdAt: Date?
    public var expiresAt: Date?
    public var maxExpiresAt: Date?
    /// For `Deliverable.updateTestLink(from:now:)`.
    public var sandboxStatus: SandboxStatus { SandboxStatus(id: id, state: state, readyAt: readyAt, failure: failure) }
}

public struct TestLinkCloud: Sendable {
    public var runner: CommandRunner
    public var environment: TestLinkEnvironment
    /// Where each call makes, and then removes, its working folder (clones, zips, request files).
    public var scratch: URL
    public var makeID: @Sendable () -> String

    public init(runner: CommandRunner, environment: TestLinkEnvironment, scratch: URL = FileManager.default.temporaryDirectory,
                makeID: @escaping @Sendable () -> String = newTestLinkID) {
        self.runner = runner; self.environment = environment; self.scratch = scratch; self.makeID = makeID
    }

    // MARK: deploy

    /// Publishes the pinned commits under a new id and returns the building link. The expiry schedule is in the
    /// account before the build starts. A failure after the first upload hands the id to the reaper.
    public func deploy(pins: [String], project: String, deliverable: String, expiry: TestLinkExpiry = .default,
                       mode: TestLinkMode, emails: [String], now: Date) throws -> TestLink {
        let now = wholeSecond(now)
        let expiresAt = now.addingTimeInterval(min(expiry.seconds, TestLink.maxLifetime))
        return try deploy(pins: pins, project: project, deliverable: deliverable, expiresAt: expiresAt, mode: mode, emails: emails, now: now)
    }

    func deploy(pins: [String], project: String, deliverable: String, expiresAt: Date, mode: TestLinkMode,
                emails: [String], now: Date, resolved: [Pin]? = nil) throws -> TestLink {
        let request = try DeployRequest(pins: pins, project: project, deliverable: deliverable, mode: mode, emails: emails)
        let full = try resolved ?? resolvePins(request.pins)
        let id = makeID()
        guard validTestLinkID(id) else { throw TestLinkError("The new test link id is not valid.") }
        var link = TestLink(id: id, url: testLinkURL(id: id, domain: environment.domain), mode: mode,
                            emailCount: request.hashes.count, pins: pins, createdAt: now)
        link.expiresAt = min(wholeSecond(expiresAt), link.maxExpiresAt)
        return try withWork { aws, work in
            let zips = try archive(full, work: work)
            do {
                for zip in zips {
                    _ = try must(aws, ["s3api", "put-object", "--bucket", environment.artifactsBucket, "--key", "\(id)/\(zip.name).zip",
                                       "--body", zip.file.path], "upload \(zip.name).zip to the artifacts bucket")
                }
                let priority = try nextRulePriority(aws)
                try putSandboxItem(aws, link: link, request: request, priority: priority)
                if mode == .emails { try putEmailHashes(aws, id: id, hashes: request.hashes, work: work) }
                try writeSchedule(aws, id: id, at: link.expiresAt, create: true)
                let variables: [[String: String]] = [
                    ["name": "ENV_ID", "value": id, "type": "PLAINTEXT"],
                    ["name": "PINS", "value": full.map { "\($0.repo)@\($0.sha)" }.joined(separator: " "), "type": "PLAINTEXT"],
                ]
                _ = try must(aws, ["codebuild", "start-build", "--project-name", environment.builderProject,
                                   "--environment-variables-override", jsonText(variables)], "start the build")
            } catch let error as TestLinkError {
                let handed = invokeReaper(aws, id: id, work: work).status == 0
                throw TestLinkError(error.sentence + (handed
                    ? " The reaper was asked to remove what was already made for \(id)."
                    : " The reaper could not be asked to clean up \(id) either; the account's sweep removes it at its expiry."))
            }
            return link
        }
    }

    /// The stage keeps pins as written (7 to 40 hex digits, any case); git can fetch only a full sha, so each short
    /// or upper-case one is resolved on GitHub first, before any link is touched.
    func resolvePins(_ pins: [Pin]) throws -> [Pin] {
        try pins.map { pin in
            if pin.sha.wholeMatch(of: #/[0-9a-f]{40}/#) != nil { return pin }
            let result = runner.run(["gh", "api", "repos/\(pin.repo)/commits/\(pin.sha.lowercased())", "--jq", ".sha"], in: scratch)
            let sha = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.status == 0, sha.wholeMatch(of: #/[0-9a-f]{40}/#) != nil, sha.hasPrefix(pin.sha.lowercased()) else {
                throw TestLinkError("Could not find the commit \(pin.sha) in \(pin.repo) on GitHub: \(gitMessage(result))")
            }
            var full = pin
            full.sha = sha
            return full
        }
    }

    /// Fetches each pin into its own temporary clone and zips the commit with `git archive`. Each clone is removed
    /// as soon as its zip exists; the whole working folder goes when the call ends, also on a failure.
    func archive(_ pins: [Pin], work: URL) throws -> [(name: String, file: URL)] {
        var zips: [(name: String, file: URL)] = []
        for (n, pin) in pins.enumerated() {
            let clone = work.appendingPathComponent("clone-\(n)", isDirectory: true)
            let zip = work.appendingPathComponent("\(pin.name).zip")
            defer { try? FileManager.default.removeItem(at: clone) }
            let steps: [([String], String)] = [
                (["git", "init", "-q", clone.path], "make a temporary clone for \(pin.repo)"),
                (["git", "-C", clone.path, "fetch", "--depth", "1", "--no-tags", "https://github.com/\(pin.repo).git", pin.sha],
                 "fetch \(pin.repo)@\(pin.sha.prefix(7)) from GitHub"),
                (["git", "-C", clone.path, "archive", "--format=zip", "--output", zip.path, pin.sha], "zip \(pin.repo)@\(pin.sha.prefix(7))"),
            ]
            for (words, what) in steps {
                let result = runner.run(words, in: work)
                guard result.status == 0 else { throw TestLinkError("Could not \(what): \(gitMessage(result))") }
            }
            guard FileManager.default.fileExists(atPath: zip.path) else { throw TestLinkError("git archive made no zip for \(pin.repo).") }
            zips.append((pin.name, zip))
        }
        return zips
    }

    func nextRulePriority(_ aws: TestLinkAWS) throws -> Int {
        let object = try must(aws, ["dynamodb", "update-item", "--table-name", environment.sandboxesTable,
                                    "--key", jsonText(["id": ["S": "counter#rulePriority"]]),
                                    "--update-expression", "ADD #p :one", "--expression-attribute-names", jsonText(["#p": "rulePriority"]),
                                    "--expression-attribute-values", jsonText([":one": ["N": "1"]]), "--return-values", "UPDATED_NEW"],
                              "take an ALB rule priority from the counter")
        let raw = ((object["Attributes"] as? [String: Any])?["rulePriority"] as? [String: Any])?["N"] as? String
        guard let priority = raw.flatMap({ Int($0) }), (1...4999).contains(priority) else {
            throw TestLinkError("No ALB rule priority is left (the counter is at \(raw ?? "an unreadable value")).")
        }
        return priority
    }

    func putSandboxItem(_ aws: TestLinkAWS, link: TestLink, request: DeployRequest, priority: Int) throws {
        let item: [String: Any] = [
            "id": ["S": link.id], "status": ["S": "building"], "mode": ["S": link.mode.rawValue],
            "project": ["S": request.project], "deliverable": ["S": request.deliverable],
            "pins": ["L": link.pins.map { ["S": $0] }], "emailCount": ["N": String(link.emailCount)],
            "createdAt": ["N": epochText(link.createdAt)], "expiresAt": ["N": epochText(link.expiresAt)],
            "maxExpiresAt": ["N": epochText(link.maxExpiresAt)], "previewDomain": ["S": environment.domain],
            "rulePriority": ["N": String(priority)],
        ]
        _ = try must(aws, ["dynamodb", "put-item", "--table-name", environment.sandboxesTable, "--item", jsonText(item),
                           "--condition-expression", "attribute_not_exists(id)"], "add \(link.id) to the sandbox list")
    }

    /// SET emailHashes only: the builder sets mode and exp, the gate its own fields, and neither is overwritten.
    /// The hashes go through a file, so they never show in a process list either.
    func putEmailHashes(_ aws: TestLinkAWS, id: String, hashes: [String], work: URL) throws {
        let values = work.appendingPathComponent("access-values.json")
        do { try Data(jsonText([":h": ["SS": hashes]]).utf8).write(to: values) } catch {
            throw TestLinkError("Could not write the access request: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: values) }
        _ = try must(aws, ["dynamodb", "update-item", "--table-name", environment.accessTable, "--key", jsonText(["id": ["S": id]]),
                           "--update-expression", "SET emailHashes = :h", "--expression-attribute-values", "file://" + values.path],
                     "write the e-mail list's hashes to the access table")
    }

    /// The one-time schedule cherry-preview-<id> that invokes the reaper at the expiry, in UTC. Its event names the
    /// expiry it was set for, so the reaper skips a run of an old configuration after an extend (a delete asked for
    /// by hand sends only the id and goes at once).
    /// Scheduler has no conditional write, so on an extend `hold` runs right before the write, after the read.
    func writeSchedule(_ aws: TestLinkAWS, id: String, at date: Date, create: Bool, hold: () throws -> Void = {}) throws {
        let input: [String: Any] = ["id": id, "expiresAt": Int(date.timeIntervalSince1970)]
        let target: [String: Any] = ["Arn": environment.reaper, "RoleArn": environment.schedulerRoleArn, "Input": jsonText(input)]
        func words(_ verb: String) -> [String] {
            ["scheduler", verb, "--name", "cherry-preview-\(id)", "--group-name", environment.scheduleGroup,
             "--schedule-expression", "at(\(scheduleTime(date)))", "--schedule-expression-timezone", "UTC",
             "--flexible-time-window", "Mode=OFF", "--target", jsonText(target)]
        }
        if !create {
            let read = aws.json(["scheduler", "get-schedule", "--name", "cherry-preview-\(id)", "--group-name", environment.scheduleGroup])
            if let expression = read.object?["ScheduleExpression"] as? String,
               let match = expression.wholeMatch(of: #/at\((.+)\)/#), let scheduled = scheduleDate(String(match.1)), scheduled > date {
                throw laterExpiry(id, "The expiry schedule", scheduled)
            }
            if read.result.status != 0, !read.result.err.contains("ResourceNotFound") {
                throw TestLinkError("Could not read the expiry schedule of \(id): \(awsMessage(read.result))")
            }
            try hold()
            let result = aws.call(words("update-schedule"))
            if result.status == 0 { return }
            // Gone (it already fired, or was never made): make it again.
            guard result.err.contains("ResourceNotFound") else {
                throw TestLinkError("Could not move the expiry schedule of \(id): \(awsMessage(result))")
            }
            try hold()
        }
        _ = try must(aws, words("create-schedule"), "create the expiry schedule of \(id)")
    }

    // MARK: extend

    /// How long one extend holds the link before another may take it over.
    static let extendLeaseSeconds: TimeInterval = 600

    /// Moves the expiry by `by` past the later of the current expiry and now, never past maxExpiresAt, in five places:
    /// the stack's cherry-preview-expires tag, the schedule, exp in the access table and the KeyValueStore, and last
    /// expiresAt on the item. Only a ready link the reaper has not claimed is extended, and only after all five accept
    /// the write does it return.
    ///
    /// The writes are serialized per link by a lease on the item (extendTo, extendFrom, extendRequest, extendHolder,
    /// extendLeaseUntil), taken before any outside write and held again, under a condition, right before each one: a
    /// run that lost the lease (to another extend after it lapsed, or to the reaper's claim) stops there and writes
    /// nothing more. The date is fixed when the lease is first taken: whoever takes a lapsed lease over keeps
    /// extendRequest, puts its own token in extendHolder and finishes that same date; both ids end in the extendDone set.
    /// Scheduler and CloudFormation have no conditional write, so a write that still lands late is made harmless by
    /// the reaper: a stale schedule is skipped, and the item's expiresAt alone decides the sweep, not the stack tag. A failed
    /// run gives the lease back, so a plain rerun finishes at once. No outside place is ever moved back to an earlier
    /// date. A scheduled or sweep delete is refused while a lease is live (reaper), and the lease is refused once the
    /// reaper has claimed the item, so the two never both go ahead. When the last write's answer is lost, the caller
    /// passes the `request` named in the error: if it already finished, its date comes back with nothing written again.
    /// Someone who signed in by e-mail may have to sign in again: the cookie is signed with exp.
    public func extend(id: String, by: TestLinkExpiry, now: Date, request: String? = nil) throws -> Date {
        try checkID(id)
        let now = wholeSecond(now)
        let started = Date()
        let clock = { wholeSecond(now.addingTimeInterval(max(0, Date().timeIntervalSince(started)))) }
        return try withWork { aws, work in
            guard let raw = try readItem(aws, id: id) else { throw notFound(id) }
            let item = SandboxItem(raw: raw)
            // A request already done (its last answer was lost, or another run finished it): its date, nothing written.
            if let request, item.texts("extendDone").contains(request), let done = item.date("expiresAt") { return done }
            let state = try item.state(id: id)
            guard state == .ready else {
                throw TestLinkError(state.isGoing ? "The test link \(id) is \(stateWords(state)), so it cannot be extended."
                    : "The test link \(id) is \(stateWords(state)), not ready. Extend it once it is ready.")
            }
            guard raw["deleteRun"] == nil else { throw TestLinkError("The test link \(id) is being deleted, so it cannot be extended.") }
            guard let expires = item.date("expiresAt"), let old = raw["expiresAt"] else {
                throw TestLinkError("The test link \(id) has no readable expiry in the sandbox list.")
            }
            let me = request ?? UUID().uuidString.lowercased()
            let to: Date
            let origin: String
            if let pending = item.date("extendTo") {
                if let owner = item.text("extendHolder") ?? item.text("extendRequest"), owner != me,
                   let until = item.date("extendLeaseUntil"), until >= now {
                    throw TestLinkError("Another extend of \(id) is in progress (it holds the link until \(isoTime(until))). Nothing was written; try again after that.")
                }
                to = pending
                origin = item.text("extendRequest") ?? me
                try holdExtendLease(aws, id: id, to: to, request: me, now: clock())
            } else {
                let cap = item.date("maxExpiresAt") ?? item.date("createdAt").map { $0.addingTimeInterval(TestLink.maxLifetime) } ?? expires
                to = wholeSecond(min(max(expires, now).addingTimeInterval(by.seconds), cap))
                guard to > expires else { throw TestLinkError("The test link \(id) already expires at its 7-day limit, \(isoTime(cap)).") }
                origin = me
                try takeExtendLease(aws, id: id, old: old, to: to, request: me, now: clock())
            }
            do {
                try writeExpiryTag(aws, id: id, to: to) { try holdExtendLease(aws, id: id, to: to, request: me, now: clock()) }
                try writeSchedule(aws, id: id, at: to, create: false) { try holdExtendLease(aws, id: id, to: to, request: me, now: clock()) }
                try holdExtendLease(aws, id: id, to: to, request: me, now: clock())
                try writeAccessExp(aws, id: id, to: to)
                try writeKVSExp(aws, id: id, to: to, work: work) { try holdExtendLease(aws, id: id, to: to, request: me, now: clock()) }
                try finishExtend(aws, id: id, old: old, to: to, request: me, origin: origin)
            } catch let error as TestLinkError {
                releaseExtendLease(aws, id: id, request: me)
                throw TestLinkError(error.sentence + " The new expiry is not in place yet; run `cherry-flow env extend --id \(id) --request \(me)` to finish it.")
            }
            return to
        }
    }

    /// Fixes the new date on the item before any outside write: only on a ready item the reaper has not claimed, at the
    /// expiry just read, with no lease on it.
    func takeExtendLease(_ aws: TestLinkAWS, id: String, old: Any, to: Date, request: String, now: Date) throws {
        let result = aws.call(["dynamodb", "update-item", "--table-name", environment.sandboxesTable, "--key", jsonText(["id": ["S": id]]),
                               "--update-expression", "SET extendTo = :to, extendFrom = :old, extendRequest = :req, extendHolder = :req, extendLeaseUntil = :until, extendTokens = :tokens, extendSeq = :one",
                               "--condition-expression",
                               "expiresAt = :old AND #status = :ready AND attribute_not_exists(deleteRun) AND attribute_not_exists(extendTo)",
                               "--expression-attribute-names", jsonText(["#status": "status"]),
                               "--expression-attribute-values", jsonText([":to": ["N": epochText(to)], ":old": old, ":req": ["S": request],
                                                                          ":ready": ["S": "ready"], ":tokens": ["SS": [request]], ":one": ["N": "1"],
                                                                          ":until": ["N": epochText(now.addingTimeInterval(Self.extendLeaseSeconds))]])])
        guard result.status == 0 else {
            if result.err.contains("ConditionalCheckFailed") {
                throw TestLinkError("The test link \(id) changed while it was being extended (another extend or a delete began). Nothing was written; run extend again.")
            }
            throw TestLinkError("Could not start extending \(id) in the sandbox list: \(awsMessage(result)) Nothing was written.")
        }
    }

    /// Holds the lease for the next write: this run's own, or one that lapsed (then taken over: extendHolder changes,
    /// extendRequest stays), always for the date already on it, on a ready item the reaper has not claimed. Losing it stops the run before that write.
    func holdExtendLease(_ aws: TestLinkAWS, id: String, to: Date, request: String, now: Date) throws {
        let result = aws.call(["dynamodb", "update-item", "--table-name", environment.sandboxesTable, "--key", jsonText(["id": ["S": id]]),
                               "--update-expression", "SET extendHolder = :me, extendLeaseUntil = :until ADD extendTokens :tokens, extendSeq :one",
                               "--condition-expression",
                               "extendTo = :to AND #status = :ready AND attribute_not_exists(deleteRun) AND (extendHolder = :me OR extendLeaseUntil < :now)",
                               "--expression-attribute-names", jsonText(["#status": "status"]),
                               "--expression-attribute-values", jsonText([":to": ["N": epochText(to)], ":me": ["S": request], ":ready": ["S": "ready"],
                                                                          ":now": ["N": epochText(now)], ":tokens": ["SS": [request]], ":one": ["N": "1"],
                                                                          ":until": ["N": epochText(now.addingTimeInterval(Self.extendLeaseSeconds))]])])
        guard result.status == 0 else {
            if result.err.contains("ConditionalCheckFailed") {
                throw TestLinkError("This extend of \(id) no longer holds the link (another extend took it over, or a delete began), so it wrote nothing more.")
            }
            throw TestLinkError("Could not hold the link \(id) for the next write: \(awsMessage(result))")
        }
    }

    /// Gives a failed run's lease back (the date stays on the item), only while it is still this run's.
    func releaseExtendLease(_ aws: TestLinkAWS, id: String, request: String) {
        _ = aws.call(["dynamodb", "update-item", "--table-name", environment.sandboxesTable, "--key", jsonText(["id": ["S": id]]),
                      "--update-expression", "SET extendLeaseUntil = :zero", "--condition-expression", "extendHolder = :me",
                      "--expression-attribute-values", jsonText([":zero": ["N": "0"], ":me": ["S": request]])])
    }

    /// expiresAt last, only while this run holds the lease; the lease goes, and both the request that fixed the date
    /// and this run's token join the extendDone set.
    func finishExtend(_ aws: TestLinkAWS, id: String, old: Any, to: Date, request: String, origin: String) throws {
        // Every token that ever held this lease (extendTokens) joins extendDone, so any of them asked again gets the date
        // back with nothing written. Every take or hold bumps extendSeq, and the write requires the extendSeq read with
        // the tokens: a takeover in between (even one that ends with this token holding again) makes it fail, and the
        // tokens are read again.
        var lastFailure = ""
        for _ in 0..<5 {
            guard let raw = try readItem(aws, id: id) else { throw notFound(id) }
            let item = SandboxItem(raw: raw)
            if item.texts("extendDone").contains(request), item.date("expiresAt") == to { return }
            guard item.text("extendHolder") == request, item.date("extendTo") == to, let seq = raw["extendSeq"] else {
                throw TestLinkError("This extend of \(id) no longer holds the link (another extend took it over, or a delete began), so it wrote nothing more.")
            }
            let tokens = item.texts("extendTokens")
            let result = aws.call(["dynamodb", "update-item", "--table-name", environment.sandboxesTable, "--key", jsonText(["id": ["S": id]]),
                                   "--update-expression",
                                   "SET expiresAt = :to REMOVE extendTo, extendFrom, extendRequest, extendHolder, extendLeaseUntil, extendTokens, extendSeq ADD extendDone :done",
                                   "--condition-expression",
                                   "extendHolder = :me AND extendSeq = :seq AND expiresAt = :old AND #status = :ready AND attribute_not_exists(deleteRun)",
                                   "--expression-attribute-names", jsonText(["#status": "status"]),
                                   "--expression-attribute-values", jsonText([":to": ["N": epochText(to)], ":old": old, ":me": ["S": request], ":seq": seq,
                                                                              ":done": ["SS": Set(tokens + [origin, request]).sorted()],
                                                                              ":ready": ["S": "ready"]])])
            if result.status == 0 { return }
            lastFailure = awsMessage(result)
            // A lost answer, or the condition: the next read tells which (done, changed tokens, or lost lease).
            guard result.err.contains("ConditionalCheckFailed") || result.status == 255 else { break }
        }
        throw TestLinkError("Could not write the new expiry of \(id) to the sandbox list: \(lastFailure)")
    }

    /// The cherry-preview-expires tag on the stack, by a tag-only update that keeps the template and every parameter.
    /// The sweep deletes a stack whose tag is past, so it is written before expiresAt.
    func writeExpiryTag(_ aws: TestLinkAWS, id: String, to: Date, hold: () throws -> Void) throws {
        let stack = "cherry-preview-\(id)"
        let read = aws.json(["cloudformation", "describe-stacks", "--stack-name", stack])
        guard let described = (read.object?["Stacks"] as? [[String: Any]])?.first else {
            if read.result.err.contains("does not exist") || read.result.status == 0 {
                throw TestLinkError("The test link \(id) is still building: its stack does not exist yet. Extend it once it is ready.")
            }
            throw TestLinkError("Could not read the stack \(stack): \(awsMessage(read.result))")
        }
        let status = described["StackStatus"] as? String ?? ""
        guard !status.hasSuffix("_IN_PROGRESS") else {
            throw TestLinkError("The stack \(stack) is busy (\(status)). Try extending again in a few minutes.")
        }
        let current = (described["Tags"] as? [[String: Any]] ?? []).first { $0["Key"] as? String == "cherry-preview-expires" }?["Value"] as? String
        if let current, let date = SandboxItem(raw: ["t": ["S": current]]).date("t") {
            if date > to { throw laterExpiry(id, "The stack's expiry tag", date) }
            if date == to { return }
        }
        var tags = (described["Tags"] as? [[String: Any]] ?? []).compactMap { tag -> [String: String]? in
            guard let key = tag["Key"] as? String, let value = tag["Value"] as? String, key != "cherry-preview-expires" else { return nil }
            return ["Key": key, "Value": value]
        }
        if !tags.contains(where: { $0["Key"] == testLinkCostTag }) { tags.append(["Key": testLinkCostTag, "Value": id]) }
        tags.append(["Key": "cherry-preview-expires", "Value": isoTime(to)])
        let parameters = (described["Parameters"] as? [[String: Any]] ?? []).compactMap { $0["ParameterKey"] as? String }
            .map { ["ParameterKey": $0, "UsePreviousValue": true] as [String: Any] }
        var words = ["cloudformation", "update-stack", "--stack-name", stack, "--use-previous-template",
                     "--parameters", jsonText(parameters), "--tags", jsonText(tags)]
        let capabilities = described["Capabilities"] as? [String] ?? []
        if !capabilities.isEmpty { words += ["--capabilities"] + capabilities }
        try hold()
        let update = aws.call(words)
        if update.status != 0 {
            // The tag is already this date: an earlier run got this far.
            if update.err.contains("No updates are to be performed") { return }
            throw TestLinkError("Could not update the expiry tag on \(stack): \(awsMessage(update))")
        }
        let wait = aws.call(["cloudformation", "wait", "stack-update-complete", "--stack-name", stack])
        guard wait.status == 0 else { throw TestLinkError("The stack \(stack) did not finish updating its expiry tag: \(awsMessage(wait))") }
    }

    /// exp only (never mode, emailHashes or the gate's fields), and only on an entry that exists: before the build
    /// writes it there is none, and the builder takes exp from the item.
    func writeAccessExp(_ aws: TestLinkAWS, id: String, to: Date) throws {
        let result = aws.call(["dynamodb", "update-item", "--table-name", environment.accessTable, "--key", jsonText(["id": ["S": id]]),
                               "--update-expression", "SET #exp = :exp",
                               "--condition-expression", "attribute_exists(id) AND (attribute_not_exists(#exp) OR #exp <= :exp)",
                               "--expression-attribute-names", jsonText(["#exp": "exp"]),
                               "--expression-attribute-values", jsonText([":exp": ["N": epochText(to)]])])
        guard result.status == 0 else {
            if result.err.contains("ConditionalCheckFailed") {
                // Missing, or already later: read which, so the sentence says.
                let entry = try must(aws, ["dynamodb", "get-item", "--table-name", environment.accessTable, "--key", jsonText(["id": ["S": id]]),
                                           "--consistent-read", "--projection-expression", "#exp", "--expression-attribute-names", jsonText(["#exp": "exp"])],
                                     "read the access entry of \(id)")["Item"] as? [String: Any]
                if let entry, let later = SandboxItem(raw: entry).date("exp"), later > to { throw laterExpiry(id, "The access table", later) }
                throw TestLinkError("The access table has no entry for \(id), so its expiry could not be moved.")
            }
            throw TestLinkError("Could not write the new expiry of \(id) to the access table: \(awsMessage(result))")
        }
    }

    /// exp in the KeyValueStore entry, keeping its other fields. The store's ETag is shared by every link, so a put
    /// that lost to another write reads again. A missing entry, or one that is not a JSON object, is an error: it is
    /// never replaced by a guess. The value goes through a file readable only by this user, so nothing in it (a
    /// build's probe token, say) shows in a process list or a log.
    func writeKVSExp(_ aws: TestLinkAWS, id: String, to: Date, work: URL, hold: () throws -> Void) throws {
        let arn = environment.accessKvsArn
        let file = work.appendingPathComponent("kvs-value-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        for _ in 0..<5 {
            let store = aws.json(["cloudfront-keyvaluestore", "describe-key-value-store", "--kvs-arn", arn])
            guard let etag = store.object?["ETag"] as? String else {
                throw TestLinkError("Could not read the access KeyValueStore: \(awsMessage(store.result))")
            }
            let key = aws.json(["cloudfront-keyvaluestore", "get-key", "--kvs-arn", arn, "--key", id])
            guard let text = key.object?["Value"] as? String else {
                if key.result.err.contains("ResourceNotFound") {
                    throw TestLinkError("The access KeyValueStore has no entry for \(id), so its expiry could not be moved.")
                }
                throw TestLinkError("Could not read the access entry of \(id): \(awsMessage(key.result))")
            }
            guard var entry = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                throw TestLinkError("The access KeyValueStore entry of \(id) is not a JSON object, so it was left as it is.")
            }
            // exp only as an exact whole number, read from the JSON text as written (never through a Double, which rounds);
            // a fraction, any other type, a duplicate or a value outside Int is refused and the entry left as it is.
            guard let current = exactJSONInteger(topLevelJSONValue(text, key: "exp")) else {
                throw TestLinkError("The access KeyValueStore entry of \(id) has no whole-number exp, so it was left as it is.")
            }
            if current > Int(to.timeIntervalSince1970) {
                throw laterExpiry(id, "The access KeyValueStore", Date(timeIntervalSince1970: TimeInterval(current)))
            }
            entry["exp"] = Int(to.timeIntervalSince1970)
            guard FileManager.default.createFile(atPath: file.path, contents: Data(jsonText(entry).utf8), attributes: [.posixPermissions: 0o600]) else {
                throw TestLinkError("Could not write the access entry of \(id) to a temporary file.")
            }
            try hold()
            let put = aws.call(["cloudfront-keyvaluestore", "put-key", "--kvs-arn", arn, "--key", id, "--value", "file://" + file.path, "--if-match", etag])
            try? FileManager.default.removeItem(at: file)
            if put.status == 0 { return }
            guard put.err.contains("Conflict") || put.err.contains("PreconditionFailed") else {
                throw TestLinkError("Could not write the new expiry of \(id) to the access KeyValueStore: \(awsMessage(put))")
            }
        }
        throw TestLinkError("The access KeyValueStore kept changing while the expiry of \(id) was written.")
    }

    // MARK: redeploy and delete

    /// Deletes the link and deploys the current pins under a new id, with the old link's project, deliverable, mode and
    /// expiry (the same moment, so the time it had left). An expired link is refused: the account removes it, and a new
    /// deploy starts a new window. The e-mails are passed again, never read back. Every input is checked and every pin
    /// resolved before the old link is touched, and the reaper must have been invoked for it (also when it was left in
    /// deleting by a run whose invoke failed) before the new id is published.
    public func redeploy(id: String, pins: [String], emails: [String], now: Date) throws -> TestLink {
        let now = wholeSecond(now)
        let old = try status(id: id)
        guard let mode = old.mode, let project = old.project, let deliverable = old.deliverable else {
            throw TestLinkError("The test link \(id) lacks its mode, project or deliverable in the sandbox list, so it cannot be redeployed. Deploy a new one.")
        }
        guard let expiresAt = old.expiresAt, expiresAt > now else {
            let when = old.expiresAt.map { " at \(isoTime($0))" } ?? ""
            throw TestLinkError("The test link \(id) expired\(when), so there is no time left to keep; the account removes it. Deploy a new link with `cherry-flow env deploy`.")
        }
        let request = try DeployRequest(pins: pins, project: project, deliverable: deliverable, mode: mode, emails: emails)
        let resolved = try resolvePins(request.pins)
        if old.state != .deleted { _ = try delete(id: id, now: now) }
        return try deploy(pins: pins, project: project, deliverable: deliverable, expiresAt: expiresAt, mode: mode, emails: emails,
                          now: now, resolved: resolved)
    }

    /// Marks the link deleting (the builder stops, and the sweep retries a delete left there) and invokes the reaper
    /// without waiting. Returns `.deleted` for a link already gone.
    public func delete(id: String, now: Date) throws -> TestLinkState {
        try checkID(id)
        return try withWork { aws, work in
            guard let raw = try readItem(aws, id: id) else { throw notFound(id) }
            if try SandboxItem(raw: raw).state(id: id) == .deleted { return .deleted }
            let mark = aws.call(["dynamodb", "update-item", "--table-name", environment.sandboxesTable, "--key", jsonText(["id": ["S": id]]),
                                 "--update-expression", "SET #status = :deleting, deletingAt = :now",
                                 "--condition-expression", "attribute_exists(id) AND #status <> :deleted",
                                 "--expression-attribute-names", jsonText(["#status": "status"]),
                                 "--expression-attribute-values", jsonText([":deleting": ["S": "deleting"], ":deleted": ["S": "deleted"],
                                                                            ":now": ["N": epochText(wholeSecond(now))]])])
            guard mark.status == 0 else {
                if mark.err.contains("ConditionalCheckFailed") { return .deleted }
                throw TestLinkError("Could not mark \(id) as deleting: \(awsMessage(mark))")
            }
            let invoke = invokeReaper(aws, id: id, work: work)
            guard invoke.status == 0 else {
                throw TestLinkError("\(id) is marked deleting, but the reaper could not be started: \(awsMessage(invoke)) The account's sweep retries it within about 20 minutes, or run delete again.")
            }
            return .deleting
        }
    }

    func invokeReaper(_ aws: TestLinkAWS, id: String, work: URL) -> CommandResult {
        aws.call(["lambda", "invoke", "--function-name", environment.reaper, "--invocation-type", "Event",
                  "--cli-binary-format", "raw-in-base64-out", "--payload", jsonText(["id": id]),
                  work.appendingPathComponent("reaper-reply.json").path])
    }

    // MARK: status and cost

    public func status(id: String) throws -> TestLinkStatus {
        try checkID(id)
        return try withWork { aws, _ in
            guard let raw = try readItem(aws, id: id) else { throw notFound(id) }
            let item = SandboxItem(raw: raw)
            let state = try item.state(id: id)
            let failure = state == .deleteFailed ? item.text("reason") ?? item.text("failure")
                : state == .failed ? item.text("failure") : nil
            return TestLinkStatus(id: id, url: testLinkURL(id: id, domain: environment.domain), state: state, readyAt: item.date("readyAt"),
                                  failure: failure, mode: item.text("mode").flatMap(TestLinkMode.init(rawValue:)),
                                  project: item.text("project"), deliverable: item.text("deliverable"), pins: item.texts("pins"),
                                  createdAt: item.date("createdAt"), expiresAt: item.date("expiresAt"), maxExpiresAt: item.date("maxExpiresAt"))
        }
    }

    /// What Cost Explorer has for the cherry-preview-id tag, from the day the link was made to today. Billing data
    /// arrives hours late: nothing yet is pending, any day still estimated makes the whole estimated.
    public func cost(id: String, now: Date) throws -> TestLinkCost {
        try checkID(id)
        return try withWork { aws, _ in
            guard let raw = try readItem(aws, id: id) else { throw notFound(id) }
            let start = dayText(SandboxItem(raw: raw).date("createdAt") ?? now)
            let end = dayText(max(SandboxItem(raw: raw).date("createdAt") ?? now, now).addingTimeInterval(24 * 3600))
            let filter: [String: Any] = ["Tags": ["Key": testLinkCostTag, "Values": [id], "MatchOptions": ["EQUALS"]]]
            let object = try must(aws, ["ce", "get-cost-and-usage", "--time-period", "Start=\(start),End=\(end)", "--granularity", "DAILY",
                                        "--metrics", "UnblendedCost", "--filter", jsonText(filter)], "read the cost of \(id) from Cost Explorer")
            let days = object["ResultsByTime"] as? [[String: Any]] ?? []
            var total = 0.0
            var estimated = false
            for day in days {
                let amount = ((day["Total"] as? [String: Any])?["UnblendedCost"] as? [String: Any])?["Amount"] as? String
                total += amount.flatMap(Double.init) ?? 0
                if day["Estimated"] as? Bool == true { estimated = true }
            }
            if days.isEmpty || total == 0 { return .pending }
            return estimated ? .estimated(total) : .final(total)
        }
    }

    // MARK: plumbing

    func withWork<T>(_ body: (TestLinkAWS, URL) throws -> T) throws -> T {
        let work = scratch.appendingPathComponent("cherry-test-link-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) } catch {
            throw TestLinkError("Could not make a temporary folder: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: work) }
        return try body(TestLinkAWS(runner: runner, profile: environment.profile, region: environment.region, work: work), work)
    }

    /// The call's JSON answer, or a sentence naming what could not be done and AWS's own words.
    func must(_ aws: TestLinkAWS, _ words: [String], _ what: String) throws -> [String: Any] {
        let result = aws.call(words)
        guard result.status == 0 else { throw TestLinkError("Could not \(what): \(awsMessage(result))") }
        let text = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    func readItem(_ aws: TestLinkAWS, id: String) throws -> [String: Any]? {
        let object = try must(aws, ["dynamodb", "get-item", "--table-name", environment.sandboxesTable, "--key", jsonText(["id": ["S": id]]),
                                    "--consistent-read"], "read \(id) from the sandbox list")
        return object["Item"] as? [String: Any]
    }

    func checkID(_ id: String) throws { guard validTestLinkID(id) else { throw notFound(id) } }
}

/// The raw text of `key`'s value in a top-level JSON object, as written; nil when absent, repeated or unreadable.
/// Strings (with their escapes) and nested values are skipped whole, so a key's name inside a string never matches.
func topLevelJSONValue(_ text: String, key: String) -> String? {
    let b = Array(text.utf8)
    var i = 0
    func skipSpace() { while i < b.count, [0x20, 0x09, 0x0A, 0x0D].contains(b[i]) { i += 1 } }
    /// Moves past one JSON string starting at `i` (a quote); returns its raw bytes, quotes included.
    func string() -> ArraySlice<UInt8>? {
        guard i < b.count, b[i] == 0x22 else { return nil }
        let start = i
        i += 1
        while i < b.count, b[i] != 0x22 { i += b[i] == 0x5C ? 2 : 1 }
        guard i < b.count else { return nil }
        i += 1
        return b[start..<i]
    }
    skipSpace()
    guard i < b.count, b[i] == 0x7B else { return nil }
    i += 1
    var found: String?
    while true {
        skipSpace()
        if i < b.count, b[i] == 0x7D { return found }
        guard let rawKey = string(), let name = (try? JSONSerialization.jsonObject(with: Data([0x5B] + rawKey + [0x5D]))) as? [String],
              name.count == 1 else { return nil }
        skipSpace()
        guard i < b.count, b[i] == 0x3A else { return nil }
        i += 1
        skipSpace()
        let start = i
        var depth = 0
        while i < b.count {
            let c = b[i]
            if c == 0x22 { guard string() != nil else { return nil }; continue }
            if c == 0x7B || c == 0x5B { depth += 1 } else if c == 0x7D || c == 0x5D {
                if depth == 0 { break }
                depth -= 1
            } else if c == 0x2C, depth == 0 { break }
            i += 1
        }
        guard i < b.count else { return nil }
        let raw = String(decoding: b[start..<i], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if name[0] == key {
            guard found == nil else { return nil }
            found = raw
        }
        if b[i] == 0x2C { i += 1 }
    }
}

/// The whole number a JSON number literal spells exactly (`1796904000`, `1796904000.0`, `1.796904e9`), or nil for a
/// fraction, anything that is not a number literal, or a value outside Int. Exact: digits are compared, never rounded.
func exactJSONInteger(_ literal: String?) -> Int? {
    guard let literal, let m = literal.wholeMatch(of: #/(-?)(0|[1-9][0-9]*)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?/#) else { return nil }
    var digits = Array(String(m.2) + String(m.3 ?? ""))
    guard let written = Int(m.4.map(String.init) ?? "0") ?? nil, abs(written) < 100_000 else { return nil }
    var exponent = written - (m.3?.count ?? 0)
    while digits.count > 1, digits.last == "0" { digits.removeLast(); exponent += 1 }
    while digits.count > 1, digits.first == "0" { digits.removeFirst() }
    if digits == ["0"] { return 0 }
    guard exponent >= 0, digits.count + exponent <= 19 else { return nil }
    return Int(String(m.1) + String(digits) + String(repeating: "0", count: exponent))
}

/// A run that lost the race to a later extend: nothing is moved back.
func laterExpiry(_ id: String, _ place: String, _ date: Date) -> TestLinkError {
    TestLinkError("\(place) of \(id) already holds a later expiry, \(isoTime(date)): another extend finished after this one started. Nothing was moved back.")
}

func notFound(_ id: String) -> TestLinkError { TestLinkError("There is no test link with the id \(id).") }

/// 26 lowercase base32 characters, as newTestLinkID makes them.
func validTestLinkID(_ id: String) -> Bool { id.wholeMatch(of: #/[a-z2-7]{26}/#) != nil }

struct Pin: Equatable {
    var owner: String
    var repoName: String
    var sha: String
    var repo: String { "\(owner)/\(repoName)" }
    /// `<owner>-<repo>`, the zip's name in the artifacts bucket.
    var name: String { "\(owner)-\(repoName)" }
}

/// The inputs of a deploy, checked before anything is fetched or written.
struct DeployRequest {
    var pins: [Pin]
    var project: String
    var deliverable: String
    var hashes: [String]

    init(pins: [String], project: String, deliverable: String, mode: TestLinkMode, emails: [String]) throws {
        guard !pins.isEmpty else { throw TestLinkError("No commit is pinned, so there is nothing to deploy.") }
        self.pins = try pins.map { text in
            guard let m = text.wholeMatch(of: #/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)@([0-9a-fA-F]{7,40})/#),
                  ![".", ".."].contains(String(m.1)), ![".", ".."].contains(String(m.2)) else {
                throw TestLinkError("\(text) is not a pinned commit (owner/repo@sha).")
            }
            return Pin(owner: String(m.1), repoName: String(m.2), sha: String(m.3))
        }
        guard Set(self.pins.map(\.name)).count == self.pins.count else { throw TestLinkError("A repository is pinned twice; pin one commit per repository.") }
        self.project = project.trimmingCharacters(in: .whitespacesAndNewlines)
        self.deliverable = deliverable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.project.isEmpty, !self.deliverable.isEmpty else { throw TestLinkError("A test link needs its project and deliverable.") }
        hashes = mode == .emails ? emailHashes(emails) : []
        if mode == .emails, hashes.isEmpty { throw TestLinkError("E-mails mode needs a list with at least one e-mail address.") }
        if mode == .link, !emails.isEmpty { throw TestLinkError("An e-mail list only goes with e-mails mode.") }
    }
}

/// One sandbox item, in DynamoDB's JSON.
struct SandboxItem {
    var raw: [String: Any]

    func text(_ key: String) -> String? { (raw[key] as? [String: Any])?["S"] as? String }
    func texts(_ key: String) -> [String] {
        let value = raw[key] as? [String: Any]
        if let list = value?["L"] as? [[String: Any]] { return list.compactMap { $0["S"] as? String } }
        return value?["SS"] as? [String] ?? []
    }
    /// Epoch seconds (N, or a number or ISO 8601 date in S), as the builder and reaper read them.
    func date(_ key: String) -> Date? {
        guard let value = raw[key] as? [String: Any] else { return nil }
        let text = (value["N"] as? String) ?? (value["S"] as? String)
        guard let text else { return nil }
        if let seconds = Double(text) { return Date(timeIntervalSince1970: seconds > 1e11 ? seconds / 1000 : seconds) }
        return ISO8601DateFormatter().date(from: text)
    }
    func state(id: String) throws -> TestLinkState {
        switch text("status") {
        case nil, "building": return .building
        case "ready": return .ready
        case "failed": return .failed
        case "deleting": return .deleting
        case "deleted": return .deleted
        case "delete-failed": return .deleteFailed
        case let other?: throw TestLinkError("The sandbox list has an unknown status for \(id): \(other).")
        }
    }
}

func stateWords(_ state: TestLinkState) -> String {
    switch state {
    case .building: "building"
    case .ready: "ready"
    case .failed: "failed"
    case .deleting: "being deleted"
    case .deleted: "deleted"
    case .deleteFailed: "being deleted (the last delete failed)"
    }
}

/// git's own last line, never the URL's credentials (there are none: auth comes from the credential helper).
func gitMessage(_ result: CommandResult) -> String {
    let lines = (result.err.isEmpty ? result.out : result.err).split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    return lines.last.map { $0.hasSuffix(".") ? $0 : $0 + "." } ?? "exit status \(result.status)."
}

func wholeSecond(_ date: Date) -> Date { Date(timeIntervalSince1970: floor(date.timeIntervalSince1970)) }
func epochText(_ date: Date) -> String { String(Int(date.timeIntervalSince1970)) }

private func utcFormatter(_ format: String) -> DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = format
    return f
}

/// `2026-12-10T12:00:00Z`, as the builder writes the cherry-preview-expires tag.
func isoTime(_ date: Date) -> String { utcFormatter("yyyy-MM-dd'T'HH:mm:ss'Z'").string(from: date) }
/// EventBridge Scheduler's at() time, read in the schedule's time zone (UTC).
func scheduleTime(_ date: Date) -> String { utcFormatter("yyyy-MM-dd'T'HH:mm:ss").string(from: date) }
func scheduleDate(_ text: String) -> Date? { utcFormatter("yyyy-MM-dd'T'HH:mm:ss").date(from: text) }
func dayText(_ date: Date) -> String { utcFormatter("yyyy-MM-dd").string(from: date) }

/// Compact JSON with sorted keys and plain slashes, for an aws argument or one output line.
func jsonText(_ object: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
    return String(data: data, encoding: .utf8) ?? "{}"
}

// MARK: - cherry-flow env deploy|extend|redeploy|delete|status

let testLinkUsage = """
Usage: cherry-flow env deploy --pins <owner/repo@sha,...> --project <name> --deliverable <name>
                              [--expiry 1h|24h|48h|7d] [--mode link|emails] [--emails-file <file>]
       cherry-flow env extend --id <id> [--by 1h|24h|48h|7d] [--request <token from a failed run>]
       cherry-flow env redeploy --id <id> --pins <owner/repo@sha,...> [--emails-file <file>]
       cherry-flow env delete --id <id>
       cherry-flow env status --id <id> [--cost]
Each prints one line of JSON. E-mails are read only from --emails-file (one per line), never from an argument.
The profile and the stacks' outputs come from environment.json, written by `cherry-flow env setup`.
"""

/// Runs the test-link subcommands. Exit codes: 0 done, 1 failed (one readable sentence), 2 wrong use.
public func runTestLinkCommand(_ args: [String], runner: CommandRunner, support: URL, now: Date = Date()) -> (code: Int32, output: String) {
    let commands: [String: Set<String>] = [
        "deploy": ["--pins", "--project", "--deliverable", "--expiry", "--mode", "--emails-file"],
        "extend": ["--id", "--by", "--request"], "redeploy": ["--id", "--pins", "--emails-file"], "delete": ["--id"], "status": ["--id"],
    ]
    guard args.count >= 2, args[0] == "env", let allowed = commands[args[1]] else { return (2, envUsage + "\n" + testLinkUsage) }
    var options: [String: String] = [:]
    var withCost = false
    var tokens = args.dropFirst(2).makeIterator()
    while let option = tokens.next() {
        if option == "--help" || option == "-h" { return (0, testLinkUsage) }
        if option == "--cost", args[1] == "status" { withCost = true; continue }
        guard allowed.contains(option), options[option] == nil, let value = tokens.next(), !value.isEmpty, !value.hasPrefix("--") else {
            return (2, testLinkUsage)
        }
        options[option] = value
    }
    let required: [String: [String]] = ["deploy": ["--pins", "--project", "--deliverable"], "redeploy": ["--id", "--pins"]]
    guard (required[args[1]] ?? ["--id"]).allSatisfy({ options[$0] != nil }) else { return (2, testLinkUsage) }
    let expiries: [String: TestLinkExpiry] = ["1h": .h1, "24h": .h24, "48h": .h48, "7d": .d7, "h1": .h1, "h24": .h24, "h48": .h48, "d7": .d7]
    guard options["--expiry"].map({ expiries[$0] != nil }) ?? true, options["--by"].map({ expiries[$0] != nil }) ?? true,
          options["--mode"].map({ TestLinkMode(rawValue: $0) != nil }) ?? true else { return (2, testLinkUsage) }

    do {
        let cloud = TestLinkCloud(runner: runner, environment: try TestLinkEnvironment.read(support: support))
        let emails = try options["--emails-file"].map(readEmailList) ?? []
        let pins = options["--pins"].map { $0.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) } ?? []
        let id = options["--id"] ?? ""
        let line: [String: Any]
        switch args[1] {
        case "deploy":
            let mode = options["--mode"].flatMap(TestLinkMode.init(rawValue:)) ?? (options["--emails-file"] == nil ? .link : .emails)
            line = testLinkLine(try cloud.deploy(pins: pins, project: options["--project"] ?? "", deliverable: options["--deliverable"] ?? "",
                                                 expiry: options["--expiry"].flatMap { expiries[$0] } ?? .default, mode: mode, emails: emails, now: now))
        case "redeploy":
            line = testLinkLine(try cloud.redeploy(id: id, pins: pins, emails: emails, now: now))
        case "extend":
            let to = try cloud.extend(id: id, by: options["--by"].flatMap { expiries[$0] } ?? .h24, now: now, request: options["--request"])
            line = ["id": id, "expiresAt": isoTime(to)]
        case "delete":
            line = ["id": id, "state": try cloud.delete(id: id, now: now).rawValue]
        default:
            var status = statusLine(try cloud.status(id: id))
            if withCost { status["cost"] = costLine(try cloud.cost(id: id, now: now)) }
            line = status
        }
        return (0, jsonText(line))
    } catch let error as TestLinkError {
        return (1, error.sentence)
    } catch {
        return (1, "The test-link command stopped: \(error.localizedDescription)")
    }
}

/// One address per line (commas and semicolons also separate). The contents are never echoed.
func readEmailList(_ path: String) throws -> [String] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        throw TestLinkError("Could not read the e-mail list at \(path).")
    }
    return text.split(whereSeparator: { $0.isNewline || $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

func testLinkLine(_ link: TestLink) -> [String: Any] {
    ["id": link.id, "url": link.url, "state": link.state.rawValue, "mode": link.mode.rawValue, "emailCount": link.emailCount,
     "pins": link.pins, "createdAt": isoTime(link.createdAt), "expiresAt": isoTime(link.expiresAt), "maxExpiresAt": isoTime(link.maxExpiresAt)]
}

func statusLine(_ s: TestLinkStatus) -> [String: Any] {
    var line: [String: Any] = ["id": s.id, "url": s.url, "state": s.state.rawValue, "pins": s.pins]
    let dates: [(String, Date?)] = [("readyAt", s.readyAt), ("createdAt", s.createdAt), ("expiresAt", s.expiresAt), ("maxExpiresAt", s.maxExpiresAt)]
    for (key, date) in dates { if let date { line[key] = isoTime(date) } }
    let texts: [(String, String?)] = [("failure", s.failure), ("mode", s.mode?.rawValue), ("project", s.project), ("deliverable", s.deliverable)]
    for (key, text) in texts { if let text { line[key] = text } }
    return line
}

func costLine(_ cost: TestLinkCost) -> [String: Any] {
    switch cost {
    case .pending: ["state": "pending"]
    case .estimated(let usd): ["state": "estimated", "usd": usd]
    case .final(let usd): ["state": "final", "usd": usd]
    }
}
