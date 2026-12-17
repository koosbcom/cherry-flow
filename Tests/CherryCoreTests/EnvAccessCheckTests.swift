import Foundation
import Testing
@testable import CherryCore

// CF-372: the real AccessCheck port. It only asks whether access exists and never reads a value.

/// Answers each command by the first rule whose prefix matches; records every command.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    init(_ rules: [([String], CommandResult)] = []) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 0, out: "", err: "")
    }
}

private let security = "/usr/bin/security"
private let aws = "/opt/homebrew/bin/aws"
private func exit(_ status: Int32, _ out: String = "") -> CommandResult { CommandResult(status: status, out: out, err: "") }

@Suite struct EnvAccessCheckTests {
    @Test("access check never reads a value") func keychainNeverReads() async {
        let found = FakeRunner([([security], exit(0))])
        let check = EnvAccessCheck(aws: aws, security: security, runner: found)
        #expect(await check.has(.keychain("Garden deploy", account: nil)))
        #expect(await check.has(.keychain("Garden deploy", account: "robot")))
        #expect(found.commands == [[security, "find-generic-password", "-s", "Garden deploy"],
                                   [security, "find-generic-password", "-s", "Garden deploy", "-a", "robot"]])
        #expect(!found.commands.flatMap { $0 }.contains { $0 == "-w" || $0 == "-g" })

        let missing = FakeRunner([([security], exit(44))])
        #expect(await !EnvAccessCheck(aws: aws, security: security, runner: missing).has(.keychain("Garden deploy", account: nil)))
        #expect(await !EnvAccessCheck(aws: aws, security: nil, runner: missing).has(.keychain("Garden deploy", account: nil)))
    }

    @Test("aws profile found in the list") func awsProfileInList() async {
        let runner = FakeRunner([([aws, "configure", "list-profiles"], exit(0, "default\n garden-prod \ngarden-staging\n"))])
        let check = EnvAccessCheck(aws: aws, security: security, runner: runner)
        #expect(await check.has(.aws("garden-prod")))
        #expect(await !check.has(.aws("garden")))
        #expect(await !check.has(.aws("orchard")))
        #expect(runner.commands.allSatisfy { $0 == [aws, "configure", "list-profiles"] })
    }

    @Test("aws missing → false") func awsMissing() async {
        let runner = FakeRunner([([aws], exit(0, "garden-prod\n"))])
        #expect(await !EnvAccessCheck(aws: nil, security: security, runner: runner).has(.aws("garden-prod")))
        #expect(runner.commands.isEmpty)
        let failing = FakeRunner([([aws], exit(127, "garden-prod\n"))])
        #expect(await !EnvAccessCheck(aws: aws, security: security, runner: failing).has(.aws("garden-prod")))
    }
}
