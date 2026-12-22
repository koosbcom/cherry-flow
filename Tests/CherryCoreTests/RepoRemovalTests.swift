import Foundation
import Testing
@testable import CherryCore

@Suite struct RepoRemovalTests {
    @Test("S5 removal names the repo and counts its open cards")
    func alert() {
        let alert = repoRemovalAlert(repo: "orchard/web", openCards: ["one", "two"])
        #expect(alert?.message == "2 open cards use orchard/web")
        #expect(repoRemovalAlert(repo: "orchard/web", openCards: ["one"])?.message == "1 open card uses orchard/web")
        #expect(repoRemovalAlert(repo: "orchard/web", openCards: []) == nil)
    }

    @Test("S5 removal pauses the repo and warns each open card once")
    func actions() throws {
        let repo = "orchard/web"
        let board = buildSnapshot(trello: [
            TrelloList(name: "Ready", cards: [card("one", desc: "Repo: ORCHARD/Web"), card("two", desc: "Repo: orchard/web")]),
            TrelloList(name: "Done", cards: [card("three", desc: "Repo: orchard/web")])
        ], dispatcher: DispatcherData(), t3: nil, now: noon)
        let ids = openCards(of: repo, cards: board.tasks)
        let note = repoRemovedNote(repo: repo, project: "Garden")
        let actions = repoRemovalActions(repo: repo, project: "Garden", openCards: ids, now: noon)
        #expect(actions == [.removeFromProject, .removeFromAdded, .markRemoved(noon), .comment("id-one", note), .comment("id-two", note)])
        var step = ProjectStep9()
        step.githubRepos = [repo, "orchard/tools"]
        let pick = ResolvedPick(provider: "codex", model: "invented")
        step.added = AddedProject(business: "garden", wip: 2, repos: [
            "Orchard/Web": AddedRepo(business: "garden", t3Project: "workspace", localPath: "", baseBranch: "main",
                                     requireCi: false, builder: pick, verifier: pick)
        ])

        try step.applyRepoRemoval(repo, actions: actions)
        try step.applyRepoRemoval(repo, actions: actions)
        #expect(step.githubRepos == ["orchard/tools"])
        #expect(step.added?.repos.isEmpty == true)
        #expect(step.removedRepos == [repo: noon])
        #expect(step.pendingRepoRemovalNotices == [
            RepoRemovalNotice(card: "id-one", text: note), RepoRemovalNotice(card: "id-two", text: note)
        ])
        let section = addedSection(projects: ["Garden": step], configBusinesses: ["garden"], configRepos: [repo])
        #expect(section?.removedRepos == [repo: ISO8601DateFormatter().string(from: noon)])
    }

    @Test("S5 the hover edit files localize their user-facing text")
    func localization() throws {
        for file in ["AddRepoSheet", "AppModel+AddRepo", "AppModel+ProjectRepos", "ProjectRulesSheet"] {
            let lines = try sourceLines("Sources/CherryFlow/\(file).swift")
            #expect(unlocalizedLiterals(in: lines).isEmpty, "\(file)")
            let bare = untranslatedSentences(in: lines, allow: file == "AppModel+AddRepo" ? "AddRepo" : "ProjectRepos")
            #expect(bare.isEmpty, "\(file): \(bare)")
        }
    }
}
