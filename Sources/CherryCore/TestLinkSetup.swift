import Foundation

// CF-630: `cherry-flow env setup` checks and deploys the test link's shared stacks in the sandbox account.

/// Runs `cherry-flow env …`. Red stub: the setup is not written yet.
public func runEnvCommand(_ args: [String], runner: CommandRunner, support: URL, bundledKit: URL?) -> (code: Int32, output: String) {
    (1, "not yet")
}

/// One code zip for the stacks: its name, its S3 key and the file.
struct TestLinkCodeZip: Equatable, Sendable { var name: String; var key: String; var file: URL }

func testLinkCodeZips(kit: URL, work: URL, runner: CommandRunner) throws -> [TestLinkCodeZip] { [] }

func testLinkSHA256Hex(_ data: Data) -> String { "" }
