import Testing
@testable import CherryCore

@Suite struct ModelCatalogTests {
    @Test func builtInSuggestions() {
        #expect(Set(["opus", "sonnet", "haiku"]).isSubset(of: knownModels(provider: "claudeAgent")))
        #expect(knownModels(provider: "codex") == ["default"])
        #expect(knownModels(provider: "antigravity") == ["default"])
        #expect(knownModels(provider: "unknown").isEmpty)
    }

    @Test func antigravityList() {
        let output = """
        Fetching available models...
        gemini-4-neon-high\tGemini Neon (High)
        claude-opus-5-5-low\tClaude Opus 5.5 (Low)
        invalid id\tInvalid
        gemini-4-neon-high\tGemini Neon (High)
        """
        #expect(parseAntigravityModels(output) == ["gemini-4-neon-high", "claude-opus-5-5-low"])
        #expect(knownModels(provider: "antigravity", listOutput: output) == ["default", "gemini-4-neon-high", "claude-opus-5-5-low"])
    }

    @Test func codexList() {
        let output = #"{ "models": [{"slug":"codex-sample","visibility":"list"},{"slug":"codex-hidden","visibility":"hide"}] }"#
        #expect(knownModels(provider: "codex", listOutput: output) == ["default", "codex-sample"])
        #expect(knownModels(provider: "codex", listOutput: "invalid") == ["default"])
    }

    @Test("S1 Settings shows all 11 automatic picks and their fallbacks")
    func automaticRows() {
        let connected = ["claudeAgent", "codex", "antigravity"]
        let models = autoRoleModels(connected: connected)
        let rows = modelSettingsRows(models, connectedProviders: connected)
        #expect(rows.count == 11)
        #expect(rows.map(\.role) == ModelRole.allCases)
        for row in rows {
            #expect(row.pick != nil)
            #expect(row.pick == models[row.role])
            #expect(!row.fallbacks.isEmpty)
            #expect(row.fallbacks == models.fallback[row.role.rawValue])
        }
    }

    @Test("S2 One connected provider offers every pick and fallback without problems",
          arguments: ["claudeAgent", "codex", "antigravity"])
    func singleProvider(_ provider: String) {
        var settings = AppSettings()
        applyAutoModels(&settings, connected: [provider])
        let rows = modelSettingsRows(settings.models, connectedProviders: [provider])
        for row in rows {
            #expect(row.providers == [provider])
            #expect(row.pick?.provider == provider)
            #expect(row.fallbacks.allSatisfy { $0.provider == provider })
        }
        #expect(modelSettingsProblems(settings, projects: [:], known: nil, connectedProviders: [provider]).isEmpty)
    }

    @Test func manualEditsDisableAutomaticSelection() {
        var settings = AppSettings()
        applyAutoModels(&settings, connected: ["codex"])
        let pick = ModelPick(provider: "codex", model: "custom-model")
        let changedPick = editingModelSettings(settings, role: .builder, edit: .pick(pick))
        let changedFallbacks = editingModelSettings(settings, role: .builder, edit: .fallbacks([pick]))
        #expect(changedPick.models[.builder] == pick)
        #expect(changedPick.modelsAuto == false)
        #expect(changedFallbacks.models.fallback[ModelRole.builder.rawValue] == [pick])
        #expect(changedFallbacks.modelsAuto == false)
    }

    @Test func switchingPrimaryKeepsTheFallbackProviderOrderValid() {
        let connected = ["claudeAgent", "codex", "antigravity"]
        var settings = AppSettings()
        applyAutoModels(&settings, connected: connected)
        let previous = settings.models[.interviewer]
        let new = ModelPick(provider: "antigravity", model: "custom-model")
        let changed = editingModelSettings(settings, role: .interviewer, edit: .pick(new))
        #expect(changed.models[.interviewer] == new)
        #expect(changed.models.fallback[ModelRole.interviewer.rawValue]?.first == previous)
        #expect(modelSettingsProblems(changed, projects: [:], known: nil, connectedProviders: connected).isEmpty)
    }

}
