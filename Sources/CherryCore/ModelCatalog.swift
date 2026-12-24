import Foundation

/// Model suggestions are advisory. Each CLI can also accept IDs entered by hand.
public func knownModels(provider: String, listOutput: String? = nil) -> [String] {
    switch AgentProvider(rawValue: provider) {
    case .claudeAgent:
        settingsModelSuggestions(provider, known: nil)
    case .codex:
        ["default"] + (listOutput.map(parseCodexModels) ?? []).filter { $0 != "default" }
    case .antigravity:
        ["default"] + (listOutput.map(parseAntigravityModels) ?? []).filter { $0 != "default" }
    case nil:
        []
    }
}

extension AgentProvider {
    public var modelListArguments: [String]? {
        switch self {
        case .claudeAgent: nil
        case .codex: ["debug", "models"]
        case .antigravity: ["models"]
        }
    }
}

/// The output of `agy models` has an ID and a display label separated by a tab.
func parseAntigravityModels(_ output: String) -> [String] {
    let ids = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
        let columns = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        guard columns.count == 2, !columns[1].isEmpty else { return nil }
        return String(columns[0])
    }
    return uniqueModelIDs(ids)
}

/// The raw Codex catalog also includes entries hidden from the model picker.
private func parseCodexModels(_ output: String) -> [String] {
    struct Catalog: Decodable {
        struct Entry: Decodable {
            let slug: String
            let visibility: String
        }
        let models: [Entry]
    }
    guard let catalog = try? JSONDecoder().decode(Catalog.self, from: Data(output.utf8)) else { return [] }
    return uniqueModelIDs(catalog.models.filter { $0.visibility == "list" }.map(\.slug))
}

private func uniqueModelIDs(_ ids: [String]) -> [String] {
    var seen = Set<String>()
    return ids.filter { id in
        !id.isEmpty && !id.contains(where: \.isWhitespace) && seen.insert(id).inserted
    }
}

public struct ModelSettingsRow: Identifiable {
    public var id: ModelRole { role }
    public let role: ModelRole
    public let pick: ModelPick?
    public let fallbacks: [ModelPick]
    public let providers: [String]
}

public func modelSettingsRows(_ models: RoleModels, connectedProviders: [String]) -> [ModelSettingsRow] {
    let providers = settingsModelProviders.filter(connectedProviders.contains)
    return ModelRole.allCases.map { role in
        ModelSettingsRow(role: role, pick: models[role], fallbacks: models.fallback[role.rawValue] ?? [], providers: providers)
    }
}

public enum ModelSettingsEdit {
    case pick(ModelPick?)
    case fallbacks([ModelPick])
}

public func editingModelSettings(_ settings: AppSettings, role: ModelRole, edit: ModelSettingsEdit) -> AppSettings {
    var updated = settings
    switch edit {
    case let .pick(pick):
        if let pick, let previous = settings.models[role], pick.provider != previous.provider,
           var fallbacks = settings.models.fallback[role.rawValue],
           let index = fallbacks.firstIndex(where: { $0.provider == pick.provider }) {
            // The old primary takes the promoted provider's place in the fallback order.
            fallbacks[index] = previous
            updated.models.fallback[role.rawValue] = fallbacks
        }
        updated.models[role] = pick
    case let .fallbacks(fallbacks):
        updated.models.fallback[role.rawValue] = fallbacks.isEmpty ? nil : fallbacks
    }
    if updated.models != settings.models { updated.modelsAuto = false }
    return updated
}
