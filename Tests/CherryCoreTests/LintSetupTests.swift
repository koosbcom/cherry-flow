import Foundation
import Testing
@testable import CherryCore

// CF-472: the lint book and the cards that set up lint, or put it in CI, once per repo. Every sample is invented.

private let repoA = "acme/garden-app"
private let repoB = "acme/garden-api"
private let repoC = "acme/garden-web"

private func lintOn() -> ProjectRules { ProjectRules(lint: true, lintSince: ago(60)) }

private func entry(_ lint: RepoLint, readAt: Date = ago(60), card: String? = nil) -> LintBook.Entry {
    LintBook.Entry(lint: lint, readAt: readAt, setupCard: card)
}

@Suite struct LintSetupTests {
    @Test("S4 a missing repo gets a setup job, a linter outside CI a ci job, a repo with a CI check none") func kinds() {
        var book = LintBook()
        book[repo: repoA] = entry(.missing)
        book[repo: repoB] = entry(.configured(command: "npm run lint", check: nil))
        book[repo: repoC] = entry(.configured(command: "npx eslint .", check: "lint"))
        let jobs = dueLintSetups(project: "Garden", repos: [repoA, repoB, repoC], book: book, boardDescs: [], rules: lintOn())
        #expect(jobs == [
            LintSetupJob(project: "Garden", repo: repoA, kind: .setup, command: nil),
            LintSetupJob(project: "Garden", repo: repoB, kind: .ci, command: "npm run lint"),
        ])
    }

    @Test("S4 a repo not read yet gets no job") func unread() {
        #expect(dueLintSetups(project: "Garden", repos: [repoA], book: LintBook(), boardDescs: [], rules: lintOn()) == [])
    }

    @Test("S4 the book's setupCard stops the job, whatever the repo's case") func bookCard() {
        var book = LintBook()
        book[repo: repoA.uppercased()] = entry(.missing, card: "CF-900")
        #expect(book[repo: repoA]?.setupCard == "CF-900")
        #expect(dueLintSetups(project: "Garden", repos: [repoA], book: book, boardDescs: [], rules: lintOn()) == [])
    }

    @Test("S4 a board card with Lint setup: <repo> stops the job") func boardCard() {
        var book = LintBook()
        book[repo: repoA] = entry(.missing)
        book[repo: repoB] = entry(.missing)
        let descs = ["Type: build\nRepo: \(repoA)\nLint setup: \(repoA.uppercased())\n", "Repo: \(repoB)\nNothing about lint"]
        let jobs = dueLintSetups(project: "Garden", repos: [repoA, repoB], book: book, boardDescs: descs, rules: lintOn())
        #expect(jobs.map(\.repo) == [repoB])
    }

    @Test("S4 with the lint rule off, or no rules, there is no job") func ruleOff() {
        var book = LintBook()
        book[repo: repoA] = entry(.missing)
        #expect(dueLintSetups(project: "Garden", repos: [repoA], book: book, boardDescs: [], rules: ProjectRules()) == [])
        #expect(dueLintSetups(project: "Garden", repos: [repoA], book: book, boardDescs: [], rules: nil) == [])
    }

    @Test("S4 reposToRead gives the repo read 25 h ago and the unread one, not the one read 1 h ago") func toRead() {
        var book = LintBook()
        book[repo: repoA] = entry(.missing, readAt: ago(25 * 60))
        book[repo: repoB] = entry(.missing, readAt: ago(60))
        #expect(reposToRead(repos: [repoA, repoB, repoC], book: book, now: noon) == [repoA, repoC])
    }

    @Test("S4 the book round-trips through its file, and a missing file is an empty book") func file() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lint-book-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("lint-repos.json")
        #expect(LintBook.load(url: url) == LintBook())
        var book = LintBook()
        book[repo: repoA] = entry(.missing, readAt: noon, card: "CF-901")
        book[repo: repoB] = entry(.configured(command: "make lint", check: nil), readAt: noon)
        try book.save(url: url)
        #expect(LintBook.load(url: url) == book)
        #expect(lintBookURL(home: URL(fileURLWithPath: "/Users/x")).path == "/Users/x/Library/Application Support/Cherry Flow/lint-repos.json")
    }

    @Test("S4 the setup card has Repo:, Lint setup:, asks for a linter, a lint command and a CI job, and fits in 8,000 characters") func setupDesc() {
        let job = LintSetupJob(project: "Garden", repo: repoA, kind: .setup, command: nil)
        let desc = lintSetupCardDesc(job: job)
        #expect(desc.contains("Repo: \(repoA)"))
        #expect(desc.contains("Lint setup: \(repoA)"))
        #expect(lintSetupRepo(desc) == repoA)
        #expect(desc.contains("most common linter"))
        #expect(desc.utf16.count <= 8_000)
        let title = lintSetupCardTitle(job: job)
        #expect(title.hasPrefix("[Garden] "))
        #expect(toDoProblems(title: title, desc: desc, new: true) { _ in true } == nil)
    }

    @Test("S4 the ci card has Repo:, Lint setup:, names the existing command, adds no linter and fits in 8,000 characters") func ciDesc() {
        let job = LintSetupJob(project: "Garden", repo: repoB, kind: .ci, command: "npm run lint")
        let desc = lintSetupCardDesc(job: job)
        #expect(desc.contains("Repo: \(repoB)"))
        #expect(desc.contains("Lint setup: \(repoB)"))
        #expect(desc.contains("npm run lint"))
        #expect(!desc.contains("most common linter"))
        #expect(desc.utf16.count <= 8_000)
        #expect(lintSetupCardTitle(job: job) != lintSetupCardTitle(job: LintSetupJob(project: "Garden", repo: repoB, kind: .setup, command: nil)))
        #expect(toDoProblems(title: lintSetupCardTitle(job: job), desc: desc, new: true) { _ in true } == nil)
    }

    @Test("S4 a very long lint command still fits in 8,000 characters") func longCommand() {
        let job = LintSetupJob(project: "Garden", repo: repoB, kind: .ci, command: String(repeating: "x", count: 20_000))
        #expect(lintSetupCardDesc(job: job).utf16.count <= 8_000)
    }

    @Test("every English sentence in LintSetup.swift is in LintSetup.txt with a reason") func machineRead() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/LintSetup.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/LintSetup.swift"), allow: "LintSetup")
        #expect(bare == [], "\(bare)")
    }
}
