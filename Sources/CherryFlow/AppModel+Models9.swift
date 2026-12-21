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

    func availableFeatureBackup(_ role: FeatureRole, after provider: String?, project: ProjectStep9) -> ModelPick? {
        let now = Date()
        let depleted = Set(quotaRouter.depletedUntil.keys.filter { quotaRouter.depleted($0, now: now) })
        return featureBackup(role, after: provider, settings: appSettings, project: project, excluding: depleted)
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

    /// Reads `t3ctl models` into `modelIDs` (nil when it cannot be read: then Settings does not check model names).
    func readModelIDs() async {
        guard !sample else { return }
        let folder = folder, own = appSettings.upkeep.t3ctlPath.flatMap { $0.isEmpty ? nil : $0 }
        let found = await Task.detached { () -> (node: Node, t3ctl: String)? in
            let config = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))
            guard let t3ctl = own ?? config.flatMap(loadHelperSetup)?.t3ctl, let node = Node.find(dispatcher: folder) else { return nil }
            return (node, t3ctl)
        }.value
        guard let found else { modelIDs = nil; return }
        let out = try? await found.node.run([found.t3ctl, "models"])
        modelIDs = out.flatMap(parseModelList)
    }
}
