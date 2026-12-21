import Foundation
import Testing
@testable import CherryCore

// Step 9, part 2: which model runs which role, and when. Every repo, project and business name here is invented.

private func pick(_ provider: String, _ model: String, _ effort: Effort? = nil) -> ModelPick { ModelPick(provider: provider, model: model, effort: effort) }
private let opus = pick("claudeAgent", "opus"), sonnet = pick("claudeAgent", "sonnet"), sol = pick("codex", "gpt-6.2-sol"), neon = pick("antigravity", "gemini-4-neon")
private let known: [String: [String]] = ["claudeAgent": ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2"], "codex": ["gpt-6.2-sol"], "antigravity": ["gemini-4-neon"]]

@Suite struct ModelRoutingTests {
    // MARK: Aliases

    @Test("M1 aliases resolve for claudeAgent only; anything else passes through") func aliases() {
        for (alias, id) in [("opus", "claude-opus-5-5"), ("sonnet", "claude-sonnet-5-5"), ("haiku", "claude-haiku-5-5"), ("fable", "claude-fable-5-2")] {
            #expect(resolveModelID(pick("claudeAgent", alias)) == id, "\(alias)")
        }
        #expect(resolveModelID(pick("claudeAgent", "claude-opus-5-5")) == "claude-opus-5-5")
        #expect(resolveModelID(pick("claudeAgent", "mystery-1")) == "mystery-1")
        #expect(resolveModelID(pick("codex", "opus")) == "opus")
        #expect(resolveModelID(sol) == "gpt-6.2-sol")
        #expect(modelArguments(pick("claudeAgent", "haiku", .low)) == ["--provider", "claudeAgent", "--model", "claude-haiku-5-5", "--effort", "low"])
        #expect(modelArguments(pick("claudeAgent", "haiku", .low), effort: false) == ["--provider", "claudeAgent", "--model", "claude-haiku-5-5"])
        #expect(modelArguments(sol) == ["--provider", "codex", "--model", "gpt-6.2-sol"])
    }

    // MARK: Precedence

    @Test("M2 repo beats project beats global; repo overrides only for dispatcher roles") func precedence() {
        var s = AppSettings()
        s.models[.builder] = opus
        var r = RepoSettings(); r.models = ["builder": sol, "planner": neon]
        s.repos["acme/garden"] = r
        var p = ProjectStep9(); p.models = ["builder": neon, "planner": sonnet]
        #expect(modelPick(.builder, settings: s, project: p, repo: "acme/garden") == sol)
        #expect(modelPick(.builder, settings: s, project: p, repo: "acme/other") == neon)
        #expect(modelPick(.builder, settings: s, project: nil, repo: nil) == opus)
        #expect(modelPick(.builder, settings: s, project: ProjectStep9(), repo: "acme/other") == opus)
        // An app role never takes a repo's override.
        #expect(modelPick(.planner, settings: s, project: p, repo: "acme/garden") == sonnet)
        #expect(modelPick(.planner, settings: s, project: nil, repo: "acme/garden") == opus) // the default
        #expect(modelPick(.brief, settings: s, project: nil, repo: nil) == pick("claudeAgent", "haiku", .low))
    }

    @Test("M3 a dispatcher role with no setting is nil: config.json keeps its own") func dispatcherNil() {
        let s = AppSettings()
        for role in [ModelRole.builder, .verifier, .decider] { #expect(modelPick(role, settings: s, project: ProjectStep9(), repo: "acme/garden") == nil, "\(role)") }
        for role in ModelRole.allCases where !role.isDispatcher { #expect(modelPick(role, settings: s, project: nil, repo: nil) != nil, "\(role)") }
    }

    @Test("M3b the chain is the pick then its fallbacks, without repeats") func chain() {
        var s = AppSettings()
        s.models.fallback["question"] = [sol, sonnet, neon]
        #expect(modelChain(.question, settings: s, project: nil, repo: nil) == [sonnet, sol, neon])
        #expect(modelChain(.builder, settings: s, project: nil, repo: nil) == [])
    }

    // MARK: Problems

    @Test("M4 a fallback list longer than 3 is refused") func longFallback() {
        var s = AppSettings()
        s.models.fallback["planner"] = [sol, neon, pick("otherai", "o-1")]
        #expect(modelSettingsProblems(s, projects: [:], known: nil).isEmpty)
        s.models.fallback["planner"] = [sol, neon, pick("otherai", "o-1"), pick("fourthai", "f-1")]
        let problems = modelSettingsProblems(s, projects: [:], known: nil)
        #expect(problems.count == 1 && problems[0].contains("planner") && problems[0].contains("3"))
    }

    @Test("M5 unknown models are refused only on providers the list names; aliases resolve first") func unknown() {
        var s = AppSettings()
        s.models[.planner] = pick("claudeAgent", "fable")
        #expect(modelSettingsProblems(s, projects: [:], known: known).isEmpty)
        s.models[.planner] = pick("claudeAgent", "claude-opus-4-0")
        #expect(modelSettingsProblems(s, projects: [:], known: nil).isEmpty)
        let model = modelSettingsProblems(s, projects: [:], known: known)
        #expect(model.count == 1 && model[0].contains("claude-opus-4-0"))
        s.models[.planner] = opus
        var r = RepoSettings(); r.models = ["decider": pick("mystery", "m-1")]
        s.repos["acme/garden"] = r
        // A provider the list does not name may only be signed out in T3: not refused.
        #expect(modelSettingsProblems(s, projects: [:], known: known).isEmpty)
        // A project's override and a fallback are checked too.
        s.repos = [:]
        var p = ProjectStep9(); p.models = ["researcher": pick("codex", "gpt-0")]
        s.models.fallback["brief"] = [pick("antigravity", "gemini-0")]
        let both = modelSettingsProblems(s, projects: ["Garden": p], known: known)
        #expect(both.count == 2 && both.contains { $0.contains("gpt-0") } && both.contains { $0.contains("gemini-0") })
        // An effort on a provider without efforts is refused (see M28).
        s.models.fallback = [:]
        p.models = ["researcher": pick("antigravity", "gemini-4-neon")]
        #expect(modelSettingsProblems(s, projects: ["Garden": p], known: known).isEmpty)
    }

    @Test("M6 a quota band must be 0 ≤ down < up ≤ 1 with a cool-down of 0 or more") func band() {
        var s = AppSettings()
        #expect(modelSettingsProblems(s, projects: [:], known: nil).isEmpty)
        for (down, up, cool) in [(0.3, 0.3, 15), (0.4, 0.3, 15), (-0.1, 0.3, 15), (0.2, 1.5, 15), (0.2, 0.3, -1)] {
            s.quota.down = down; s.quota.up = up; s.quota.coolDownMinutes = cool
            #expect(modelSettingsProblems(s, projects: [:], known: nil).count == 1, "\(down) \(up) \(cool)")
        }
        s.quota.down = 0; s.quota.up = 1; s.quota.coolDownMinutes = 0
        #expect(modelSettingsProblems(s, projects: [:], known: nil).isEmpty)
    }

    @Test("M7 the verifier never runs on the builder's provider, in any scope or combination") func reviewer() {
        var s = AppSettings()
        s.models[.builder] = opus
        s.models[.verifier] = sol
        #expect(modelSettingsProblems(s, projects: [:], known: known).isEmpty)
        // Global.
        s.models[.verifier] = sonnet
        #expect(modelSettingsProblems(s, projects: [:], known: known).count == 1)
        s.models[.verifier] = sol
        // A repo on its own.
        var r = RepoSettings(); r.models = ["builder": neon, "verifier": pick("antigravity", "gemini-4-neon")]
        s.repos["acme/garden"] = r
        #expect(modelSettingsProblems(s, projects: [:], known: known).contains { $0.contains("acme/garden") })
        // A repo's builder with the global verifier.
        r.models = ["builder": pick("codex", "gpt-6.2-sol")]
        s.repos["acme/garden"] = r
        #expect(modelSettingsProblems(s, projects: [:], known: known).contains { $0.contains("acme/garden") })
        s.repos = [:]
        // A project's verifier with the global builder.
        var p = ProjectStep9(); p.models = ["verifier": sonnet]
        #expect(modelSettingsProblems(s, projects: ["Garden": p], known: known).contains { $0.contains("Garden") })
        p.models = ["verifier": neon]
        #expect(modelSettingsProblems(s, projects: ["Garden": p], known: known).isEmpty)
        // Unknown builder (config.json keeps its own): nothing to compare.
        s.models[.builder] = nil
        s.models[.verifier] = sonnet
        #expect(modelSettingsProblems(s, projects: [:], known: known).isEmpty)
    }

    // MARK: The overrides file

    @Test("M8 the overrides file: businesses only, graphify on by default, resolved ids, nothing empty") func overrides() {
        var s = AppSettings()
        s.quota.coolDownMinutes = 25
        s.models.fallback["builder"] = [sol, pick("claudeAgent", "sonnet", .high)]
        s.models.fallback["planner"] = [sol] // an app role: not the dispatcher's
        s.models[.decider] = pick("claudeAgent", "opus", .xhigh)
        var r = RepoSettings(); r.requireCi = false; r.maxRulings = 2; r.models = ["verifier": pick("claudeAgent", "fable", .high), "planner": sol]
        s.repos["acme/garden"] = r
        s.repos["acme/empty"] = RepoSettings()
        var garden = ProjectStep9(); garden.wip = 3; garden.graphify = false; garden.models = ["builder": pick("codex", "gpt-6.2-sol", .medium), "planner": opus]
        var kiln = ProjectStep9(); kiln.models = ["planner": opus]
        var loose = ProjectStep9(); loose.wip = 9; loose.graphify = false
        let projects = ["Garden": garden, "Kiln": kiln, "Loose": loose]
        let folders = ["Garden": "/v/Garden", "Kiln": "/v/Kiln", "Loose": "/v/Loose", "Pottery": "/v/Pottery"]
        let business = ["Garden": "garden", "Kiln": "kiln", "Pottery": "pottery"]
        let o = dispatcherOverrides(settings: s, projects: projects, vaultFolders: folders) { business[$0] }
        #expect(o.wip == ["garden": 3])
        #expect(o.graphify == ["garden": false]) // only off is written: missing means on
        #expect(o.vaults == ["garden": "/v/Garden", "kiln": "/v/Kiln", "pottery": "/v/Pottery"])
        var ro = RepoOverride(); ro.requireCi = false; ro.maxRulings = 2; ro.verifier = ResolvedPick(provider: "claudeAgent", model: "claude-fable-5-2", effort: "high")
        #expect(o.repos == ["acme/garden": ro])
        #expect(o.businessModels == ["garden": ["builder": ResolvedPick(provider: "codex", model: "gpt-6.2-sol", effort: "medium")]])
        #expect(o.fallback == ["builder": [ResolvedPick(provider: "codex", model: "gpt-6.2-sol"), ResolvedPick(provider: "claudeAgent", model: "claude-sonnet-5-5", effort: "high")]])
        #expect(o.models == ["decider": ResolvedPick(provider: "claudeAgent", model: "claude-opus-5-5", effort: "xhigh")])
        #expect(o.fallbackWaitMinutes == nil) // the dispatcher's wait is not the app's cool-down
        // Nothing at all: a small file.
        let bare = dispatcherOverrides(settings: AppSettings(), projects: [:], vaultFolders: [:]) { _ in nil }
        #expect(bare.repos.isEmpty && bare.businessModels.isEmpty && bare.fallback.isEmpty && bare.models == nil && bare.wip.isEmpty && bare.graphify.isEmpty)
        let text = String(decoding: try! JSONEncoder().encode(bare), as: UTF8.self)
        #expect(!text.contains("\"models\""))
        // An old file without `models` still decodes.
        #expect((try? JSONDecoder().decode(DispatcherOverrides.self, from: json(#"{"version":1,"wip":{},"graphify":{},"vaults":{},"repos":{},"businessModels":{},"fallback":{}}"#))) != nil)
    }

    // MARK: Quota

    @Test(arguments: [FeatureRole.interviewer, .researcher, .planner, .refuter])
    func featureHelperUsesTheConfiguredBackupAfterTheFailedProvider(_ role: FeatureRole) {
        var settings = AppSettings()
        settings.models[role.modelRole] = opus
        #expect(modelBackup(role.modelRole, after: nil, settings: settings, project: nil) == nil)
        settings.models.fallback[role.modelRole.rawValue] = [sol, neon]
        #expect(modelBackup(role.modelRole, after: nil, settings: settings, project: nil) == sol)
        #expect(modelBackup(role.modelRole, after: opus.provider, settings: settings, project: nil) == sol)
        #expect(modelBackup(role.modelRole, after: opus.provider, settings: settings, project: nil, excluding: [sol.provider]) == neon)
        #expect(modelBackup(role.modelRole, after: sol.provider, settings: settings, project: nil) == neon)
        #expect(modelBackup(role.modelRole, after: neon.provider, settings: settings, project: nil) == nil)
    }

    @Test func decisionQuestionCanMoveOffTheBriefProvider() {
        var settings = AppSettings()
        settings.models[.question] = sonnet
        settings.models.fallback[ModelRole.question.rawValue] = [sol]
        #expect(modelBackup(.question, after: sonnet.provider, settings: settings, project: nil) == sol)
        settings.models[.question] = sol
        settings.models.fallback[ModelRole.question.rawValue] = []
        #expect(modelBackup(.question, after: sonnet.provider, settings: settings, project: nil) == sol)
    }

    @Test("M9 the router switches down below the band and comes back only above it, after the cool-down") func band2() {
        var q = QuotaRouter(); let band = QuotaBand() // 0.20 / 0.30 / 15 min
        let chain = [opus, sol, neon]
        func at(_ m: Double) -> Date { noon.addingTimeInterval(m * 60) }
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.5], band: band, now: at(0)) == opus)
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.25], band: band, now: at(1)) == opus) // inside the band
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.19, "codex": 0.9], band: band, now: at(2)) == sol)
        // Above `up` but within the cool-down of the last switch: stay.
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.35, "codex": 0.9], band: band, now: at(10)) == sol)
        // Back above `down` but not above `up`: stay.
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.25, "codex": 0.9], band: band, now: at(30)) == sol)
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.35, "codex": 0.9], band: band, now: at(31)) == opus)
        // Down again within the cool-down of that switch: stay; after it, a low fallback is skipped for a healthy one further down.
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.1, "codex": 0.1, "antigravity": 0.8], band: band, now: at(40)) == opus)
        #expect(q.route(.planner, chain: chain, left: ["claudeAgent": 0.1, "codex": 0.1, "antigravity": 0.8], band: band, now: at(47)) == neon)
    }

    @Test("M10 no ping-pong: values around the band never flip it back and forth") func noPingPong() {
        var q = QuotaRouter()
        let band = QuotaBand(), chain = [opus, sol]
        var switches = 0, last = opus
        for minute in 0..<240 {
            let left = minute.isMultiple(of: 2) ? 0.19 : 0.29 // jitters across `down`, never above `up`
            let p = q.route(.question, chain: chain, left: ["claudeAgent": left, "codex": 0.8], band: band, now: noon.addingTimeInterval(Double(minute) * 60))
            if p != last { switches += 1; last = p! }
        }
        #expect(switches == 1 && last == sol)
    }

    @Test("M11 missing data stays on the current pick; a depleted provider switches at once and returns when it ends") func missing() {
        var q = QuotaRouter()
        let band = QuotaBand(), chain = [sonnet, sol]
        func at(_ m: Double) -> Date { noon.addingTimeInterval(m * 60) }
        #expect(q.route(.brief, chain: chain, band: band, now: at(0)) == sonnet)
        #expect(q.route(.brief, chain: chain, left: ["codex": 0.9], band: band, now: at(1)) == sonnet)
        q.markDepleted("claudeAgent", until: at(60))
        #expect(q.route(.brief, chain: chain, band: band, now: at(2)) == sol) // no cool-down for a provider that cannot run
        // On the fallback, with no data for the first: stay until the depletion is over.
        #expect(q.route(.brief, chain: chain, band: band, now: at(30)) == sol)
        #expect(q.route(.brief, chain: chain, band: band, now: at(61)) == sonnet)
        // Everything depleted: stay where it is.
        q.markDepleted("claudeAgent", until: at(200)); q.markDepleted("codex", until: at(200))
        #expect(q.route(.brief, chain: chain, band: band, now: at(62)) == sonnet)
        // A one-pick chain, or none.
        #expect(q.route(.digest, chain: [sonnet], band: band, now: at(63)) == sonnet)
        #expect(q.route(.digest, chain: [], band: band, now: at(63)) == nil)
        // The chain changed under it (settings): start again from the first.
        var r = QuotaRouter()
        r.markDepleted("claudeAgent", until: at(10))
        #expect(r.route(.newTask, chain: [sonnet, sol], band: band, now: at(0)) == sol)
        #expect(r.route(.newTask, chain: [neon, sonnet], band: band, now: at(1)) == neon)
    }

    @Test("M12 usage-limit messages are told apart from other failures") func quotaMessages() {
        for m in ["Error: Claude AI usage limit reached|1796745600", "You've hit your usage limit", "insufficient_quota: You exceeded your current quota", "429 Too Many Requests", "RESOURCE_EXHAUSTED", "Rate limit exceeded, try later", "Credit balance is too low"] {
            #expect(isQuotaProblem(m), "\(m)")
        }
        for m in ["t3ctl failed", "project not found", "ENOENT: no such file", "The node command was not found"] { #expect(!isQuotaProblem(m), "\(m)") }
    }

    // MARK: Starting threads

    @Test("M13 starts keep today's arguments without a pick and take the pick's model and effort with one") func starts() throws {
        let setup = HelperSetup(t3ctl: "/t3/t3ctl", repos: ["acme/garden": .init(project: "garden-proj", folder: nil)])
        func value(_ a: [String], _ flag: String) -> String? { a.firstIndex(of: flag).map { a[$0 + 1] } }
        // Without a pick: exactly as before.
        #expect(helperStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p") == helperStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", pick: nil))
        #expect(helperStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p") == ["/t3/t3ctl", "new", "--project", "garden-proj", "--title", "Cherry Flow CF-1 question", "--provider", "claudeAgent", "--model", "claude-sonnet-5-5", "--prompt-file", "/p"])
        #expect(briefStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p") == ["/t3/t3ctl", "new", "--project", "garden-proj", "--title", "Cherry Flow CF-1 brief", "--provider", "claudeAgent", "--model", "claude-haiku-5-5", "--effort", "low", "--prompt-file", "/p"])
        #expect(featureStart(setup, role: .refuter, repo: "acme/garden", title: "T", promptFile: "/p") == ["/t3/t3ctl", "new", "--project", "garden-proj", "--title", "Cherry Flow feature T refuter", "--provider", "claudeAgent", "--model", "claude-sonnet-5-5", "--prompt-file", "/p"])
        #expect(taskStart(setup, repo: "acme/garden", promptFile: "/p") == ["/t3/t3ctl", "new", "--project", "garden-proj", "--title", "Cherry Flow new task", "--provider", "claudeAgent", "--model", "claude-sonnet-5-5", "--prompt-file", "/p"])
        // With a pick.
        let h = try #require(helperStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", pick: pick("codex", "gpt-6.2-sol", .high)))
        #expect(value(h, "--provider") == "codex" && value(h, "--model") == "gpt-6.2-sol" && value(h, "--effort") == "high" && h.last == "/p" && value(h, "--title") == "Cherry Flow CF-1 question")
        let b = try #require(briefStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", pick: pick("claudeAgent", "sonnet", .medium)))
        #expect(value(b, "--model") == "claude-sonnet-5-5" && value(b, "--effort") == "medium")
        // The retry without effort drops the pick's effort too.
        let plain = try #require(briefStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", effort: nil, pick: pick("claudeAgent", "sonnet", .medium)))
        #expect(!plain.contains("--effort") && value(plain, "--model") == "claude-sonnet-5-5")
        let f = try #require(featureStart(setup, role: .interviewer, repo: "acme/garden", title: "T", promptFile: "/p", pick: pick("claudeAgent", "fable")))
        #expect(value(f, "--model") == "claude-fable-5-2" && !f.contains("--effort"))
        let t = try #require(taskStart(setup, repo: "acme/garden", promptFile: "/p", pick: neon))
        #expect(value(t, "--provider") == "antigravity" && value(t, "--model") == "gemini-4-neon")
        // Unknown repo: nil, with or without a pick.
        #expect(helperStart(setup, repo: "x/y", link: "A", promptFile: "/p", pick: opus) == nil && taskStart(setup, repo: "x/y", promptFile: "/p") == nil)
        #expect(FeatureRole.allCases.map(\.modelRole) == [.interviewer, .researcher, .planner, .refuter])
    }

    @Test("M14 the interviewer's budget: a setting replaces 4/7/10, none keeps them") func budget() {
        let p = interviewerPrompt(project: "Garden", description: "d", attachments: [], repos: [], history: "")
        #expect(p.contains("about 4 questions for a small feature") && p.contains("about 10 for a large one"))
        #expect(p == interviewerPrompt(project: "Garden", description: "d", attachments: [], repos: [], history: "", budget: nil))
        let set = interviewerPrompt(project: "Garden", description: "d", attachments: [], repos: [], history: "", budget: 5)
        #expect(set.contains("about 5 questions") && !set.contains("about 4 questions"))
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", attachments: [], at: noon)
        d.size = .large
        #expect(interviewerTurn(draft: d).contains("about 10 for a large feature"))
        #expect(interviewerTurn(draft: d, budget: 3).contains("about 3 for a large feature"))
    }

    // MARK: t3ctl models

    @Test("M15 the model list is read from JSON or from lines, and nil when it cannot be read") func modelList() {
        let array = #"[{"provider":"claudeAgent","model":"claude-opus-5-5"},{"provider":"claudeAgent","id":"claude-haiku-5-5"},{"provider":"codex","slug":"gpt-6.2-sol"}]"#
        #expect(parseModelList(array) == ["claudeAgent": ["claude-haiku-5-5", "claude-opus-5-5"], "codex": ["gpt-6.2-sol"]])
        #expect(parseModelList(#"{"models":[{"provider":"codex","model":"gpt-6.2-sol"}]}"#) == ["codex": ["gpt-6.2-sol"]])
        #expect(parseModelList(#"{"claudeAgent":["claude-opus-5-5"],"codex":[{"id":"gpt-6.2-sol"}]}"#) == ["claudeAgent": ["claude-opus-5-5"], "codex": ["gpt-6.2-sol"]])
        let lines = "note: 3 models\nprovider=claudeAgent  model=claude-opus-5-5  name=Opus\nprovider: codex model: gpt-6.2-sol\nprovider antigravity model gemini-4-neon\n"
        #expect(parseModelList(lines) == ["claudeAgent": ["claude-opus-5-5"], "codex": ["gpt-6.2-sol"], "antigravity": ["gemini-4-neon"]])
        for bad in ["", "error: unknown command models", "[]", "{}", "{\"x\":1}", "usage: t3ctl <command>"] { #expect(parseModelList(bad) == nil, "\(bad)") }
    }
}

// Review of part 2 (an independent reviewer's findings, 2026-12-11).
@Suite struct ModelRoutingReviewTests {
    private func at(_ m: Double) -> Date { noon.addingTimeInterval(m * 60) }

    @Test("M16 one role coming back never strands another on the fallback") func sharedDepletion() {
        var q = QuotaRouter(); let band = QuotaBand()
        q.markDepleted("claudeAgent", until: at(60))
        #expect(q.route(.planner, chain: [opus, sol], band: band, now: at(1)) == sol)
        #expect(q.route(.question, chain: [opus, sol], band: band, now: at(1)) == sol)
        #expect(q.route(.planner, chain: [opus, sol], band: band, now: at(61)) == opus)
        #expect(q.route(.question, chain: [opus, sol], band: band, now: at(62)) == opus)
        // A chain that runs out on its first pick leaves it at once, and so does a role already on that provider.
        var r = QuotaRouter()
        r.markDepleted("claudeAgent", until: at(30))
        #expect(r.route(.brief, chain: [opus, sol], band: band, now: at(0)) == sol)
        #expect(r.route(.digest, chain: [sol, opus], band: band, now: at(1)) == sol)
        r.markDepleted("codex", until: at(500))
        #expect(r.route(.digest, chain: [sol, opus], band: band, now: at(40)) == opus)
        #expect(r.route(.brief, chain: [opus, sol], band: band, now: at(41)) == opus)
    }

    @Test("M17 each chain keeps its own state: another project's chain for the same role changes nothing") func perChain() {
        let band = QuotaBand()
        func run(interleaved: Bool) -> [ModelPick?] {
            var q = QuotaRouter()
            return (0..<60).map { m in
                let a = q.route(.planner, chain: [opus, sol], left: ["claudeAgent": m.isMultiple(of: 2) ? 0.19 : 0.31, "codex": 0.9], band: band, now: at(Double(m)))
                if interleaved { _ = q.route(.planner, chain: [neon], band: band, now: at(Double(m))) }
                return a
            }
        }
        let alone = run(interleaved: false)
        #expect(run(interleaved: true) == alone)
        #expect(zip(alone, alone.dropFirst()).filter { $0 != $1 }.count <= 3) // at most one switch per cool-down
    }

    @Test("M18 always a pick of the chain, and never a spent one while a live one is there") func invariant() {
        let ps = [opus, sol, neon, sonnet]
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var q = QuotaRouter(); var band = QuotaBand(); band.coolDownMinutes = Int.random(in: 0...3, using: &rng)
            var now = 0.0
            for _ in 0..<40 {
                let chain = Array(ps.shuffled(using: &rng).prefix(Int.random(in: 0...3, using: &rng)))
                now += Double.random(in: -5...20, using: &rng) // the clock may go backwards
                if Bool.random(using: &rng) { q.markDepleted(ps.randomElement(using: &rng)!.provider, until: at(now + Double.random(in: -10...30, using: &rng))) }
                var left: [String: Double] = [:]
                for p in ["claudeAgent", "codex", "antigravity"] where Bool.random(using: &rng) { left[p] = Double.random(in: 0...1, using: &rng) }
                let r = q.route(.question, chain: chain, left: left, band: band, now: at(now))
                guard let r else { #expect(chain.isEmpty); continue }
                #expect(chain.contains(r))
                if q.depleted(r.provider, now: at(now)) { #expect(!chain.contains { !q.depleted($0.provider, now: at(now)) }) }
            }
        }
    }

    @Test("M19 a repo's builder with a project's verifier on one provider is refused, and the other way round") func repoTimesProject() {
        var s = AppSettings()
        s.models[.builder] = sol; s.models[.verifier] = neon
        var r = RepoSettings(); r.models = ["builder": opus]; s.repos["acme/garden"] = r
        var p = ProjectStep9(); p.models = ["verifier": sonnet]
        #expect(modelSettingsProblems(s, projects: ["Garden": p], known: nil).contains { $0.contains("acme/garden") && $0.contains("Garden") })
        var s2 = AppSettings()
        var r2 = RepoSettings(); r2.models = ["verifier": sol]; s2.repos["acme/garden"] = r2
        var p2 = ProjectStep9(); p2.models = ["builder": pick("codex", "gpt-6.2-sol")]
        #expect(!modelSettingsProblems(s2, projects: ["Garden": p2], known: nil).isEmpty)
    }

    @Test("M20 context, token, size, turn and time limits are not quota") func notQuota() {
        for m in ["Error: prompt is too long: context limit exceeded", "maximum token limit exceeded", "Request size limit exceeded", "turn limit reached",
                  "file size limit exceeded", "time limit reached", "thread 4290 not found", "an accurate limit"] {
            #expect(!isQuotaProblem(m), "\(m)")
        }
        for m in ["You've hit your limit · resets 5pm", "Out of credits", "RESOURCE EXHAUSTED"] { #expect(isQuotaProblem(m), "\(m)") }
    }

    @Test("M21 a fallback on a provider the chain already uses is refused") func sameProvider() {
        var s = AppSettings()
        s.models.fallback["planner"] = [sonnet] // the planner is on Opus, also claudeAgent
        #expect(modelSettingsProblems(s, projects: [:], known: nil).contains { $0.contains("planner") && $0.contains("claudeAgent") })
        s.models.fallback["planner"] = [sol, pick("codex", "gpt-6.1")]
        #expect(modelSettingsProblems(s, projects: [:], known: nil).contains { $0.contains("codex") })
        s.models.fallback["planner"] = [sol]
        #expect(modelSettingsProblems(s, projects: [:], known: nil).isEmpty)
        var p = ProjectStep9(); p.models = ["planner": pick("codex", "gpt-6.2-sol")]
        #expect(modelSettingsProblems(s, projects: ["Garden": p], known: nil).contains { $0.contains("Garden") })
    }

    @Test("M22 only models set in Settings are checked, and only on providers the list names") func onlyChosen() {
        let partial: [String: [String]] = ["claudeAgent": ["claude-opus-5-5", "claude-sonnet-5-5"], "codex": ["gpt-6.2-sol"]]
        #expect(modelSettingsProblems(AppSettings(), projects: [:], known: partial).isEmpty) // the brief's default Haiku is not checked
        #expect(modelSettingsProblems(AppSettings(), projects: [:], known: ["codex": ["gpt-6.2-sol"]]).isEmpty)
        var s = AppSettings(); s.models[.brief] = pick("claudeAgent", "haiku", .medium)
        #expect(modelSettingsProblems(s, projects: [:], known: partial).count == 1)
        var e = ProjectStep9(); e.models = [:]
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": e], known: partial).isEmpty)
        var n = AppSettings(); n.quota.down = .nan
        #expect(modelSettingsProblems(n, projects: [:], known: nil).count == 1)
    }

    @Test("M23 two projects of one business: graphify off wins, the one set gives WIP and models, and a disagreement is refused") func oneBusiness() {
        var garden = ProjectStep9(); garden.graphify = false; garden.models = ["builder": sol]
        var gardens = ProjectStep9(); gardens.wip = 2
        let businesses: Set<String> = ["garden"]
        let of = { (p: String) in dispatcherBusiness(project: p, businesses: businesses) }
        let o = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": garden, "Gardens": gardens], vaultFolders: [:], businessOf: of)
        #expect(o.graphify == ["garden": false] && o.wip == ["garden": 2] && o.businessModels == ["garden": ["builder": ResolvedPick(provider: "codex", model: "gpt-6.2-sol")]])
        let flipped = dispatcherOverrides(settings: AppSettings(), projects: ["Garden": gardens, "Gardens": garden], vaultFolders: [:], businessOf: of)
        #expect(flipped.graphify == ["garden": false])
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": garden, "Gardens": gardens], known: nil, businessOf: of).isEmpty)
        gardens.wip = 2; garden.wip = 3; gardens.models = ["builder": neon]
        let problems = modelSettingsProblems(AppSettings(), projects: ["Garden": garden, "Gardens": gardens], known: nil, businessOf: of)
        #expect(problems.contains { $0.contains("Garden and Gardens both feed the garden dispatcher business") && $0.contains("WIP") })
        #expect(problems.contains { $0.contains("builder") })
        // Without the businesses, nothing to compare.
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": garden, "Gardens": gardens], known: nil).isEmpty)
    }

    @Test("M24 Settings' defaults start every helper exactly as before step 9") func defaultsUnchanged() {
        let setup = HelperSetup(t3ctl: "/t3/t3ctl", repos: ["acme/garden": .init(project: "gp", folder: nil)])
        var q = QuotaRouter(); let s = AppSettings()
        func p(_ role: ModelRole) -> ModelPick? { q.route(role, chain: modelChain(role, settings: s, project: ProjectStep9(), repo: "acme/garden"), band: s.quota, now: noon) }
        for role in FeatureRole.allCases {
            #expect(featureStart(setup, role: role, repo: "acme/garden", title: "T", promptFile: "/p", pick: p(role.modelRole)) == featureStart(setup, role: role, repo: "acme/garden", title: "T", promptFile: "/p"))
        }
        #expect(helperStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", pick: p(.question)) == helperStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p"))
        #expect(briefStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", pick: p(.brief)) == briefStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p"))
        #expect(briefStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", effort: nil, pick: p(.brief)) == briefStart(setup, repo: "acme/garden", link: "CF-1", promptFile: "/p", effort: nil))
        #expect(taskStart(setup, repo: "acme/garden", promptFile: "/p", pick: p(.newTask)) == taskStart(setup, repo: "acme/garden", promptFile: "/p"))
    }
}

// Joins review of the merged step 9 (2026-12-11).
@Suite struct ModelRoutingJoinsTests {
    private let config: [String: [String: ModelPick]] = [
        "acme/garden": ["builder": pick("claudeAgent", "opus"), "verifier": pick("codex", "gpt-6.2-sol"), "decider": pick("claudeAgent", "opus")],
        "acme/kiln": ["builder": pick("claudeAgent", "sonnet"), "verifier": pick("codex", "gpt-6.2-sol")],
    ]

    @Test("M25 a pick left on config.json still counts: a global builder on config.json's verifier provider is refused") func configLayer() {
        var s = AppSettings()
        s.models[.builder] = sol
        #expect(modelSettingsProblems(s, projects: [:], known: nil).isEmpty) // without config.json, nothing to compare
        let problems = modelSettingsProblems(s, projects: [:], known: nil, configPicks: config)
        #expect(problems.contains { $0.contains("acme/garden") && $0.contains("the builder's provider") })
        #expect(problems.contains { $0.contains("acme/kiln") })
        // A project's verifier on config.json's builder provider.
        var p = ProjectStep9(); p.models = ["verifier": sonnet]
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": p], known: nil, configPicks: config).contains { $0.contains("Garden") && $0.contains("verifier") })
        // A repo's verifier on another provider fixes it for that repo only.
        var r = RepoSettings(); r.models = ["verifier": neon]; s.repos["acme/garden"] = r
        let fixed = modelSettingsProblems(s, projects: [:], known: nil, configPicks: config)
        #expect(!fixed.contains { $0.contains("acme/garden") } && fixed.contains { $0.contains("acme/kiln") })
        #expect(modelSettingsProblems(AppSettings(), projects: [:], known: nil, configPicks: config).isEmpty)
    }

    @Test("M26 a decider for a repo with no decider in config.json is refused") func noDecider() {
        var s = AppSettings()
        var r = RepoSettings(); r.models = ["decider": neon]; s.repos["acme/kiln"] = r
        #expect(modelSettingsProblems(s, projects: [:], known: nil, configPicks: config).contains { $0.contains("acme/kiln") && $0.contains("decider") })
        s.repos = ["acme/garden": r]
        #expect(modelSettingsProblems(s, projects: [:], known: nil, configPicks: config).isEmpty)
    }

    @Test("M27 repos config.json does not list are skipped") func unknownRepo() {
        var s = AppSettings()
        var r = RepoSettings(); r.models = ["builder": neon, "verifier": pick("antigravity", "gemini-4-neon"), "decider": sol]; s.repos["acme/gone"] = r
        #expect(!modelSettingsProblems(s, projects: [:], known: nil).isEmpty)
        #expect(modelSettingsProblems(s, projects: [:], known: nil, configPicks: config).isEmpty)
    }

    @Test("M28 efforts per provider, and an effort the provider lacks is refused") func effortsPerProvider() {
        #expect(efforts(for: "claudeAgent") == [.low, .medium, .high, .xhigh])
        #expect(efforts(for: "codex") == [.low, .medium, .high])
        #expect(efforts(for: "antigravity").isEmpty)
        var s = AppSettings()
        s.models[.planner] = pick("codex", "gpt-6.2-sol", .xhigh)
        #expect(modelSettingsProblems(s, projects: [:], known: nil).contains { $0.contains("xhigh") && $0.contains("codex") })
        s.models[.planner] = pick("codex", "gpt-6.2-sol", .high)
        #expect(modelSettingsProblems(s, projects: [:], known: nil).isEmpty)
        var p = ProjectStep9(); p.models = ["researcher": pick("antigravity", "gemini-4-neon", .low)]
        #expect(modelSettingsProblems(s, projects: ["Garden": p], known: nil).contains { $0.contains("antigravity") })
        s.models.fallback["planner"] = [pick("antigravity", "gemini-4-neon", .high)]
        #expect(modelSettingsProblems(s, projects: [:], known: nil).contains { $0.contains("antigravity") })
    }

    @Test("M29 two projects of one business must agree on graphify and on a chosen vault folder") func oneBusinessMore() {
        let of = { (p: String) in dispatcherBusiness(project: p, businesses: ["garden"]) }
        var a = ProjectStep9(), b = ProjectStep9()
        a.graphify = false
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": a, "Gardens": b], known: nil, businessOf: of).isEmpty)
        b.graphify = true
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": a, "Gardens": b], known: nil, businessOf: of).contains { $0.contains("graphify") })
        b.graphify = nil
        a.vaultPath = "/v/one"
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": a, "Gardens": b], known: nil, businessOf: of).isEmpty)
        b.vaultPath = "/v/two"
        #expect(modelSettingsProblems(AppSettings(), projects: ["Garden": a, "Gardens": b], known: nil, businessOf: of).contains { $0.contains("vault") })
        // The file: the chosen folder wins; otherwise the project named like the business.
        b.vaultPath = nil
        let o = dispatcherOverrides(settings: AppSettings(), projects: ["Gardens": a, "Garden": b], vaultFolders: ["Garden": "/v/default", "Gardens": "/v/one"], businessOf: of)
        #expect(o.vaults == ["garden": "/v/one"])
        let plain = dispatcherOverrides(settings: AppSettings(), projects: [:], vaultFolders: ["Garden": "/v/g", "Gardens": "/v/gs"], businessOf: of)
        #expect(plain.vaults == ["garden": "/v/g"] && plain.graphify.isEmpty)
    }
}

@Test("A clash that is config.json's own does not block saving Settings; one Settings makes does")
func configOwnClashDoesNotBlock() {
    let cp = ["acme/x": ["builder": ModelPick(provider: "codex", model: "gpt-6.2-sol"), "verifier": ModelPick(provider: "codex", model: "gpt-6.2-sol")]]
    #expect(modelSettingsProblems(AppSettings(), projects: [:], known: nil, configPicks: cp).isEmpty)
    var s = AppSettings(); s.models[.builder] = ModelPick(provider: "antigravity", model: "gemini-4-neon")
    let ok = ["acme/y": ["builder": ModelPick(provider: "antigravity", model: "gemini-4-neon"), "verifier": ModelPick(provider: "antigravity", model: "gemini-4-neon")]]
    #expect(!modelSettingsProblems(s, projects: [:], known: nil, configPicks: ok).isEmpty)
}

@Suite struct ReviewerFixesSettingTests {
    @Test("Step 11: the switch reaches the overrides file only when set, and old settings files still decode")
    func reviewerFixesKey() throws {
        var s = AppSettings()
        let none = dispatcherOverrides(settings: s, projects: [:], vaultFolders: [:]) { _ in nil }
        #expect(none.reviewerFixes == nil)
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        #expect(!(String(data: try enc.encode(none), encoding: .utf8) ?? "").contains("reviewerFixes"))
        s.reviewerFixes = true
        let on = dispatcherOverrides(settings: s, projects: [:], vaultFolders: [:]) { _ in nil }
        #expect(String(data: try enc.encode(on), encoding: .utf8)?.contains("\"reviewerFixes\":true") == true)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"repos": {}}"#.utf8))
        #expect(old.reviewerFixes == nil)
        let back = try JSONDecoder().decode(AppSettings.self, from: try JSONEncoder().encode(s))
        #expect(back.reviewerFixes == true)
    }
}
