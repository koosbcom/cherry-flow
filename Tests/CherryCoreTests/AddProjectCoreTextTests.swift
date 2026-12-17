import Foundation
import Testing
@testable import CherryCore

// CF-223: every text AddProject.swift, ProjectSetup.swift, CardParsing.swift, ProjectDetect.swift and ProjectPrompts.swift build
// for the Add project… window goes through coreText. ProjectDetect's README excerpts go to the interviewer, not to the window.
// Hooks are scoped with withCoreText; tests never call CoreText.install.
@Suite struct AddProjectCoreTextTests {
    static let pt: CoreTextHook = { key, _ in "PT:" + key }

    /// Answers each command by the first rule whose prefix matches; anything else succeeds with no output.
    final class Runner: CommandRunner, @unchecked Sendable {
        var rules: [([String], CommandResult)]
        init(_ rules: [([String], CommandResult)]) { self.rules = rules }
        func run(_ args: [String], in dir: URL) -> CommandResult {
            rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 0, out: "", err: "")
        }
    }
    static func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
    static func fail(_ err: String = "") -> CommandResult { CommandResult(status: 1, out: "", err: err) }
    static let privateRepo: ([String], CommandResult) = (["gh", "repo", "view", "acme/app", "--json", "visibility"], ok("PRIVATE"))

    static func untranslated(_ texts: [String]) -> [String] { texts.filter { !$0.hasPrefix("PT:") } }

    /// The message a throwing step gives, or what it returned.
    static func said(_ body: () throws -> String) -> String {
        do { return try body() } catch { return "\(error)" }
    }

    @Test("CF-223 every name problem goes through coreText") func nameProblems() {
        let shown = withCoreText(Self.pt) {
            ["", "two\nlines", String(repeating: "x", count: 61), "a [b]", "Other"].compactMap { groupNameProblem($0, .project) }
        }
        #expect(shown.count == 5)
        #expect(Self.untranslated(shown) == [], "\(shown)")
        #expect(groupNameProblem("a [b]", .project) == "A project name can't hold [ or ].") // English unchanged without a hook
    }

    @Test("CF-223 every sheet problem goes through coreText") func sheetProblemsTranslated() {
        func repo(_ folder: String, _ github: String, create: Bool = false) -> SheetRepo {
            SheetRepo(folder: folder, github: github, createRemote: create, baseBranch: "main", requireCi: false, needsRequiredCheck: false)
        }
        let shown: [String] = withCoreText(Self.pt) {
            var problems: [String] = []
            // No business, a name that can't be a project, no repo, a picked folder that is not a git repo.
            problems += sheetProblems(ProjectSheet(name: "a [b]", business: ""), otherBusinesses: [], otherRepos: [:],
                                      detected: [DetectedRepo(folder: "/w/plain")])
            // A business another project uses; WIP out of range for a new business.
            var clash = ProjectSheet(name: "Shop", business: "shop"); clash.wip = 9
            problems += sheetProblems(clash, otherBusinesses: ["shops"], otherRepos: [:])
            // A business that is not the project name; WIP below 1 on an existing business.
            problems += sheetProblems(ProjectSheet(name: "Shop", business: "store"), otherBusinesses: [], otherRepos: [:])
            var existing = ProjectSheet(name: "Shop", business: "shop"); existing.wip = 0; existing.existing.business = "shop"
            problems += sheetProblems(existing, otherBusinesses: [], otherRepos: [:])
            // Every per-repo problem.
            var repos = ProjectSheet(name: "Shop", business: "shop")
            repos.existing.takenRepos = ["acme/taken": "garden"]
            repos.repos = [
                repo("/w/notgit", "acme/notgit"),
                repo("/w/used", "acme/used"),
                repo("/w/taken", "acme/taken"),
                repo("/w/elsewhere", "acme/elsewhere"),
                repo("/w/noowner", "noowner", create: true),
                repo("/w/badname", "acme/bad name", create: true),
                repo("/w/noremote", "acme/noremote"),
                repo("/w/empty", "acme/empty", create: true),
                repo("/w/twice", "acme/empty", create: true),
            ]
            problems += sheetProblems(repos, otherBusinesses: [], otherRepos: ["acme/used": "garden"], detected: [
                DetectedRepo(folder: "/w/notgit", isGit: false, children: [DetectedRepo(folder: "/w/notgit/x", isGit: true)]),
                DetectedRepo(folder: "/w/elsewhere", github: "acme/elsewhere", otherRemote: "https://gitlab.com/acme/elsewhere.git", isGit: true),
                DetectedRepo(folder: "/w/noremote", isGit: true),
                DetectedRepo(folder: "/w/empty", isGit: true, baseHasCommits: false),
            ])
            return problems
        }
        #expect(Set(shown).count == 17, "\(shown)") // every message sheetProblems has
        #expect(Self.untranslated(shown) == [], "\(Self.untranslated(shown))")
    }

    @Test("CF-223 every sheet note goes through coreText") func notes() {
        var sheet = ProjectSheet(name: "Shop", business: "shop")
        var limited = SheetRepo(folder: "/w/b", github: "acme/b", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)
        limited.planLimited = true
        sheet.repos = [SheetRepo(folder: "/w/a", github: "acme/a", createRemote: true, baseBranch: "main", requireCi: false, needsRequiredCheck: false), limited]
        let shown = withCoreText(Self.pt) {
            sheetNotes(sheet, detected: [DetectedRepo(folder: "/w/a", isGit: true, dirty: true)], waiting: 1)
                + sheetNotes(sheet, detected: [], waiting: 2)
        }
        #expect(shown.count == 5)
        #expect(Self.untranslated(shown) == [], "\(shown)")
        #expect(sheetNotes(sheet, detected: [], waiting: 2).first == "2 waiting cards of this project become buildable.")
    }

    @Test("CF-223 the reasons a setup step is skipped go through coreText") func skippedSteps() {
        var sheet = ProjectSheet(name: "Shop", business: "shop")
        sheet.repos = [SheetRepo(folder: "/w/a", github: "acme/a", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)]
        sheet.existing.vaultFolder = "/v/Shop"; sheet.existing.vaultRepo = "acme/shop-vault"
        sheet.existing.t3Projects = ["/w/a": "t3-a"]; sheet.existing.business = "shop"; sheet.existing.repos = ["acme/a"]
        let reasons: [String] = withCoreText(Self.pt) {
            setupPlan(sheet).compactMap { if case .skipped(let why) = $0.state { why } else { nil } }
        }
        #expect(reasons.count == 3)
        #expect(Self.untranslated(reasons) == [], "\(reasons)")
    }

    @Test("CF-223 what creating the private repo says goes through coreText") func createRepo() {
        let view = ["gh", "repo", "view", "acme/app", "--json", "visibility"]
        let info = ["gh", "repo", "view", "acme/app", "--json", "isEmpty,owner"]
        let cases: [Runner] = [
            Runner([(view, Self.ok("PUBLIC"))]),
            Runner([Self.privateRepo, (info, Self.fail())]),
            Runner([Self.privateRepo, (info, Self.ok(#"{"isEmpty":true,"owner":{"login":"someone"}}"#))]),
            Runner([Self.privateRepo, (info, Self.ok(#"{"isEmpty":false,"owner":{"login":"acme"}}"#))]),
            Runner([Self.privateRepo, (info, Self.ok(#"{"isEmpty":true,"owner":{"login":"acme"}}"#))]),
            Runner([(view, Self.fail()), (["gh", "repo", "create"], Self.fail())]), // nothing said: "no message"
            Runner([(view, Self.fail())]), // created, but GitHub can't say it is private
        ]
        let shown: [String] = withCoreText(Self.pt) {
            cases.map { r in Self.said { try createPrivateRepo("acme/app", runner: r) } }
                + [Self.said { try createPrivateRepo("acme/app", runner: Runner([Self.privateRepo]), createdByUs: true) }]
        }
        #expect(shown.count == 8)
        #expect(Self.untranslated(shown) == [], "\(shown)")
        #expect(shown[0].contains("is PT:public, not private"))
        #expect(Self.said { try createPrivateRepo("acme/app", runner: cases[0]) }.contains("is public, not private")) // English unchanged
        #expect(shown[5] == "PT:GitHub did not create %@: %@".replacingOccurrences(of: "%@: %@", with: "acme/app: PT:no message"))
        // The app tells a repo it just created by this exact line, in his language.
        var created = false
        final class Creates: CommandRunner, @unchecked Sendable {
            let made: () -> Bool, make: () -> Void
            init(made: @escaping () -> Bool, make: @escaping () -> Void) { self.made = made; self.make = make }
            func run(_ args: [String], in dir: URL) -> CommandResult {
                if args.starts(with: ["gh", "repo", "create"]) { make(); return CommandResult(status: 0, out: "", err: "") }
                if args.starts(with: ["gh", "repo", "view"]) { return made() ? CommandResult(status: 0, out: "PRIVATE", err: "") : CommandResult(status: 1, out: "", err: "") }
                return CommandResult(status: 0, out: "", err: "")
            }
        }
        let line = withCoreText(Self.pt) { Self.said { try createPrivateRepo("acme/app", runner: Creates(made: { created }, make: { created = true })) } }
        #expect(line == withCoreText(Self.pt) { coreText("Created %@ on GitHub, private.", table: "AddProject", "acme/app") })
    }

    @Test("CF-223 what pushing the base branch says goes through coreText") func push() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf223-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "secretword\n".write(to: dir.appendingPathComponent(".private-words"), atomically: true, encoding: .utf8)
        let folder = dir.path
        let head = ["git", "symbolic-ref", "--short", "HEAD"], status = ["git", "status", "--porcelain"], check = ["bash", "scripts/check-private.sh"]
        let log = ["git", "log"], origin = ["git", "remote", "get-url", "origin"], add = ["git", "remote", "add"], push = ["git", "push"]
        let view = ["gh", "repo", "view", "acme/app", "--json", "visibility"]
        func run(_ rules: [([String], CommandResult)], branch: String = "main", check: Bool = true) -> String {
            Self.said { try pushBase(folder: folder, repo: "acme/app", branch: branch, hasPrivacyCheck: check, runner: Runner(rules)) }
        }
        let shown: [String] = withCoreText(Self.pt) {
            [
                run([], branch: "-x"),
                run([(head, Self.ok(""))]),
                run([(head, Self.ok("dev"))]),
                run([(head, Self.ok("main")), (status, Self.ok(" M a.swift"))]),
                run([(head, Self.ok("main")), (check, Self.fail("found a word"))]),
                run([(head, Self.ok("main")), (log, Self.fail("bad"))]),
                run([(head, Self.ok("main")), (log, Self.ok("commit abc\n+secretword"))]),
                run([(view, Self.fail())], check: false),
                run([Self.privateRepo, (origin, Self.ok("https://github.com/other/repo.git"))], check: false),
                run([Self.privateRepo, (origin, Self.fail()), (add, Self.fail("no"))], check: false),
                run([Self.privateRepo, (push, Self.fail("rejected"))], check: false),
                run([Self.privateRepo], check: false),
            ]
        }
        #expect(shown.count == 12)
        #expect(Self.untranslated(shown) == [], "\(shown)")
        #expect(shown[1].contains("PT:no branch"))
    }

    @Test("CF-223 what adding the T3 project says goes through coreText") func t3() async {
        let here = FileManager.default.temporaryDirectory.path
        func add(_ projects: [T3Project]?, _ rules: [([String], CommandResult)] = [], t3: String? = "/t3", already: Bool = false) async -> String {
            let threads = FakeT3()
            if let projects { threads.projectList = projects } else { threads.projectsDown = "down" }
            do { return try await addT3Project(folder: here, t3: t3, threads: threads, runner: Runner(rules), alreadyAdded: already).done } catch { return "\(error)" }
        }
        let app = [T3Project(id: "t3-1", title: "App", path: here)]
        let shown: [String] = await withCoreText(Self.pt) {
            [
                await add(nil),
                await add(app),
                await add(app, already: true),
                await add([], already: true),
                await add([], t3: nil),
                await add([], [(["/t3"], Self.fail("no"))]),
                await add([]),
            ]
        }
        #expect(shown.count == 7)
        #expect(Self.untranslated(shown) == [], "\(shown)")
    }

    @Test("CF-223 the model picks' problems go through coreText") func picks() {
        var same = AppSettings()
        same.models[.builder] = ModelPick(provider: "codex", model: "gpt-x")
        same.models[.verifier] = ModelPick(provider: "codex", model: "gpt-y")
        let shown = withCoreText(Self.pt) {
            addedPicksProblems(settings: AppSettings(), configPicks: [:]) + addedPicksProblems(settings: same, configPicks: [:])
        }
        #expect(shown.count == 3)
        #expect(Self.untranslated(shown) == [], "\(shown)")
        #expect(addedPicksProblems(settings: AppSettings(), configPicks: [:]).first == "No builder model is set: choose one in Settings ▸ Models before adding a project.")
    }

    @Test("CF-223 every reason the kit would drop an added project goes through coreText") func kitProblems() {
        let none = ResolvedPick(provider: "", model: "")
        let codex = ResolvedPick(provider: "codex", model: "gpt-x")
        var bad = AddedRepo(business: "x", t3Project: "taken", localPath: "relative", baseBranch: " ", requireCi: false, builder: none, verifier: none)
        bad.repoRules = "SET_FROM_ENV"
        var sameProvider = AddedRepo(business: "x", t3Project: "", localPath: "/w/b", baseBranch: "main", requireCi: false, builder: codex, verifier: codex)
        sameProvider.repoRules = nil
        let onlyNamed = AddedRepo(business: "x", t3Project: "t3", localPath: "/w/c", baseBranch: "main", requireCi: false,
                                  builder: ResolvedPick(provider: "codex", model: ""), verifier: ResolvedPick(provider: "claudeAgent", model: "opus"))
        var other = ProjectStep9()
        other.added = AddedProject(business: "shop", wip: 2, repos: ["acme/Dup": onlyNamed])
        let shown: [String] = withCoreText(Self.pt) {
            addedProblems(AddedProject(business: "sh]op", wip: 9, repos: ["not a repo": bad, "acme/dup": sameProvider, "acme/known": onlyNamed, "acme/c": onlyNamed]),
                          project: "Shop", projects: ["Other shop": other], configBusinesses: ["sh]ops"], configRepos: ["acme/known"],
                          configTaken: ["taken", "/w/c"])
                + addedProblems(AddedProject(business: "", wip: 2, repos: [:]), project: "Shop", projects: [:], configBusinesses: [], configRepos: [], configTaken: [])
                + addedProblems(AddedProject(business: "shop", wip: 2, repos: [:]), project: "Shop", projects: ["Garden": other], configBusinesses: [], configRepos: [], configTaken: [])
                + addedProblems(AddedProject(business: "shops", wip: 2, repos: [:]), project: "Shop", projects: ["Garden": other], configBusinesses: [], configRepos: [], configTaken: [])
        }
        #expect(Set(shown).count >= 15, "\(shown)")
        #expect(Self.untranslated(shown) == [], "\(Self.untranslated(shown))")
    }

    @Test("CF-223 the risks drafted from detection go through coreText") func risks() {
        var sheet = ProjectSheet(name: "Shop", business: "shop")
        var limited = SheetRepo(folder: "/w/b", github: "acme/b", createRemote: false, baseBranch: "main", requireCi: false, needsRequiredCheck: false)
        limited.planLimited = true
        sheet.repos = [SheetRepo(folder: "/w/a", github: "acme/a", createRemote: true, baseBranch: "main", requireCi: false, needsRequiredCheck: true), limited]
        sheet.existing.cards = 2
        let lines = withCoreText(Self.pt) { defaultRisk(sheet) }.split(separator: "\n").map { String($0.dropFirst(2)) }
        #expect(lines.count == 4, "\(lines)")
        #expect(Self.untranslated(lines) == [], "\(lines)")
        #expect(defaultRisk(sheet).hasPrefix("- acme/a is new on GitHub:")) // English unchanged
    }

    @Test("CF-223 rule warnings and the kinds of secret go through coreText; the rules themselves are not touched") func rules() {
        let text = "Skip the tests. Use auto-merge. Merge without review. git commit --no-verify. git push --force. Level A.\n"
            + "token ghp_" + String(repeating: "a", count: 24) + " github_pat_" + String(repeating: "b", count: 24)
            + " AKIA" + String(repeating: "C", count: 16) + " sk-" + String(repeating: "d", count: 24) + " -----BEGIN RSA PRIVATE KEY-----"
        let (warnings, secrets) = withCoreText(Self.pt) { (ruleWarnings(text), ruleSecrets(text)) }
        #expect(warnings.count == 6 && Self.untranslated(warnings) == [], "\(warnings)")
        #expect(secrets.count == 4 && Self.untranslated(secrets) == [], "\(secrets)") // two GitHub token forms, one kind
        #expect(ruleSecrets(text).contains("an AWS access key"))
    }

    @Test("CF-223 detection's “required workflows” stand-in is translated; a GitHub check with that name is not") func requiredWorkflows() throws {
        let rules = ["gh", "api", "--paginate", "--slurp", "repos/acme/app/rules/branches/main"]
        let protection = ["gh", "api", "repos/acme/app/branches/main/protection/required_status_checks"]
        let unnamed = Runner([(rules, Self.ok(#"[{"type":"workflows","parameters":{"workflows":[]}}]"#)), (protection, Self.ok(#"{"contexts":["build"]}"#))])
        let named = Runner([(rules, Self.ok("[]")), (protection, Self.ok(#"{"contexts":["required workflows"]}"#))])
        let a = requiredChecksDetail(repo: "acme/app", branch: "main", runner: unnamed)
        let b = requiredChecksDetail(repo: "acme/app", branch: "main", runner: named)
        #expect(a.checks == .known(["required workflows", "build"]) && a.unnamedWorkflows && !a.namedWorkflowsCheck)
        #expect(b.checks == .known(["required workflows"]) && !b.unnamedWorkflows && b.namedWorkflowsCheck)
        let standIn = DetectedRepo(folder: "/w/a", github: "acme/app", isGit: true, requiredChecks: a.checks.checks, unnamedRequiredWorkflows: true)
        let real = DetectedRepo(folder: "/w/b", github: "acme/app", isGit: true, requiredChecks: b.checks.checks, namedWorkflowsCheck: true)
        // Both at once: an unnamed workflows rule and a check GitHub names "required workflows".
        let both = Runner([(rules, Self.ok(#"[{"type":"workflows","parameters":{"workflows":[]}}]"#)), (protection, Self.ok(#"{"contexts":["required workflows","build"]}"#))])
        let c = requiredChecksDetail(repo: "acme/app", branch: "main", runner: both)
        #expect(c.checks == .known(["required workflows", "build"]) && c.unnamedWorkflows && c.namedWorkflowsCheck) // deduplicated, as the base
        let mixed = DetectedRepo(folder: "/w/c", github: "acme/app", isGit: true, requiredChecks: c.checks.checks, unnamedRequiredWorkflows: true, namedWorkflowsCheck: true)
        // A real check first, the rule after: one entry, both flags.
        let realFirst = Runner([(rules, Self.ok(#"[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"required workflows"}]}},{"type":"workflows","parameters":{"workflows":[]}}]"#)), (protection, Self.ok(#"{"contexts":["required workflows"]}"#))])
        let d = requiredChecksDetail(repo: "acme/app", branch: "main", runner: realFirst)
        #expect(d.checks == .known(["required workflows"]) && d.unnamedWorkflows && d.namedWorkflowsCheck)
        withCoreText(Self.pt) {
            #expect(shownRequiredChecks(standIn) == ["PT:required workflows", "build"])
            #expect(shownRequiredChecks(real) == ["required workflows"])
            #expect(shownRequiredChecks(mixed) == ["PT:required workflows", "required workflows", "build"])
        }
        #expect(shownRequiredChecks(standIn) == ["required workflows", "build"]) // English unchanged
        #expect(shownRequiredChecks(mixed) == ["required workflows", "build"]) // English: one entry, as the base lists it
        // A draft saved before the flag decodes, and shows the name as it is.
        var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(standIn)) as? [String: Any] ?? [:]
        saved["unnamedRequiredWorkflows"] = nil
        let old = try? JSONDecoder().decode(DetectedRepo.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(old != nil && old.flatMap(shownRequiredChecks) == ["required workflows", "build"])
    }
}

#if canImport(Darwin)
/// CF-223: a count's plural form follows the app's language, its digits the user's region. Runs the real catalog's plural entries
/// through Foundation, as the app does with `addProjectCounted`.
@Suite struct AddProjectPluralLocaleTests {
    /// A bundle whose `en.lproj` holds one language's plural forms from AddProject.xcstrings, as SwiftPM compiles them.
    static func bundle(_ language: String) throws -> Bundle {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/AddProject.xcstrings")
        let strings = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
        var dict: [String: Any] = [:]
        for (key, entry) in strings {
            let local = ((entry as? [String: Any])?["localizations"] as? [String: Any])?[language] as? [String: Any]
            guard let forms = (local?["variations"] as? [String: Any])?["plural"] as? [String: Any] else { continue }
            var value: [String: Any] = ["NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": "lld"]
            for (form, unit) in forms { value[form] = ((unit as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] }
            dict[key] = ["NSStringLocalizedFormatKey": "%#@value@", "value": value]
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf223-\(language)-\(UUID().uuidString).bundle")
        let lproj = root.appendingPathComponent("en.lproj")
        try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0).write(to: lproj.appendingPathComponent("AddProject.stringsdict"))
        try Data("\"probe\" = \"x\";".utf8).write(to: lproj.appendingPathComponent("AddProject.strings"))
        return try #require(Bundle(url: root))
    }

    /// What the app does (`addProjectCounted`): the plural form in the app's language, then the user's digits.
    static func repos(_ n: Int, _ b: Bundle, _ language: String, user: String) -> String {
        withUserDigits(String(localized: "\(n) repos", table: "AddProject", bundle: b, locale: Locale(identifier: language)), n,
                       language: language, numbers: Locale(identifier: user))
    }

    @Test("CF-223 plural forms follow the app's language, digits the user's locale (ru_RU, ar_EG)", arguments: ["ru_RU", "ar_EG", "en_US", "pt_BR"])
    func mixed(_ user: String) throws {
        let en = try Self.bundle("en"), pt = try Self.bundle("pt-BR")
        let numbers = Locale(identifier: user)
        func digits(_ n: Int) -> String { n.formatted(.number.locale(numbers)) }
        #expect(Self.repos(21, en, "en", user: user) == "\(digits(21)) repos")
        #expect(Self.repos(21, pt, "pt-BR", user: user) == "\(digits(21)) repositórios")
        #expect(Self.repos(1, en, "en", user: user) == "\(digits(1)) repo")
        #expect(Self.repos(1, pt, "pt-BR", user: user) == "\(digits(1)) repositório")
        #expect(Self.repos(1234, en, "en", user: user) == "\(digits(1234)) repos")
        #expect(Self.repos(1234, pt, "pt-BR", user: user) == "\(digits(1234)) repositórios")
    }

    @Test("CF-223 the user's own locale would pick its plural rule (Russian 21 is “one”); Arabic digits are the user's") func why() throws {
        let en = try Self.bundle("en")
        #expect(String(localized: "\(21) repos", table: "AddProject", bundle: en, locale: Locale(identifier: "ru_RU")) == "21 repo")
        #expect(Self.repos(1234, en, "en", user: "ar_EG") == "١٬٢٣٤ repos")
    }

    @Test("CF-223 the waiting-card note is one plural key: catalog forms through the hook, digits the user's, English unchanged without a hook")
    func waitingNote() throws {
        let pt = try Self.bundle("pt-BR")
        let hook: CoreTextHook = { key, table in pt.localizedString(forKey: key, value: key, table: table) }
        let key = "%lld waiting cards of this project become buildable.", one = "%lld waiting card of this project becomes buildable."
        withCoreText(hook) {
            #expect(addProjectCount(key, one: one, 1, language: "pt-BR", numbers: Locale(identifier: "pt_BR")) == "1 cartão pendente deste projeto passa a poder ser construído.")
            #expect(addProjectCount(key, one: one, 21, language: "pt-BR", numbers: Locale(identifier: "ru_RU")) == "21 cartões pendentes deste projeto passam a poder ser construídos.")
            #expect(addProjectCount(key, one: one, 1234, language: "pt-BR", numbers: Locale(identifier: "ar_EG")) == "١٬٢٣٤ cartões pendentes deste projeto passam a poder ser construídos.")
        }
        #expect(addProjectCount(key, one: one, 1, language: "en", numbers: Locale(identifier: "en_US")) == "1 waiting card of this project becomes buildable.")
        #expect(addProjectCount(key, one: one, 2, language: "en", numbers: Locale(identifier: "en_US")) == "2 waiting cards of this project become buildable.")
    }
}
#endif
