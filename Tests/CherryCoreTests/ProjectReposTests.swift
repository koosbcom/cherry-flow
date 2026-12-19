import Foundation
import Testing
@testable import CherryCore

private let pick = ResolvedPick(provider: "claude", model: "opus", effort: nil)
private func added(_ business: String) -> AddedRepo {
    AddedRepo(business: business, t3Project: "t3", localPath: "/w", baseBranch: "main", requireCi: false, builder: pick, verifier: pick)
}

@Suite struct ProjectReposTests {
    @Test("S2 projectRepos joins the added repos and config.json's repos of the same business, once each, none of another")
    func joinsAddedAndConfig() {
        let project = AddedProject(business: "garden", wip: 1, repos: ["acme/garden-app": added("garden"), "acme/Garden-API": added("garden")])
        let config = ["acme/garden-api": "garden", "acme/garden-web": "Garden", "acme/shop-app": "shop"]
        let repos = projectRepos(project: "Garden", added: project, configRepos: config, businessOf: { $0 == "Garden" ? "garden" : nil })
        #expect(repos == ["acme/Garden-API", "acme/garden-app", "acme/garden-web"])
    }

    @Test("S2 projectRepos without an added project takes config.json's repos of its business")
    func configOnly() {
        let config = ["acme/shop-app": "shop", "acme/garden-web": "garden"]
        #expect(projectRepos(project: "Shop", added: nil, configRepos: config, businessOf: { _ in "shop" }) == ["acme/shop-app"])
        #expect(projectRepos(project: "Nobody", added: nil, configRepos: config, businessOf: { _ in nil }).isEmpty)
    }

    @Test("S2 projectRepos matches the business whatever its spacing and case")
    func businessSpacing() {
        let config = ["acme/garden-web": "Urban  Garden", "acme/shop-app": "shop"]
        #expect(projectRepos(project: "Garden", added: nil, configRepos: config, businessOf: { _ in "urban garden" }) == ["acme/garden-web"])
    }
}
