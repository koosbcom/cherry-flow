import Foundation
import Testing
@testable import CherryCore

// Step 8, Part C (R150–R156): each vault is a git repo pushed to a private GitHub repo. Real git against a bare repo in a temp
// folder stands in for GitHub; `gh` is answered by the test.

/// Runs git for real; answers gh with `visibility` and records every command.
private final class Runner: CommandRunner, @unchecked Sendable {
    var visibility: String?; var commands: [[String]] = []
    init(visibility: String? = "PRIVATE") { self.visibility = visibility }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        if args.first == "gh" {
            guard let visibility else { return CommandResult(status: 1, out: "", err: "error connecting to api.github.com") }
            return CommandResult(status: 0, out: visibility + "\n", err: "")
        }
        return ProcessRunner().run(args, in: dir)
    }
}

private func temp(_ name: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
@discardableResult private func git(_ args: String..., in dir: URL) -> CommandResult { ProcessRunner().run(["git"] + args, in: dir) }

/// A vault with one commit, and a bare repo as its origin.
private func setUp(_ r: Runner) throws -> (vault: URL, bare: URL, g: VaultGit) {
    let bare = try temp("bare"); git("init", "--bare", "-b", "main", in: bare)
    let v = try temp("vault"); _ = try createVault(at: v, project: "Storefront", fs: LocalVaultFiles())
    let g = VaultGit(vault: v, runner: r)
    try g.initialize()
    #expect(try g.commit(message: "Storefront: vault created"))
    git("remote", "add", "origin", bare.path, in: v)
    return (v, bare, g)
}

@Suite(.serialized) struct VaultGitTests {
    @Test("R150 a vault becomes a repo on main with an author, and is named <slug>-vault") func initRepo() throws {
        let r = Runner(); let (v, _, _) = try setUp(r)
        #expect(git("rev-parse", "--abbrev-ref", "HEAD", in: v).out == "main\n")
        #expect(git("log", "-1", "--format=%an|%s", in: v).out == "Cherry Flow|Storefront: vault created\n")
        #expect(vaultRepoName(project: "Cherry Flow") == "cherry-flow-vault")
        #expect(vaultRepoName(project: "Deals") == "deals-vault")
    }

    @Test("R152 one commit per event, with its message; nothing to commit is no commit") func commitPerEvent() throws {
        let r = Runner(); let (v, _, g) = try setUp(r)
        try "x\n".write(to: v.appendingPathComponent("Cards/CF-1.md"), atomically: true, encoding: .utf8)
        #expect(try g.commit(message: "CF-1: review round 3 FAIL", paths: ["Cards/CF-1.md"]))
        #expect(!(try g.commit(message: "again", paths: ["Cards/CF-1.md"])))
        #expect(git("log", "-1", "--format=%s", in: v).out == "CF-1: review round 3 FAIL\n")
    }

    @Test("R153 a push commits his own edits first, then pulls and pushes; never with --force") func push() throws {
        let r = Runner(); let (v, bare, g) = try setUp(r)
        try "mine\n".write(to: v.appendingPathComponent("My note.md"), atomically: true, encoding: .utf8)
        #expect(g.push(repo: "acme/storefront-vault") == .pushed)
        #expect(git("log", "-1", "--format=%s", "main", in: bare).out == "Sergio: notes\n")
        #expect(g.push(repo: "acme/storefront-vault") == .nothingToPush)
        #expect(!r.commands.joined().contains { $0.contains("force") })
        // Someone pushed from elsewhere: pull --rebase brings it in, then ours goes up.
        let other = try temp("other"); git("clone", "-q", bare.path, other.path, in: other)
        try "from the laptop\n".write(to: other.appendingPathComponent("Laptop.md"), atomically: true, encoding: .utf8)
        git("add", "-A", in: other); git("-c", "user.name=S", "-c", "user.email=s@x", "commit", "-qm", "laptop", in: other); git("push", "-q", "origin", "main", in: other)
        try "x\n".write(to: v.appendingPathComponent("Cards/CF-2.md"), atomically: true, encoding: .utf8)
        _ = try g.commit(message: "CF-2: done", paths: ["Cards/CF-2.md"])
        #expect(g.push(repo: "acme/storefront-vault") == .pushed)
        #expect(FileManager.default.fileExists(atPath: v.appendingPathComponent("Laptop.md").path))
        #expect(git("log", "-2", "--format=%s", "main", in: bare).out == "CF-2: done\nlaptop\n")
    }

    @Test("R154 a repo that is not private gets nothing; offline skips the push") func privateOnly() throws {
        let r = Runner(visibility: "PUBLIC"); let (_, bare, g) = try setUp(r)
        #expect(g.push(repo: "acme/storefront-vault") == .notPrivate("PUBLIC"))
        #expect(git("rev-parse", "--verify", "-q", "main", in: bare).status != 0)
        r.visibility = nil
        #expect(g.push(repo: "acme/storefront-vault") == .offline)
    }

    @Test("R155 a conflict aborts the rebase and keeps both sides") func conflict() throws {
        let r = Runner(); let (v, bare, g) = try setUp(r)
        #expect(g.push(repo: "acme/storefront-vault") == .pushed)
        let other = try temp("other"); git("clone", "-q", bare.path, other.path, in: other)
        try "# Theirs\n".write(to: other.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
        git("-c", "user.name=S", "-c", "user.email=s@x", "commit", "-qam", "theirs", in: other); git("push", "-q", "origin", "main", in: other)
        try "# Ours\n".write(to: v.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
        _ = try g.commit(message: "ours", paths: ["INDEX.md"])
        #expect(g.push(repo: "acme/storefront-vault") == .conflict)
        #expect(try String(contentsOf: v.appendingPathComponent("INDEX.md"), encoding: .utf8) == "# Ours\n")
        #expect(git("log", "-1", "--format=%s", in: v).out == "ours\n")
        #expect(git("log", "-1", "--format=%s", "main", in: bare).out == "theirs\n")
        #expect(!FileManager.default.fileExists(atPath: v.appendingPathComponent(".git/rebase-merge").path))
    }

    @Test("R151 creating the repo asks gh for a private repo with this folder as origin") func create() throws {
        let r = Runner(); let v = try temp("vault")
        _ = VaultGit(vault: v, runner: r).createRepo("globex/fleet-vault")
        #expect(r.commands.last == ["gh", "repo", "create", "globex/fleet-vault", "--private", "--source", v.path, "--remote", "origin"])
    }

    @Test("R156 a vault inside iCloud Drive is refused") func iCloud() throws {
        let home = URL(fileURLWithPath: "/Users/s")
        #expect(isInICloud(URL(fileURLWithPath: "/Users/s/Library/Mobile Documents/com~apple~CloudDocs/V"), home: home))
        #expect(!isInICloud(URL(fileURLWithPath: "/Users/s/Documents/Cherry Flow Vaults/Deals"), home: home))
        let g = VaultGit(vault: URL(fileURLWithPath: "/Users/s/Library/Mobile Documents/com~apple~CloudDocs/V"), runner: Runner(), home: home)
        #expect(throws: VaultGitError.self) { try g.initialize() }
    }

    @Test("R150 the owner is the GitHub owner most of the project's repos have, unless Settings names one") func owner() {
        #expect(vaultOwner(repos: ["globex/fleet-api", "globex/fleet-web", "acme/shared"], override: nil) == "globex")
        #expect(vaultOwner(repos: ["acme/a", "globex/b"], override: nil) == "acme")
        #expect(vaultOwner(repos: [], override: nil) == nil)
        #expect(vaultOwner(repos: ["globex/fleet-api"], override: "initech") == "initech")
    }
}
