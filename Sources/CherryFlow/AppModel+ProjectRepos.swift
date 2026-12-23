import AppKit
import CherryCore
import Foundation

extension AppModel {
    func migrateLoadedProjectRepos(at file: URL) -> ProjectBook? {
        guard projectBook.projects.values.contains(where: { $0.step9?.githubRepos == nil }),
              let config = projectRepoMigrationConfig(configData) else { return nil }
        let result = migrateAllProjects(projects: projectBook.projects, added: step9ByProject.compactMapValues(\.added),
                                        configRepos: config.repos, businessOf: projectBusiness(config: config.businesses), now: Date())
        guard result.changed else { return nil }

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

extension AppModel {
    func gitHubWorkspace(_ name: String) throws -> String {
        let root = AppModel.support.appendingPathComponent("workspaces", isDirectory: true)
        let workspace = root.appendingPathComponent(name, isDirectory: true)
        guard workspace.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              workspace.standardizedFileURL.path != root.standardizedFileURL.path,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: workspace.path)) == nil else {
            throw Problem(description: String(localized: "Use a project name that can name a workspace.", table: "GitHubRepos", bundle: .cherry))
        }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        return workspace.path
    }

    var canRemoveGitHubRepo: Bool {
        guard case .cherry = store else { return false }
        return !sample && loaded && readFolder == folder && trelloStore == store
    }

    func requestGitHubRepoRemoval(_ repo: String, project: String) {
        guard canRemoveGitHubRepo, case .cherry(let socket) = store, hasGitHubRepo(repo, in: project) else { return }
        let cards = openRepoCards(repo, project: project)
        if let confirmation = repoRemovalAlert(repo: repo, openCards: cards) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Remove \(repo)?", table: "ProjectRepos", bundle: .cherry)
            let paused = String(localized: "Work on these cards will pause.", table: "ProjectRepos", bundle: .cherry)
            alert.informativeText = confirmation.message + "\n" + paused
            alert.addButton(withTitle: String(localized: "Cancel", table: "Common", bundle: .cherry))
            alert.addButton(withTitle: String(localized: "Remove", table: "ProjectRepos", bundle: .cherry))
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        guard canRemoveGitHubRepo, store == .cherry(socket: socket), hasGitHubRepo(repo, in: project) else { return }
        do {
            var step = step9(project)
            try prepareGitHubRepoRemoval(repo, project: project, step: &step)
            try saveGitHubRepoEdit(step, project: project)
            readServedRepos()
        } catch {
            say(error.localizedDescription)
        }
    }

    func hasGitHubRepo(_ repo: String, in project: String) -> Bool {
        step9(project).githubRepos?.contains { $0.lowercased() == repo.lowercased() } == true
    }

    func openRepoCards(_ repo: String, project: String) -> [String] {
        openCards(of: repo, cards: snapshot.tasks.filter { sameName($0.project, project) })
    }

    func prepareGitHubRepoRemoval(_ repo: String, project: String, step: inout ProjectStep9) throws {
        guard canRemoveGitHubRepo, case .cherry(let socket) = store else {
            throw Problem(description: String(localized: "Load the CherryAgent board before removing a repository.", table: "ProjectRepos", bundle: .cherry))
        }
        let actions = repoRemovalActions(repo: repo, project: project, openCards: openRepoCards(repo, project: project), now: Date())
        try step.applyRepoRemoval(repo, actions: actions, socket: socket)
    }

    func saveGitHubRepoEdit(_ step: ProjectStep9, project: String) throws {
        let previous = projectSettings(project)
        var settings = previous
        settings.step9 = step
        do {
            try persistProjectSettings(project, settings)
            do { try persistOverrides() } catch {
                try persistProjectSettings(project, previous)
                throw error
            }
        } catch {
            throw Problem(description: String(localized: "Could not save the project's GitHub repositories: \(error.localizedDescription)",
                                             table: "ProjectRepos", bundle: .cherry))
        }
        sendPendingRepoRemovalNotices()
    }

    func sendPendingRepoRemovalNotices() {
        guard canRemoveGitHubRepo, !sendingRepoRemovalNotices, case .cherry(let socket) = store else { return }
        if !restoredRepoRemovalOverrides {
            // Recover if the app quit between saving the project and updating the dispatcher.
            if step9ByProject.values.contains(where: { $0.removedRepos?.isEmpty == false }) {
                do { try persistOverrides() } catch { return }
            }
            restoredRepoRemovalOverrides = true
        }
        let pending = Set(step9ByProject.values.flatMap { $0.pendingRepoRemovalNotices ?? [] }.filter { $0.socket == socket })
        guard !pending.isEmpty else { return }
        sendingRepoRemovalNotices = true
        Task {
            defer { sendingRepoRemovalNotices = false }
            let pinned = CardStore.cherry(socket: socket)
            var sent: Set<RepoRemovalNotice> = []
            for notice in pending {
                guard store == pinned else { break }
                let request = CherryWriter().comment(card: notice.card, text: notice.text, once: true)
                let answer = await Web.load(request, store: pinned)
                if answer.status == 200 || answer.status == 404 { sent.insert(notice) }
                if answer.status == nil { break }
            }
            for (project, step) in step9ByProject {
                guard let before = step.pendingRepoRemovalNotices else { continue }
                let remaining = before.filter { !sent.contains($0) }
                guard remaining != before else { continue }
                var settings = projectSettings(project)
                settings.step9?.pendingRepoRemovalNotices = remaining.isEmpty ? nil : remaining
                try? persistProjectSettings(project, settings)
            }
            if !sent.isEmpty, store == pinned { hurryTrello() }
        }
    }
}
