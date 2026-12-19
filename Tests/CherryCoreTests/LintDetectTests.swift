import Foundation
import Testing
@testable import CherryCore

// Lint rule, part 1: does a repo have lint, with which command and which CI check. Every repo here is invented.

/// Answers each command by the first rule whose prefix matches; records every command in order.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    init(_ rules: [([String], CommandResult)]) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 0, out: "", err: "")
    }
}
private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }

private let lintWorkflow = """
name: CI
on: [pull_request]
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: npm test
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Run linter
        run: npm run lint -- --max-warnings 0
"""

private let privateCheckOnlyWorkflow = """
name: Checks
on: push
jobs:
  private-words:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4
      - run: scripts/check-private.sh
"""

@Suite struct LintDetectTests {
    @Test("S4 workflow with a lint job gives that job as the check and its run as the command")
    func workflowLintJob() {
        let lint = detectLint(paths: [".github/workflows/ci.yml", "package.json"], packageJSON: #"{"scripts":{"lint":"eslint ."}}"#,
                              makefile: nil, workflows: [lintWorkflow], pyproject: nil)
        #expect(lint == .configured(command: "npm run lint -- --max-warnings 0", check: "lint"))
    }

    @Test("S4 a job's name: is the check GitHub shows, and a lint step inside another job counts")
    func workflowNamedJobAndStep() {
        let wf = """
        jobs:
          quality:
            name: Quality gate
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@v4
              - name: Style
                run: |
                  swiftlint --strict
        """
        let lint = detectLint(paths: [".github/workflows/q.yaml"], packageJSON: nil, makefile: nil, workflows: [wf], pyproject: nil)
        #expect(lint == .configured(command: "swiftlint --strict", check: "Quality gate"))
    }

    @Test("S4 package.json with scripts.lint and no workflow gives npm run lint with no check")
    func packageJSONLint() {
        let lint = detectLint(paths: ["package.json"], packageJSON: #"{"name":"garden","scripts":{"test":"jest","lint":"eslint ."}}"#,
                              makefile: nil, workflows: [], pyproject: nil)
        #expect(lint == .configured(command: "npm run lint", check: nil))
    }

    @Test("S4 package.json without scripts.lint does not count")
    func packageJSONWithoutLint() {
        let lint = detectLint(paths: ["package.json"], packageJSON: #"{"scripts":{"test":"jest"}}"#, makefile: nil, workflows: [], pyproject: nil)
        #expect(lint == .missing)
    }

    @Test("S4 only .swiftlint.yml gives configured with no check")
    func swiftlintOnly() {
        let lint = detectLint(paths: ["Package.swift", "Sources/App/main.swift", ".swiftlint.yml"], packageJSON: nil, makefile: nil,
                              workflows: [], pyproject: nil)
        #expect(lint == .configured(command: "swiftlint", check: nil))
    }

    @Test("S4 Makefile with a lint: target gives make lint")
    func makefileLint() {
        let mk = "build:\n\tgo build ./...\n\nlint: vet\n\tgolint ./...\n"
        let lint = detectLint(paths: ["Makefile", "main.go"], packageJSON: nil, makefile: mk, workflows: [], pyproject: nil)
        #expect(lint == .configured(command: "make lint", check: nil))
    }

    @Test("S4 a Makefile variable named lint is not a target")
    func makefileVariable() {
        let lint = detectLint(paths: ["Makefile"], packageJSON: nil, makefile: "lint := golint\nall:\n\techo\n", workflows: [], pyproject: nil)
        #expect(lint == .missing)
    }

    @Test("S4 [tool.ruff] in pyproject.toml counts")
    func ruffInPyproject() {
        let py = "[project]\nname = \"garden\"\n\n[tool.ruff]\nline-length = 100\n"
        let lint = detectLint(paths: ["pyproject.toml"], packageJSON: nil, makefile: nil, workflows: [], pyproject: py)
        #expect(lint == .configured(command: "ruff check .", check: nil))
    }

    @Test("S4 known config files count", arguments: [".swift-format", ".eslintrc.json", "eslint.config.mjs", "biome.json", ".golangci.yml",
                                                     ".rubocop.yml", "ruff.toml", ".flake8", ".prettierrc"])
    func knownFiles(file: String) {
        let lint = detectLint(paths: [file], packageJSON: nil, makefile: nil, workflows: [], pyproject: nil)
        guard case .configured(_, let check) = lint else { Issue.record("\(file) gave \(lint)"); return }
        #expect(check == nil)
    }

    @Test("S4 cherry-flow-shaped Swift repo with only scripts/check-private.sh is missing")
    func swiftRepoWithOnlyACustomScript() {
        let paths = ["Package.swift", "Sources/CherryCore/Vault.swift", "scripts/check-private.sh", "scripts/build-app.sh", "AGENTS.md"]
        #expect(detectLint(paths: paths, packageJSON: nil, makefile: nil, workflows: [], pyproject: nil) == .missing)
    }

    @Test("S4 a workflow that only runs scripts/check-private.sh, with no lint in a name, is missing")
    func workflowWithoutLint() {
        let paths = ["Package.swift", ".github/workflows/checks.yml", "scripts/check-private.sh"]
        #expect(detectLint(paths: paths, packageJSON: nil, makefile: nil, workflows: [privateCheckOnlyWorkflow], pyproject: nil) == .missing)
    }

    @Test("S4 a workflow step that runs scripts/lint.sh counts through the workflow")
    func workflowRunsLintScript() {
        let wf = "jobs:\n  checks:\n    runs-on: ubuntu-latest\n    steps:\n      - run: scripts/lint.sh\n"
        let lint = detectLint(paths: [".github/workflows/c.yml", "scripts/lint.sh"], packageJSON: nil, makefile: nil, workflows: [wf], pyproject: nil)
        #expect(lint == .configured(command: "scripts/lint.sh", check: "checks"))
    }

    @Test("S4 scripts/lint.sh alone, or a linter config under scripts/, does not count")
    func scriptsAlone() {
        let paths = ["scripts/lint.sh", "scripts/check-style.sh", "scripts/.swiftlint.yml"]
        #expect(detectLint(paths: paths, packageJSON: nil, makefile: nil, workflows: [], pyproject: nil) == .missing)
    }

    @Test("S4 empty repo is missing")
    func emptyRepo() {
        #expect(detectLint(paths: [], packageJSON: nil, makefile: nil, workflows: [], pyproject: nil) == .missing)
    }

    @Test("S4 RepoLint round-trips through JSON")
    func codable() throws {
        for lint in [RepoLint.configured(command: "make lint", check: nil), .configured(command: nil, check: "lint"), .missing] {
            let back = try JSONDecoder().decode(RepoLint.self, from: JSONEncoder().encode(lint))
            #expect(back == lint)
        }
    }
}

@Suite struct ReadRepoLintDetectTests {
    private let tree = """
    {"sha":"abc","truncated":false,"tree":[
      {"path":".github","type":"tree"},
      {"path":".github/workflows","type":"tree"},
      {"path":".github/workflows/ci.yml","type":"blob"},
      {"path":".github/workflows/notes.md","type":"blob"},
      {"path":"package.json","type":"blob"},
      {"path":"src/index.js","type":"blob"},
      {"path":"web/Makefile","type":"blob"}
    ]}
    """

    @Test("S4 reads the tree, then only the contents the tree has, one gh at a time")
    func readsTreeThenContents() {
        let r = FakeRunner([
            (["gh", "api", "repos/acme/garden/git/trees/main?recursive=1"], ok(tree)),
            (["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/acme/garden/contents/.github/workflows/ci.yml?ref=main"], ok(lintWorkflow)),
            (["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/acme/garden/contents/package.json?ref=main"],
             ok(#"{"scripts":{"lint":"eslint ."}}"#)),
        ])
        let lint = readRepoLint(repo: "acme/garden", base: "main", runner: r)
        #expect(lint == .configured(command: "npm run lint -- --max-warnings 0", check: "lint"))
        #expect(r.commands == [
            ["gh", "api", "repos/acme/garden/git/trees/main?recursive=1"],
            ["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/acme/garden/contents/.github/workflows/ci.yml?ref=main"],
            ["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/acme/garden/contents/package.json?ref=main"],
        ])
    }

    @Test("S4 a tree with no files to read asks gh once")
    func onlyTheTree() {
        let r = FakeRunner([(["gh", "api", "repos/acme/garden/git/trees/main?recursive=1"],
                             ok(#"{"tree":[{"path":".swiftlint.yml","type":"blob"},{"path":"Package.swift","type":"blob"}]}"#))])
        #expect(readRepoLint(repo: "acme/garden", base: "main", runner: r) == .configured(command: "swiftlint", check: nil))
        #expect(r.commands.count == 1)
    }

    @Test("S4 a gh error on the tree gives nil")
    func treeError() {
        let r = FakeRunner([(["gh", "api"], fail("gh: Not Found (HTTP 404)"))])
        #expect(readRepoLint(repo: "acme/garden", base: "main", runner: r) == nil)
        #expect(r.commands.count == 1)
    }

    @Test("S4 a gh error on a content read gives nil and stops there")
    func contentError() {
        let r = FakeRunner([
            (["gh", "api", "repos/acme/garden/git/trees/main?recursive=1"], ok(tree)),
            (["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/acme/garden/contents/.github/workflows/ci.yml?ref=main"],
             fail("gh: Server Error (HTTP 502)")),
        ])
        #expect(readRepoLint(repo: "acme/garden", base: "main", runner: r) == nil)
        #expect(r.commands.count == 2)
    }

    @Test("S4 a base branch with a slash is escaped in the tree path and the ref")
    func slashBranch() {
        let r = FakeRunner([(["gh", "api"], ok(#"{"tree":[{"path":"Makefile","type":"blob"}]}"#))])
        _ = readRepoLint(repo: "acme/garden", base: "feature/x", runner: r)
        #expect(r.commands == [
            ["gh", "api", "repos/acme/garden/git/trees/feature%2Fx?recursive=1"],
            ["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/acme/garden/contents/Makefile?ref=feature%2Fx"],
        ])
    }
}
