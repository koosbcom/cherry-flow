import Foundation

/// Seed the project book from the legacy repo metadata, including entries with only stage settings.
public func migrateAllProjects(projects: [String: ProjectSettings], added: [String: AddedProject], configRepos: [String: String],
                               businessOf: (String) -> String?, now: Date) -> (projects: [String: ProjectSettings], changed: Bool) {
    var migrated = projects
    var changed = false
    for (project, settings) in projects {
        let step = settings.step9 ?? ProjectStep9()
        guard step.githubRepos == nil else { continue }
        migrated[project]?.step9 = migrateGitHubRepos(project: project, step: step, added: added[project] ?? step.added,
                                                     configRepos: configRepos, businessOf: businessOf, now: now)
        changed = true
    }
    return (migrated, changed)
}
