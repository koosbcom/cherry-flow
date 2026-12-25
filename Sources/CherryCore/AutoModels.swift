/// Let the provider's CLI pick the model when no model argument is passed.
public func isDefaultModel(_ pick: ModelPick) -> Bool { pick.model == "default" }

/// Choose models for the connected CLIs, keeping the existing defaults before onboarding.
public func autoRoleModels(connected: [String]) -> RoleModels {
    let available = Set(connected).intersection(settingsModelProviders)
    let defaults = RoleModels.defaults
    guard let builder = preferredProviders(for: .builder).first(where: available.contains) else { return defaults }
    let reviewProviders = available.count > 1 ? available.subtracting([builder]) : available
    let fallbackProviders = ["antigravity", "claudeAgent", "codex"].filter { available.contains($0) }

    var models = RoleModels()
    for role in ModelRole.allCases {
        let eligible = role == .verifier || role == .decider ? reviewProviders : available
        guard let primary = preferredProviders(for: role).first(where: eligible.contains) else { continue }
        let claude = defaults[role] ?? ModelPick(provider: "claudeAgent", model: "opus")
        func pick(for provider: String) -> ModelPick {
            provider == claude.provider ? claude : ModelPick(provider: provider, model: "default")
        }
        let main = pick(for: primary)
        models[role] = main
        models.fallback[role.rawValue] = available.count == 1 ? singleProviderFallbacks(for: main)
            : fallbackProviders.filter { $0 != primary }.prefix(3).map(pick(for:))
    }
    return models
}

/// Record the connections even when the user has taken over model selection.
public func applyAutoModels(_ settings: inout AppSettings, connected: [String]) {
    settings.connectedProviders = connected
    guard settings.modelsAuto != false else { return }
    settings.models = autoRoleModels(connected: connected)
    settings.modelsAuto = true
}

private func preferredProviders(for role: ModelRole) -> [String] {
    switch role {
    case .interviewer, .researcher, .planner, .refuter, .question, .brief, .digest, .newTask, .builder:
        ["claudeAgent", "antigravity", "codex"]
    case .verifier:
        ["codex", "antigravity", "claudeAgent"]
    case .decider:
        ["antigravity", "codex", "claudeAgent"]
    }
}

private func singleProviderFallbacks(for pick: ModelPick) -> [ModelPick] {
    guard pick.provider == "claudeAgent" else { return [pick] }
    let aliases: [String] = switch pick.model {
    case "opus": ["sonnet", "haiku"]
    case "sonnet": ["haiku", "opus"]
    default: ["sonnet", "opus"]
    }
    return aliases.map { ModelPick(provider: pick.provider, model: $0) }
}
