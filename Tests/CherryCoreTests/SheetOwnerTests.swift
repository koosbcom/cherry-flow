import Foundation
import Testing
@testable import CherryCore

private struct Answer: CommandRunner {
    let result: CommandResult
    func run(_ args: [String], in dir: URL) -> CommandResult { result }
}

@Suite struct SheetOwnerTests {
    private func sheet(owner: String?, github: String) -> ProjectSheet {
        var s = ProjectSheet(name: "Orchard", business: "orchard")
        s.vaultOwner = owner
        s.repos = [SheetRepo(folder: "/dev/orchard", github: github, createRemote: true, baseBranch: "main", requireCi: false, needsRequiredCheck: true),
                   SheetRepo(folder: "/dev/kept", github: "acme/kept", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)]
        return s
    }

    @Test("No owner: the problem names the field to fill, not a regex")
    func missingOwnerProblem() {
        let d = [DetectedRepo(folder: "/dev/orchard", isGit: true), DetectedRepo(folder: "/dev/kept", github: "acme/kept", isGit: true)]
        let p = sheetProblems(sheet(owner: nil, github: "orchard"), otherBusinesses: [], otherRepos: [:], detected: d)
        #expect(p.contains("Owner on GitHub is empty: fill it in, and the new repo becomes <owner>/orchard."))
        #expect(!p.contains { $0.contains("is not a GitHub repo name") })
    }

    @Test("Filling in the owner renames the repos still to create; existing ones and hand-typed other owners stay")
    func ownerRenames() {
        var s = sheet(owner: "me", github: "orchard")
        s = sheetWithOwner(s, from: nil)
        #expect(s.repos[0].github == "me/orchard")
        #expect(s.repos[1].github == "acme/kept")
        s.vaultOwner = "team"
        #expect(sheetWithOwner(s, from: "me").repos[0].github == "team/orchard")
        var other = sheet(owner: "team", github: "elsewhere/orchard")
        other = sheetWithOwner(other, from: "me")
        #expect(other.repos[0].github == "elsewhere/orchard")
        other.vaultOwner = ""
        #expect(sheetWithOwner(sheet(owner: "", github: "me/orchard"), from: "me").repos[0].github == "orchard")
    }

    @Test("The signed-in gh account becomes the owner; nothing when gh can't tell")
    func login() {
        #expect(ghLogin(runner: Answer(result: CommandResult(status: 0, out: "sergio\n", err: ""))) == "sergio")
        #expect(ghLogin(runner: Answer(result: CommandResult(status: 1, out: "", err: "not logged in"))) == nil)
        #expect(ghLogin(runner: Answer(result: CommandResult(status: 0, out: "", err: ""))) == nil)
    }
}
