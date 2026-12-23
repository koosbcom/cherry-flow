import Foundation
import Testing
@testable import CherryCore

@Suite struct ProjectGitHubReposTests {
    @Test("S2 migration copies the legacy project repos without changing its folder")
    func migratesLegacyProject() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("notes.txt")
        let contents = Data("Old checkout".utf8)
        try contents.write(to: file)
        try fm.setAttributes([.modificationDate: ago(60)], ofItemAtPath: folder.path)
        let before = try folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let pick = ResolvedPick(provider: "codex", model: "invented")
        let legacyRepo = AddedRepo(business: "garden", t3Project: "example", localPath: folder.path,
                                   baseBranch: "main", requireCi: false, builder: pick, verifier: pick)
        var legacy = ProjectStep9()
        legacy.added = AddedProject(business: "garden", wip: 2, repos: ["orchard/App": legacyRepo, "orchard/tools": legacyRepo])
        legacy.wip = 3
        let config = [
            "orchard/app": "garden", "orchard/web": "Garden", "orchard/shop": "Shop",
            "orchard/loose": "", "orchard/tools": ""
        ]

        let migrated = migrateGitHubRepos(project: "Garden", step: legacy, added: legacy.added, configRepos: config,
                                          businessOf: { _ in "garden" }, now: noon)
        var expected = legacy
        expected.githubRepos = ["orchard/App", "orchard/tools", "orchard/web"]
        expected.githubReposMigratedAt = noon
        #expect(migrated == expected)
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["notes.txt"])
        #expect(try Data(contentsOf: file) == contents)
        #expect(try folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == before)
    }

    @Test("S2 migration runs once, even for an empty repo list")
    func migrationRunsOnce() {
        let migrated = migrateGitHubRepos(project: "Garden", step: ProjectStep9(), added: nil, configRepos: [:],
                                          businessOf: { _ in "garden" }, now: ago(5))
        #expect(migrated.githubRepos == [])
        #expect(migrated.githubReposMigratedAt == ago(5))
        let again = migrateGitHubRepos(project: "Garden", step: migrated, added: nil, configRepos: ["orchard/web": "garden"],
                                       businessOf: { _ in "garden" }, now: noon)
        #expect(again == migrated)
    }

    @Test("S2 legacy projects.json decodes and the new fields round-trip")
    func projectsJSON() throws {
        var book = try JSONDecoder().decode(ProjectBook.self, from: json("""
        {"projects":{"Garden":{"stages":["prod"],"step9":{"business":"garden","wip":2}}}}
        """))
        var step = try #require(book.projects["Garden"]?.step9)
        #expect(step.githubRepos == nil)
        #expect(step.githubReposMigratedAt == nil)
        step.githubRepos = ["orchard/web"]
        step.githubReposMigratedAt = noon
        book.projects["Garden"]?.step9 = step
        #expect(try JSONDecoder().decode(ProjectBook.self, from: JSONEncoder().encode(book)) == book)
    }

    @Test("S5 repo edits validate GitHub names and compare without case")
    func edits() throws {
        var step = ProjectStep9()
        step.githubRepos = ["orchard/app", "orchard/docs"]
        for invalid in ["x", "a/b/c", "bad_owner/app", "orchard/..", "orchard/repo.git"] {
            #expect(throws: GitHubRepoEditError.invalidName(invalid)) { try step.addGitHubRepo(invalid) }
        }
        #expect(throws: GitHubRepoEditError.duplicate("Orchard/APP")) { try step.addGitHubRepo("Orchard/APP") }
        #expect(throws: GitHubRepoEditError.duplicate("Orchard/DOCS")) {
            try step.replaceGitHubRepo(old: "orchard/app", new: "Orchard/DOCS")
        }
        #expect(throws: GitHubRepoEditError.notFound("orchard/missing")) { try step.removeGitHubRepo("orchard/missing") }
        #expect(step.githubRepos == ["orchard/app", "orchard/docs"])
        try step.replaceGitHubRepo(old: "ORCHARD/app", new: "orchard/App")
        try step.replaceGitHubRepo(old: "orchard/docs", new: "orchard/backend.v2")
        try step.removeGitHubRepo("ORCHARD/APP")
        try step.addGitHubRepo("orchard/client_web")
        #expect(step.githubRepos == ["orchard/backend.v2", "orchard/client_web"])
    }

    @Test("S5 open cards match the primary Repo line outside Done")
    func countsOpenCards() {
        let board = buildSnapshot(trello: [
            TrelloList(name: "Ready", cards: [
                card("one", desc: "Repo: ORCHARD/Web"),
                card("two", desc: "Repo: orchard/other\nRepos: orchard/web"),
                card("three")
            ]),
            TrelloList(name: "Verifying", cards: [card("four", desc: "Repo: orchard/web")]),
            TrelloList(name: "Done", cards: [card("five", desc: "Repo: orchard/web")])
        ], dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(openCards(of: "orchard/web", cards: board.tasks) == ["id-one", "id-four"])
    }

    @Test("S5 added overrides round-trip removed repos alongside legacy fields")
    func removedReposJSON() throws {
        let old = try JSONDecoder().decode(AddedSection.self, from: json("""
        {"businesses":{"garden":2},"repos":{}}
        """))
        #expect(old.removedRepos == nil)
        var overrides = DispatcherOverrides()
        overrides.added = old
        overrides.added?.removedRepos = ["orchard/web": "2026-12-08T12:00:00Z"]
        let encoded = try JSONEncoder().encode(overrides)
        let decoded = try JSONDecoder().decode(DispatcherOverrides.self, from: encoded)
        #expect(decoded == overrides)
        #expect(String(decoding: encoded, as: UTF8.self).contains("2026-12-08T12:00:00Z"))
    }

    @Test("S5 the card note identifies the repo and project")
    func removalNote() {
        #expect(repoRemovedNote(repo: "orchard/web", project: "Garden") ==
                "Repository orchard/web was removed from project Garden. Work on this card is paused.")
    }
}
