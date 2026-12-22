import CherryCore
import Foundation

extension AppModel {
    func migrateLoadedProjectRepos(at file: URL) -> ProjectBook {
        let config = configData.map(configRepoBusinesses) ?? [:]
        let result = migrateAllProjects(projects: projectBook.projects, added: step9ByProject.compactMapValues(\.added),
                                        configRepos: config, businessOf: projectBusiness(), now: Date())
        guard result.changed else { return projectBook }

        var migrated = projectBook
        migrated.projects = result.projects
        do {
            try JSONEncoder().encode(migrated).write(to: file, options: .atomic)
        } catch {
            settingsFileProblem = String(localized: "Could not save the project's GitHub repositories: \(error.localizedDescription)",
                                         table: "ProjectRepos", bundle: .cherry)
        }
        return migrated
    }
}
