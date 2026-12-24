import Foundation
import Testing
@testable import CherryCore

@Suite struct AutoModelsTests {
    private let claude = "claudeAgent"
    private let codex = "codex"
    private let antigravity = "antigravity"

    @Test func allProviders() {
        let providers = [claude, codex, antigravity]
        var settings = AppSettings()
        settings.models = autoRoleModels(connected: providers)
        #expect(settings.models == autoRoleModels(connected: [antigravity, codex, claude, codex]))
        #expect(settings.models[.builder] == ModelPick(provider: claude, model: "opus"))
        #expect(settings.models[.verifier] == ModelPick(provider: codex, model: "default"))
        #expect(settings.models[.decider] == ModelPick(provider: antigravity, model: "default"))
        for role in ModelRole.allCases {
            let chain = modelChain(role, settings: settings, project: nil, repo: nil).map(\.provider)
            #expect(chain.count == providers.count)
            #expect(Set(chain) == Set(providers))
            if settings.models[role]?.provider != antigravity {
                #expect(chain.dropFirst().first == antigravity)
            }
        }
    }

    @Test(arguments: [["claudeAgent", "codex"], ["claudeAgent", "antigravity"], ["codex", "antigravity"]])
    func twoProviders(_ providers: [String]) {
        let models = autoRoleModels(connected: providers)
        #expect(models[.verifier]?.provider != models[.builder]?.provider)
        #expect(models[.decider]?.provider != models[.builder]?.provider)
        for role in ModelRole.allCases {
            let chain = [models[role]?.provider].compactMap { $0 } + (models.fallback[role.rawValue] ?? []).map(\.provider)
            #expect(chain.count == 2)
            #expect(Set(chain) == Set(providers))
        }
    }

    @Test("S2 Codex fills every role and fallback", arguments: ["codex", "antigravity"])
    func singleDefaultProvider(_ provider: String) {
        let pick = ModelPick(provider: provider, model: "default")
        let models = autoRoleModels(connected: [provider])
        for role in ModelRole.allCases {
            #expect(models[role] == pick)
            #expect(models.fallback[role.rawValue] == [pick])
        }
    }

    @Test func singleClaudeProvider() throws {
        let models = autoRoleModels(connected: [claude])
        #expect(models.fallback[ModelRole.builder.rawValue]?.map(\.model) == ["sonnet", "haiku"])
        for role in ModelRole.allCases {
            let pick = try #require(models[role])
            let backups = try #require(models.fallback[role.rawValue])
            #expect(pick.provider == claude)
            #expect(!backups.isEmpty)
            #expect(backups.allSatisfy { $0.provider == claude && $0.model != pick.model })
        }
    }

    @Test func validationAcceptsExactlyOneConnectedProvider() {
        var settings = AppSettings()
        applyAutoModels(&settings, connected: [codex])
        let known = [codex: ["gpt-6.2-sol"]]
        #expect(modelSettingsProblems(settings, projects: [:], known: known).isEmpty)
        #expect(modelSettingsProblems(settings, projects: [:], known: known, connectedProviders: [codex]).isEmpty)
        let problems = modelSettingsProblems(settings, projects: [:], known: known, connectedProviders: [codex, claude])
        #expect(problems.contains(
            "In the global models the verifier runs on codex, the builder's provider. "
                + "An author never reviews their own code: pick another provider for one of them."
        ))
        #expect(problems.contains { $0.contains("uses codex twice") })
    }

    @Test func automaticSettingsPreserveManualModels() {
        var settings = AppSettings()
        applyAutoModels(&settings, connected: [claude])
        let saved = settings.models
        settings.modelsAuto = false
        applyAutoModels(&settings, connected: [codex])
        #expect(settings.models == saved)
        #expect(settings.modelsAuto == false)
        #expect(settings.connectedProviders == [codex])
    }

    @Test func oldSettingsDecodeAndNewSettingsRoundTrip() throws {
        let data = Data(#"{"models":{"picks":{"builder":{"provider":"claudeAgent","model":"sonnet"}}}}"#.utf8)
        var settings = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(settings.models[.builder] == ModelPick(provider: claude, model: "sonnet"))
        #expect(settings.connectedProviders == nil)
        #expect(settings.modelsAuto == nil)

        applyAutoModels(&settings, connected: [codex])
        #expect(settings.models == autoRoleModels(connected: [codex]))
        #expect(settings.connectedProviders == [codex])
        #expect(settings.modelsAuto == true)
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(AppSettings.self, from: saved) == settings)
    }

    @Test func defaultModelPassesThrough() {
        let pick = ModelPick(provider: codex, model: "default")
        #expect(resolveModelID(pick) == "default")
        #expect(isDefaultModel(pick))
        #expect(!isDefaultModel(ModelPick(provider: claude, model: "opus")))
    }
}
