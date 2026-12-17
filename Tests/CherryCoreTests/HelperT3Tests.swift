import Foundation
import Testing
@testable import CherryCore

// CF-373: helpers start their T3 threads through a `T3Threads`, with the model Settings resolves for their role.
// Every repo, project and title here is invented.

@Suite struct HelperT3Tests {
    private let setup = HelperSetup(repos: ["acme/garden": .init(project: "garden-proj", folder: nil)])

    @Test("T11 helper starts carry the resolved model") func startsCarryTheResolvedModel() async throws {
        var settings = AppSettings()
        settings.models[.question] = ModelPick(provider: "codex", model: "gpt-6.2-sol", effort: .high)
        settings.models[.brief] = ModelPick(provider: "claudeAgent", model: "sonnet", effort: .medium)
        settings.models[.planner] = ModelPick(provider: "claudeAgent", model: "fable", effort: nil)
        func resolved(_ role: ModelRole) throws -> ModelPick { try #require(modelPick(role, settings: settings, project: nil, repo: "acme/garden")) }

        let t3 = FakeT3()
        let starts: [(ModelRole, T3Start?)] = [
            (.question, helperStart(setup, repo: "acme/garden", link: "CF-1", prompt: "why?", pick: try resolved(.question))),
            (.brief, briefStart(setup, repo: "acme/garden", link: "CF-1", prompt: "retell", pick: try resolved(.brief))),
            (.planner, featureStart(setup, role: .planner, repo: "acme/garden", title: "Saved cart", prompt: "plan", pick: try resolved(.planner))),
        ]
        var ids: [String] = []
        for (_, start) in starts { ids.append(try await t3.start(try #require(start))) }
        #expect(ids == ["T1", "T2", "T3"])
        #expect(t3.calls == [
            "start garden-proj | Cherry Flow CF-1 question | why? | codex/gpt-6.2-sol/high | nil | -> T1",
            "start garden-proj | Cherry Flow CF-1 brief | retell | claudeAgent/claude-sonnet-5-5/medium | nil | -> T2",
            "start garden-proj | Cherry Flow feature Saved cart planner | plan | claudeAgent/claude-fable-5-2/nil | nil | -> T3",
        ])
        // The same values ModelRouting resolves: provider, the full model id and the effort.
        for (role, start) in starts {
            let p = try resolved(role)
            #expect(start?.pick == T3Pick(provider: p.provider, model: resolveModelID(p), effort: p.effort?.rawValue), "\(role)")
            #expect(start?.project == "garden-proj" && start?.worktree == nil, "\(role)")
        }
    }
}
