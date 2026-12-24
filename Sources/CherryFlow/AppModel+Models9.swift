import Foundation
import CherryCore

// Step 9, part 2: which model runs which role. The app's own helpers take their pick from Settings (project override, else
// global), routed by quota through the role's fallbacks. The dispatcher's roles go to the overrides file instead.

/// Which pick each helper role uses now, and which providers ran out. In memory: a restart starts again from each role's first pick.
@MainActor private var quotaRouter = QuotaRouter()

extension AppModel {
    /// The pick for an app helper role on a repo's project (project override, else global), after quota routing. `project`
    /// names the project when the caller knows it; otherwise it is the one the repo's cards use. Nil: the start keeps its old model.
    func appPick(_ role: ModelRole, repo: String?, project: String? = nil) -> ModelPick? {
        let name = project ?? repo.flatMap { self.project(of: $0) }
        let chain = modelChain(role, settings: appSettings, project: name.map { step9($0) }, repo: repo)
        return quotaRouter.route(role, chain: chain, band: appSettings.quota, now: Date())
    }

    func markAppProviderDepleted(_ provider: String) {
        quotaRouter.markDepleted(provider, until: Date().addingTimeInterval(Double(max(appSettings.quota.coolDownMinutes, 60)) * 60))
    }

    func availableAppBackup(_ role: ModelRole, after provider: String?, project: ProjectStep9) -> ModelPick? {
        let now = Date()
        let depleted = Set(quotaRouter.depletedUntil.keys.filter { quotaRouter.depleted($0, now: now) })
        return modelBackup(role, after: provider, settings: appSettings, project: project, excluding: depleted)
    }

    /// Starts a helper with the role's pick. A start refused for a usage limit marks that provider as spent for a while, so the
    /// next start for the role takes its fallback.
    func withAppPick<T>(_ role: ModelRole, repo: String?, project: String? = nil, _ start: (ModelPick?) async throws -> T) async throws -> T {
        let pick = appPick(role, repo: repo, project: project)
        do { return try await start(pick) } catch {
            if let pick, isQuotaProblem("\(error)") {
                markAppProviderDepleted(pick.provider)
            }
            throw error
        }
    }

    /// Reads model suggestions from the installed provider CLIs.
    func readModelIDs() async {
        let connected = sample ? [] : appSettings.connectedProviders ?? []
        let lists = await withTaskGroup(of: (String, [String]).self) { group in
            for provider in AgentProvider.allCases {
                group.addTask {
                    let output = connected.contains(provider.rawValue) ? await Self.readModelList(provider) : nil
                    return (provider.rawValue, knownModels(provider: provider.rawValue, listOutput: output))
                }
            }
            var lists: [String: [String]] = [:]
            for await (provider, ids) in group { lists[provider] = ids }
            return lists
        }
        guard !Task.isCancelled, sample || connected == (appSettings.connectedProviders ?? []) else { return }
        modelIDs = lists
    }

    private nonisolated static func readModelList(_ provider: AgentProvider) async -> String? {
        guard let arguments = provider.modelListArguments, let path = locateAgentCLI(provider) else { return nil }
        let environment = agentChildEnvironment(base: ProcessInfo.processInfo.environment, provider: provider)
        return await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let result = runTool(path, arguments, timeout: 10, environment: environment)
                done.resume(returning: result?.status == 0 ? result?.out : nil)
            }
        }
    }
}
