import Foundation
import Testing
@testable import CherryCore

@Suite struct ProjectGitHubReposLoadTests {
    @Test("S2 migration waits for readable dispatcher repos and businesses")
    func waitsForDispatcherConfig() throws {
        #expect(projectRepoMigrationConfig(nil) == nil)
        #expect(projectRepoMigrationConfig(json("{")) == nil)
        #expect(projectRepoMigrationConfig(json(#"{"wip":{"garden":2}}"#)) == nil)
        #expect(projectRepoMigrationConfig(json(#"{"repos":{}}"#)) == nil)

        let config = try #require(projectRepoMigrationConfig(json("""
        {"wip":{"garden":2},"repos":{"sprout/app":{"business":"Garden"},"sprout/tools":{}}}
        """)))
        let projects = ["Garden": ProjectSettings(stages: [.prod])]
        let migrated = migrateAllProjects(projects: projects, added: [:], configRepos: config.repos,
                                          businessOf: { dispatcherBusiness(project: $0, businesses: config.businesses) }, now: noon)
        #expect(migrated.projects["Garden"]?.step9?.githubRepos == ["sprout/app"])
        let empty = try #require(projectRepoMigrationConfig(json(#"{"wip":{},"repos":{}}"#)))
        #expect(empty.repos.isEmpty && empty.businesses.isEmpty)
    }

    @Test("S2 loading migrates legacy projects and preserves the rest of their settings")
    func loadAndReload() throws {
        let book = try JSONDecoder().decode(ProjectBook.self, from: json("""
        {"projects":{"Garden":{"stages":["prod"],"prodName":"Live"},
                     "Meadow":{"stages":["dev"],"step9":{"githubRepos":[],"githubReposMigratedAt":0}},
                     "Orchard":{"stages":["prod"]}}}
        """))
        let config = ["sprout/app": "Garden", "sprout/tools": "garden", "sprout/private": "Meadow"]
        let first = migrateAllProjects(projects: book.projects, added: [:], configRepos: config, businessOf: { $0 }, now: noon)
        #expect(first.changed)

        var expected = try #require(book.projects["Garden"])
        var step = ProjectStep9()
        step.githubRepos = ["sprout/app", "sprout/tools"]
        step.githubReposMigratedAt = noon
        expected.step9 = step
        #expect(first.projects["Garden"] == expected)
        #expect(first.projects["Meadow"] == book.projects["Meadow"])
        #expect(first.projects["Orchard"]?.step9?.githubRepos == [])

        var saved = book
        saved.projects = first.projects
        let loaded = try JSONDecoder().decode(ProjectBook.self, from: JSONEncoder().encode(saved))
        let second = migrateAllProjects(projects: loaded.projects, added: [:], configRepos: ["sprout/new": "Garden"],
                                        businessOf: { $0 }, now: noon.addingTimeInterval(60))
        #expect(!second.changed)
        #expect(second.projects == loaded.projects)
    }

    @Test("S2 loading leaves the legacy checkout and its timestamps intact")
    func preservesLegacyCheckout() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("notes.txt")
        let contents = Data("Old checkout".utf8)
        try contents.write(to: file)
        for item in [file, folder] {
            try fm.setAttributes([.modificationDate: ago(60)], ofItemAtPath: item.path)
        }
        let pick = ResolvedPick(provider: "codex", model: "invented")
        let repo = AddedRepo(business: "garden", t3Project: "example", localPath: folder.path,
                             baseBranch: "main", requireCi: false, builder: pick, verifier: pick)
        let added = AddedProject(business: "garden", wip: 2, repos: ["sprout/app": repo])
        var settings = ProjectSettings(stages: [.prod])
        var step = ProjectStep9()
        step.added = added
        settings.step9 = step

        let result = migrateAllProjects(projects: ["Garden": settings], added: ["Garden": added],
                                        configRepos: [:], businessOf: { _ in nil }, now: noon)
        #expect(result.changed)
        #expect(result.projects["Garden"]?.step9?.githubRepos == ["sprout/app"])
        #expect(result.projects["Garden"]?.step9?.added == added)
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["notes.txt"])
        #expect(try Data(contentsOf: file) == contents)
        for item in [file, folder] {
            let attributes = try fm.attributesOfItem(atPath: item.path)
            #expect(attributes[.modificationDate] as? Date == ago(60))
        }
    }

    @Test("The project repo loader has no unlocalized copy")
    func localization() throws {
        let lines = try sourceLines("Sources/CherryFlow/AppModel+ProjectRepos.swift")
        #expect(unlocalizedLiterals(in: lines).isEmpty)
        #expect(untranslatedSentences(in: lines, allow: "ProjectRepos").isEmpty)
    }
}
