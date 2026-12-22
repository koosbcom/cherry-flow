import Foundation
import Testing
@testable import CherryCore

// CF-229: the four scenarios of "Cherry Flow in Brazilian Portuguese (PT-BR)", checked end to end on the merged branch.
// S1 the app is all pt-BR, S2 English is as before, S3 the interviewers write pt-BR, S4 the planner writes pt-BR and old
// cards and notes stay English. Everything here reads sources, catalogs and fixtures, so it runs on Linux too.
// Zero counts are not checked word for word (decider, 2026-12-12): only that they have a pt-BR value and an English one.

/// The CherryCore files whose text a person reads, by the table they translate into (from the D3–D10 cards).
let userVisibleCoreFiles: [String: [String]] = [
    "Shell": ["BoardSnapshot"],
    "Deliverables": ["Deliverables"],
    "Decisions": ["Decisions", "Answering", "AnswerSender", "DecisionBrief", "FailedReview", "ReviewLoop", "DecisionTalk", "Helper"],
    "Settings": ["VaultRelocate", "VaultSync", "ModelRouting"],
    "Alerts": ["Watcher", "Nudges"],
    "AddProject": ["AddProject", "ProjectSetup", "CardParsing", "ProjectDetect", "ProjectPrompts"],
    "Feature": ["FeatureStart", "FeatureProgress", "Stages", "FeaturePlanChecks"],
].mapValues { $0.map { "Sources/CherryCore/\($0).swift" } }

/// The invented board `--sample` opens. Its card titles, comments and decisions stand in for the user's own cards and agents'
/// words, so its sentences are listed in their own allowlist, `machine-read/SampleBoard.txt`, which exempts nothing elsewhere.
let sampleData = "Sources/CherryFlow/SampleBoard.swift"

/// Keys whose English deliberately differs from the key, with why. Everything else reads in English exactly as its key.
let englishNotKey: [String: (english: String, why: String)] = [
    "probe": ("English", "--l10n-probe prints the language's own name"),
    "%lld findings: %lld of them settled, %lld open": ("%2$lld of %1$lld findings settled, %3$lld open",
        "CF-219 put the count first so pt-BR can agree with it; English reads as it did before"),
]

/// A coreText hook built from the app's catalogs for one language, as the app's own hook reads them: the plain value, else
/// the plural `other` form, else the key.
func catalogHook(_ language: String) throws -> CoreTextHook {
    var map: [String: [String: String]] = [:]
    for (table, strings) in try catalogStrings() {
        for (key, entry) in strings {
            let local = ((entry as? [String: Any])?["localizations"] as? [String: Any])?[language] as? [String: Any]
            let plural = (local?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            if let v = plainValue(entry, language) ?? ((plural?["other"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String {
                map[table, default: [:]][key] = v
            }
        }
    }
    let frozen = map
    return { key, table in frozen[table]?[key] ?? key }
}

/// Every table's machine-read allowlist together, for the app's files: a string listed with a reason in any table is text
/// written for machines. The test fixture and the sample board's own list are left out.
func allMachineRead() throws -> Set<String> {
    let dir = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read")
    return try FileManager.default.contentsOfDirectory(atPath: dir.path)
        .filter { $0.hasSuffix(".txt") && !["LocalizationFixture.txt", "SampleBoard.txt"].contains($0) }
        .reduce(into: Set<String>()) { $0.formUnion(machineReadStrings(String($1.dropLast(4)))) }
}

/// Every English `stringUnit` of a catalog entry by its path through the variations: `-` for a plain value, `plural.one` …
func englishVariants(_ entry: Any?) -> [String: String] {
    var out: [String: String] = [:]
    func walk(_ node: Any?, _ path: [String]) {
        guard let o = node as? [String: Any] else { return }
        if let unit = o["stringUnit"] as? [String: Any], let v = unit["value"] as? String { out[path.isEmpty ? "-" : path.joined(separator: ".")] = v; return }
        for (k, v) in o { walk(v, k == "variations" ? path : path + [k]) }
    }
    walk(((entry as? [String: Any])?["localizations"] as? [String: Any])?["en"], [])
    return out
}

/// The keys and tables a coreText hook was asked for.
final class AskedKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: Set<String> = []
    private(set) var all: [(key: String, table: String)] = []
    func add(_ key: String, _ table: String) {
        lock.lock(); defer { lock.unlock() }
        if seen.insert(table + "\u{1}" + key).inserted { all.append((key, table)) }
    }
}

/// The `.swift` files under a source folder, relative to the package root.
func swiftFiles(_ folder: String) -> [String] {
    let paths = (try? FileManager.default.subpathsOfDirectory(atPath: packageRoot.appendingPathComponent(folder).path)) ?? []
    return paths.filter { $0.hasSuffix(".swift") }.map { folder + "/" + $0 }.sorted()
}

/// One catalog's `strings`, keyed by table name.
func catalogStrings() throws -> [String: [String: Any]] {
    try catalogFiles().reduce(into: [:]) { out, url in
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        out[url.deletingPathExtension().lastPathComponent] = root?["strings"] as? [String: Any] ?? [:]
    }
}

/// The plain value of one language of a catalog entry, or nil when it has none or only variations.
func plainValue(_ entry: Any?, _ language: String) -> String? {
    let local = ((entry as? [String: Any])?["localizations"] as? [String: Any])?[language] as? [String: Any]
    return (local?["stringUnit"] as? [String: Any])?["value"] as? String
}

/// Every `stringUnit` value of one language of a catalog entry, plain and variations alike.
func allValues(_ entry: Any?, _ language: String) -> [String] {
    func walk(_ node: Any?) -> [String] {
        guard let o = node as? [String: Any] else { return [] }
        if let unit = o["stringUnit"] as? [String: Any], let v = unit["value"] as? String { return [v] }
        return o.values.flatMap(walk)
    }
    return walk(((entry as? [String: Any])?["localizations"] as? [String: Any])?[language])
}

/// The keys CherryCore passes to its translating calls as a plain literal: `coreText`, `countText`, `settingsText`,
/// `addProjectCount`, and `VaultRelocateError.message`, whose key `settingsText` translates when the error is shown.
func coreKeys(in files: [String], calls: Set<String> = ["coreText", "countText", "settingsText", "addProjectCount", "message"]) throws -> [(file: String, key: String)] {
    try files.flatMap { file in
        sourceLiterals(try sourceLines(file))
            .filter { calls.contains($0.call ?? "") && $0.argument == 0 && $0.label == nil && $0.complete }
            .map { (file, unescaped($0.text)) }
    }
}

/// A Swift literal's text as the program sees it: `\n`, `\t`, `\"`, `\'` and `\\` decoded. Interpolations stay as written.
func unescaped(_ text: String) -> String {
    var out = "", escape = false
    for ch in text {
        if escape {
            switch ch {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "\"", "'", "\\": out.append(ch)
            default: out.append("\\"); out.append(ch)
            }
            escape = false
        } else if ch == "\\" { escape = true } else { out.append(ch) }
    }
    return out
}

/// Every kind of alert the watcher sends, in a fixed order: one decision, many decisions, an access list, a stuck task, the
/// dispatcher crashing, failing and silent, and a full disk. Built in whatever language the current coreText hook gives.
func watcherAlerts() -> [Alert] {
    func at(_ seconds: Double) -> Date { noon.addingTimeInterval(seconds) }
    func questions(_ links: [String]) -> [Alert] {
        var w = Watcher()
        _ = w.look(Sighting(now: noon, awakeSince: ago(60), dispatcher: DispatcherData(cards: [:], readiness: [:]), stateSaved: noon))
        let data = DispatcherData(cards: Dictionary(uniqueKeysWithValues: links.map { ("id-\($0)", CardState(shortLink: $0, phase: .asking, phaseAt: at(5), askAt: at(5))) }), readiness: [:])
        _ = w.look(Sighting(now: at(10), awakeSince: ago(60), dispatcher: data, stateSaved: at(10)))
        return w.look(Sighting(now: at(120), awakeSince: ago(60), dispatcher: data, stateSaved: at(120))).show
    }
    var out = questions(["A"]) + questions(["A", "B", "C", "D"])

    let empty = DispatcherData(cards: [:], readiness: [:])
    let needs = [TrelloList(name: "Needs Sergio", cards: [card("X", "[Storefront] Task X")])]
    func board(_ comments: [String: [TrelloComment]]) -> BoardSnapshot { buildSnapshot(trello: needs, dispatcher: empty, t3: nil, comments: comments, now: at(300)) }
    var w = Watcher()
    _ = w.look(Sighting(now: at(300), awakeSince: ago(60), dispatcher: empty, stateSaved: at(300), board: board([:])))
    let ask = "these cards wait in To Do for access that does not exist on this Mac yet:\n- A task: a key"
    out += w.look(Sighting(now: at(300), awakeSince: ago(60), dispatcher: empty, stateSaved: at(300),
                           board: board(["id-X": [TrelloComment(at: at(299), text: "Dispatcher | Sergio ask: \(ask)")]]))).show

    let building = [TrelloList(name: "Building", cards: [card("NEW", "[Storefront] Slow one")])]
    let start = DispatcherData(cards: ["id-NEW": CardState(shortLink: "NEW", phase: .building, phaseAt: ago(20), builder: "t-NEW")], readiness: [:])
    let t3 = T3Activity([T3Thread(id: "t-NEW", updatedAt: ago(20), active: true)])
    var s = Watcher()
    _ = s.look(Sighting(now: noon, awakeSince: ago(600), dispatcher: start, stateSaved: noon, board: buildSnapshot(trello: building, dispatcher: start, t3: t3, comments: [:], now: noon)))
    out += s.look(Sighting(now: at(660), awakeSince: ago(600), dispatcher: start, stateSaved: at(660),
                           board: buildSnapshot(trello: building, dispatcher: start, t3: t3, comments: [:], now: at(660)))).show

    func fault(_ minutes: Double, fatal: Bool) -> DispatcherFault { DispatcherFault(at: ago(minutes), message: "fetch failed", fatal: fatal) }
    for (faults, saved) in [((1...3).map { fault(Double($0), fatal: true) }, noon), ((1...10).map { fault(Double($0) / 2, fatal: false) }, noon), ([], ago(5))] {
        var d = Watcher()
        out += d.look(Sighting(now: noon, awakeSince: ago(60), stateSaved: saved, faults: faults)).show
    }
    var disk = Watcher()
    out += disk.look(Sighting(now: noon, awakeSince: ago(60), stateSaved: noon, freeBytes: 5_000_000_000)).show
    return out
}

/// The `## Goal` line of each card in `ptbr/planner-reply.txt`, as the planner wrote it.
let ptBRGoals = [
    "D1": "O carrinho sobrevive a um reinício do app.",
    "D2": "O app mostra o carrinho que o servidor guardou.",
    "D3": "Cada cenário vira um teste de ponta a ponta.",
    "D4": "O carrinho salvo chega à produção.",
]

private func fixture(_ path: String) throws -> String {
    try String(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/\(path)"), encoding: .utf8)
}

@Suite struct PTBRScenarioTests {
    @Test("S1 Cherry Flow in Português (Brasil): every screen, menu, Settings section and notification has pt-BR text")
    func s1() throws {
        let machine = try allMachineRead()
        #expect(machine.count > 0)

        // Every file of the app: no SwiftUI literal misses its bundle, and no English sentence goes untranslated.
        let app = swiftFiles("Sources/CherryFlow")
        #expect(app.count >= 20 && app.contains(sampleData), "\(app)")
        var unlocalized: [String] = [], untranslated: [String] = []
        for file in app {
            let lines = try sourceLines(file)
            unlocalized += unlocalizedLiterals(in: lines).map { "\(file): \($0)" }
            let allowed = file == sampleData ? machineReadStrings("SampleBoard") : machine
            untranslated += untranslatedSentences(in: lines, allow: "None").filter { !allowed.contains($0) }.map { "\(file): \($0)" }
        }
        #expect(unlocalized == [])
        #expect(untranslated == [])

        // Every table is translated, and carries the probe the smoke script reads.
        let tables = try catalogStrings()
        #expect(Set(tables.keys).isSuperset(of: ["Common", "Shell", "Deliverables", "Decisions", "Settings", "Alerts", "AddProject", "Feature", "AppMessages"]))
        for url in catalogFiles() {
            #expect(catalogProblems(try Data(contentsOf: url)) == [], "\(url.lastPathComponent)")
        }
        for (table, strings) in tables { #expect(strings["probe"] != nil, "\(table) has no probe key") }

        // Every key CherryCore translates is in some table.
        let allKeys = tables.values.reduce(into: Set<String>()) { $0.formUnion($1.keys) }
        let used = try coreKeys(in: swiftFiles("Sources/CherryCore"))
        #expect(used.count > 100)
        #expect(used.filter { !allKeys.contains($0.key) }.map { "\($0.file): \($0.key)" } == [])

        // The user-visible core files: each English sentence is a coreText key or listed, with a reason, in its own table's
        // machine-read list. A literal kept in a variable and translated later (`coreText(text, table:)`) passes as a key of
        // its table; the keys asked for that way are checked below.
        var coreUntranslated: [String] = []
        for (table, files) in userVisibleCoreFiles {
            let keys = Set(tables[table]?.keys.map { $0 } ?? []), listed = machineReadStrings(table)
            for file in files {
                coreUntranslated += untranslatedSentences(in: try sourceLines(file), allow: "None")
                    .filter { !listed.contains($0) && !keys.contains(unescaped($0)) }.map { "\(file): \($0)" }
            }
        }
        #expect(coreUntranslated == [])

        // Keys that reach coreText through a variable: run the code that builds them and check every key it asks for.
        let pt = try catalogHook("pt-BR"), asked = AskedKeys()
        let vaultMessages = try coreKeys(in: ["Sources/CherryCore/VaultSync.swift"], calls: ["message"]).map(\.key)
        #expect(vaultMessages.count >= 5)
        withCoreText({ key, table in asked.add(key, table); return pt(key, table) }) {
            // A vault problem is kept as its key and shown later, as an error or as a saved problem.
            for key in vaultMessages {
                _ = VaultRelocateError.message(key, ["a", "b", "c"]).description
                _ = VaultProblem.message(key: key, args: ["a", "b", "c"]).text
            }
            _ = ListKind.allCases.map(\.title) + [notPickedUp] + DeliverableStatus.allCases.map(\.shown)
            let phases: [Phase?] = [.starting, .building, .ci, .verifying, .deciding, .waiting, .asking, .approval, .done, .stopped, nil]
            for p in phases { for l in ListKind.allCases { _ = taskStatus(p, in: l) } }
            _ = watcherAlerts()
            // Stage lines: default environment names, a stage dropped in the interview, none chosen, and nothing off.
            _ = shownStagesText([StageChoice(kind: .local, on: true), StageChoice(kind: .dev, on: true, environment: "dev", defaultEnvironment: true),
                                 StageChoice(kind: .prod, on: false, reason: "Dropped in the interview: later", environment: "production",
                                             defaultEnvironment: true, droppedInInterview: true)])
            _ = shownStagesText([StageChoice(kind: .local, on: false), StageChoice(kind: .prod, on: true, environment: "production", defaultEnvironment: true)])
            _ = shownStagesText([StageChoice(kind: .local, on: false)])
            _ = shownStagesText([StageChoice(kind: .local, on: true)])
        }
        // Each default stage label was asked for in the Feature table, so a key deleted from it fails above.
        for key in ["production", "none", "Dropped in the interview: %@", "%@", "%@ · off: %@"] {
            #expect(asked.all.contains { $0.key == key && $0.table == "Feature" }, "Feature: \(key) was not asked for")
        }
        #expect(asked.all.count > 40)
        let settingsAsked = asked.all.filter { $0.table == "Settings" && vaultMessages.contains($0.key) }
        #expect(Set(settingsAsked.map(\.key)).count >= 5 && Set(settingsAsked.map(\.key)) == Set(vaultMessages))
        // Counts Add project builds: each key is in the AddProject table with a pt-BR value.
        let counts = try coreKeys(in: swiftFiles("Sources/CherryCore"), calls: ["addProjectCount"]).map(\.key)
        #expect(!counts.isEmpty)
        for key in counts {
            let values = allValues(tables["AddProject"]?[key], "pt-BR")
            #expect(!values.isEmpty && values.allSatisfy { !$0.isEmpty }, "AddProject: \(key)")
        }
        #expect(asked.all.filter { allValues(tables[$0.table]?[$0.key], "pt-BR").isEmpty }.map { "\($0.table): \($0.key)" } == [])

        // Every notification the watcher builds reads in pt-BR: what Cherry Flow wrote differs from English. An access alert's
        // body is the board's own words and a stuck task's title is its name, so only the other part of those is compared.
        let english = watcherAlerts(), shown = withCoreText(pt) { watcherAlerts() }
        #expect(english.count == 8 && shown.count == english.count)
        for (e, p) in zip(english, shown) {
            if e.kind != .stuck { #expect(p.title != e.title, "\(e.title)") }
            if !e.id.hasPrefix("access") { #expect(p.body != e.body, "\(e.body)") }
        }
        let alerts = try #require(tables["Alerts"])
        let templates = try coreKeys(in: ["Sources/CherryCore/Watcher.swift"]).map(\.key)
        #expect(templates.count >= 8)
        for key in templates {
            let pt = allValues(alerts[key], "pt-BR")
            #expect(!pt.isEmpty && pt.allSatisfy { !$0.isEmpty }, "\(key) has no pt-BR value")
        }
    }

    @Test("S2 Cherry Flow back in English: every English text, prompt and note is as it was")
    func s2() throws {
        // Every en value is its key, the English the code was written with, except the few listed with a reason.
        var differs: [String] = []
        for (table, strings) in try catalogStrings() {
            for (key, entry) in strings {
                let local = ((entry as? [String: Any])?["localizations"] as? [String: Any])?["en"] as? [String: Any]
                let plural = (local?["variations"] as? [String: Any])?["plural"] as? [String: Any]
                guard let english = plainValue(entry, "en") ?? ((plural?["other"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
                else { continue } // no en entry: the key is shown as is
                if english != (englishNotKey[key]?.english ?? key) { differs.append("\(table): \(key) → \(english)") }
            }
        }
        #expect(differs == [])

        // Every English variant, singular and zero forms included, is as it was: compared with a golden copy of the catalogs.
        let golden = try JSONSerialization.jsonObject(with: Data(fixture("catalog-en.json").utf8)) as? [String: [String: [String: String]]] ?? [:]
        var now: [String: [String: [String: String]]] = [:]
        for (table, strings) in try catalogStrings() {
            for (key, entry) in strings {
                let variants = englishVariants(entry)
                if !variants.isEmpty { now[table, default: [:]][key] = variants }
            }
        }
        #expect(golden.count == 24) // CF-276 added SinglePR, CF-277 SinglePRSync, CF-279 SinglePRRollout, CF-287 SendBack, CF-299 Credentials, CF-312 MarkDelivered, CF-325 AutoMerge, CF-371 Update, CF-405 ProjectRules, CF-422 AddRepo, CF-504 CardRelations, CF-521 ProjectGitHubRepos, CF-520 GitHubRepos, CF-522 TaskClone, CF-527 SessionClones
        for table in Set(golden.keys).union(now.keys).sorted() {
            let g = golden[table] ?? [:], n = now[table] ?? [:]
            let changed = Set(g.keys).union(n.keys).filter { g[$0] != n[$0] }.sorted()
            #expect(changed == [], "\(table): \(changed.map { "\($0): \(g[$0] ?? [:]) → \(n[$0] ?? [:])" })")
        }
        let hook = try catalogHook("en")
        for (key, kept) in englishNotKey where key != "probe" { #expect(hook(key, "Shell") == kept.english) }

        // The English prompts are byte-identical to their golden copies, from an English draft or one saved before languages.
        let prompts = PromptSamples.prompts(.en)
        #expect(prompts.count == 13)
        for p in prompts {
            let golden = try Data(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/prompts-en/\(p.name).txt"))
            #expect(Array(p.text.utf8) == Array(golden), "\(p.name) changed in English")
        }
        let old = FeatureDraft(id: "draft-1", project: "Shop", description: "Keep the cart", at: noon)
        #expect(old.language == nil && old.outputLanguage == .en)
        #expect(interviewerPrompt(project: "Shop", description: "Keep the cart", attachments: [], repos: [], history: "", stages: PromptSamples.staged,
                                  language: old.outputLanguage) == (try fixture("prompts-en/interviewer-stages.txt")))

        // English notes are byte-identical to their golden copies, also while the app shows pt-BR.
        let feature = VaultFeatureFacts(id: "dl-1", project: "Storefront", name: "Saved cart", promise: "People find their cart again.",
                                        scenarios: ["S1 I log in on my phone, I see my cart"], outOfScope: ["Guest carts"], estimate: "6–9 h",
                                        stages: [VaultStageLine(kind: "local", status: "approved", pins: ["acme/storefront@abc1234"], link: "http://localhost:3000", at: nil, reason: nil)],
                                        cards: ["CF-301"], language: nil)
        let card = VaultCardFacts(id: "CF-301", project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront", pr: nil,
                                  phase: "building", created: nil, started: nil, done: nil, reviews: [], decisions: [], discarded: false, language: nil)
        let pt = try catalogHook("pt-BR")
        for language in [nil, OutputLanguage.en] {
            var f = feature, c = card
            f.language = language; c.language = language
            for notes in [(featureNote(existing: nil, facts: f, on: noon), cardNote(existing: nil, facts: c, on: noon)),
                          withCoreText(pt) { (featureNote(existing: nil, facts: f, on: noon), cardNote(existing: nil, facts: c, on: noon)) }] {
                #expect(Array(notes.0.utf8) == Array(try fixture("notes-en/feature.md").utf8))
                #expect(Array(notes.1.utf8) == Array(try fixture("notes-en/card.md").utf8))
            }
        }
    }

    @Test("S3 In pt-BR the interviewers ask, write Check notes and propose the lock in Brazilian Portuguese")
    func s3() throws {
        let block = "Write every free-text value in Brazilian Portuguese: questions, options, why, Check notes, the lock proposal"

        // A feature started while the app shows pt-BR keeps pt-BR, and its interviewer asks for it.
        var draft = FeatureDraft(id: "draft-pt", project: "Loja", description: "Guardar o carrinho depois de reiniciar", at: noon, language: .ptBR)
        draft = try JSONDecoder().decode(FeatureDraft.self, from: try JSONEncoder().encode(draft)) // as after a restart
        let interviewer = interviewerPrompt(project: draft.project, description: draft.description, attachments: [], repos: ["acme/shop-api"], history: "",
                                            stages: PromptSamples.staged, language: draft.outputLanguage)
        #expect(interviewer.contains(block))
        #expect(interviewer.contains("Guardar o carrinho depois de reiniciar"))
        #expect(!interviewer.contains("Write in plain English"))

        // So does the Add project interviewer, first prompt and every turn.
        var project = ProjectDraft(id: "p-pt", folders: ["/w/shop-api"], created: noon)
        project.language = .ptBR
        let sheet = PromptSamples.sheet
        for p in [projectInterviewPrompt(sheet: sheet, detected: PromptSamples.detected, language: project.language ?? .en),
                  projectInterviewTurnPrompt(answer: "Sim, staging", sheet: sheet, asked: 1, language: project.language ?? .en)] {
            #expect(p.contains(block))
        }

        // The replies they write in pt-BR parse: a question with what it checked, and the lock proposal.
        guard case .success(.question(let q)) = parseFeatureReply(try fixture("ptbr/question-reply.txt"), expecting: FeatureReplyKind.interview) else {
            Issue.record("the pt-BR question did not parse"); return
        }
        #expect(q.id == "Q2" && q.text == "Onde o carrinho salvo aparece?" && q.field == .scenarios)
        #expect(q.checked == "CartView.swift não guarda nada entre sessões; o carrinho vive só no navegador.")
        #expect(q.recommended.label == "Na página do carrinho" && q.alternatives.count == 2)
        guard case .success(.proposeLock(let lock)) = parseFeatureReply(try fixture("ptbr/lock-reply.txt"), expecting: FeatureReplyKind.interview) else {
            Issue.record("the pt-BR lock proposal did not parse"); return
        }
        #expect(lock.feature == "Carrinhos salvos" && lock.runsIn == .production) // "production" stays English, so it still reads
        #expect(lock.scenarios.map(\.id) == ["S1", "S2"] && lock.outOfScope == ["Listas de desejos"])

        let ask = parseProjectTurn(try fixture("ptbr/project-ask-reply.txt"), repos: ["acme/shop-api"])
        #expect(ask == .ask(ProjectQuestion(question: "Para que serve a Loja?", why: "Isso vai para a nota de visão geral.",
                                            options: ["Uma loja de livros", "Uma ferramenta interna", "Outra coisa"])))
        guard case .propose(let purpose, _, let rules, let stages, _, let prodName, let checks)? = parseProjectTurn(try fixture("ptbr/project-propose-reply.txt"), repos: ["acme/shop-api"]) else {
            Issue.record("the pt-BR project lock proposal did not parse"); return
        }
        #expect(purpose == "Uma loja de livros on-line." && rules["acme/shop-api"] == ["Não mexa na cobrança.", "Rode swift test."])
        #expect(stages == [.local, .prod] && prodName == "production")
        #expect(checks == ["O repositório não tem check obrigatório, então o dispatcher não espera CI verde.", "O AGENTS.md não diz como rodar os testes."])

        // The Check notes Cherry Flow writes on a plan come out of the pt-BR catalog for a pt-BR feature, even with no app hook.
        let ac = "Aprovado por Ana antes do merge"
        let plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "[Loja] X", repo: "acme/shop-api",
                                                 desc: "Topic: X\nRepo: acme/shop-api\nDepends on: none\n## Acceptance criteria\n- \(ac)\n\n## Verify\n- `swift test`")])
        let notes = inFeatureLanguage(draft.outputLanguage, translations: try catalogHook("pt-BR")) {
            blockingProblems(checkPlan(plan, deliverable: DeliverableDraft(feature: "X"), project: "Loja", repos: ["acme/shop-api"], existing: [])).map(\.message)
        }
        let english = blockingProblems(checkPlan(plan, deliverable: DeliverableDraft(feature: "X"), project: "Loja", repos: ["acme/shop-api"], existing: [])).map(\.message)
        #expect(!notes.isEmpty && notes.count == english.count)
        for (n, e) in zip(notes, english) { #expect(n != e, "\(n) is still English") }
        #expect(notes.contains { $0.contains(ac) })
    }

    @Test("S4 In pt-BR the planner's cards and notes are pt-BR; older English cards and notes are left byte for byte")
    func s4() throws {
        // The deliverable he locks in pt-BR keeps pt-BR through to the one saved with the cards.
        var draft = FeatureDraft(id: "draft-pt", project: "Loja", description: "Guardar o carrinho", at: noon, language: .ptBR)
        guard case .success(.proposeLock(let locked)) = parseFeatureReply(try fixture("ptbr/lock-reply.txt"), expecting: FeatureReplyKind.interview) else {
            Issue.record("the pt-BR lock proposal did not parse"); return
        }
        draft.deliverable = locked
        draft.lock(now: noon)
        #expect(plannerPrompt(project: draft.project, deliverable: draft.deliverable, research: [], repos: ["acme/shop-api", "acme/shop-app"], existing: ["CF-12"],
                              history: [], language: draft.outputLanguage).contains("Brazilian Portuguese"))

        // The planner's pt-BR reply parses, passes the plan checks, and its cards are created in dependency order.
        guard case .success(.plan(let plan)) = parseFeatureReply(try fixture("ptbr/planner-reply.txt"), expecting: FeatureReplyKind.plan) else {
            Issue.record("the pt-BR plan did not parse"); return
        }
        let problems = checkPlan(plan, deliverable: draft.deliverable, project: "Loja", repos: ["acme/shop-api", "acme/shop-app"], existing: ["CF-12"])
        #expect(problems.map(\.message) == [])
        var ids: [String: String] = [:], created: [(id: String, title: String, repo: String, desc: String)] = []
        for (n, ref) in orderForCreation(plan).enumerated() {
            let c = try #require(plan.cards.first { $0.ref == ref })
            ids[ref] = "CF-\(401 + n)"
            created.append((ids[ref]!, c.title, c.repo, resolve(desc: c.desc, ids: ids)))
        }
        #expect(created.count == plan.cards.count)
        for c in created {
            // The dispatcher reads the English labels; the values are his pt-BR words.
            #expect(topic(desc: c.desc, labels: []) == "Carrinhos salvos", "\(c.id)")
            #expect(repoLine(c.desc) == c.repo, "\(c.id)")
            #expect(!c.desc.contains("{{"), "\(c.id)")
            #expect(parseTitle(c.title + " · to do").project == "Loja", "\(c.id)")
            for d in dependencies(c.desc) { #expect(d == "CF-12" || created.contains { $0.id == d }, "\(c.id) waits for \(d)") }
        }
        // His pt-BR prose comes through creation as the planner wrote it, under the English headings.
        for (ref, goal) in ptBRGoals {
            let c = try #require(created.first { $0.id == ids[ref] })
            #expect(c.desc.contains("## Goal\n\(goal)\n"), "\(ref)")
        }
        let d2 = try #require(created.first { $0.title == "[Loja] Mostrar o carrinho salvo no app" })
        #expect(dependencies(d2.desc) == [ids["D1"]!, "CF-12"])

        // An English card already on the board: the same readers, the same bytes.
        let english = "Topic: Saved cart\nType: build\nRepo: acme/storefront · Path: Sources/Cart · Spec: none\nDepends on: D1 CF-12\nNeeds access: none\n\n## Goal\nCarts survive a restart.\n"
        #expect(Array(resolve(desc: english, ids: ids).utf8) == Array(english.utf8))
        #expect(topic(desc: english, labels: []) == "Saved cart" && dependencies(english) == ["CF-12"] && repoLine(english) == "acme/storefront")

        // Its vault notes: the new ones in pt-BR, the English ones already there untouched.
        let saved = draft.createdDeliverable(rollout: ids["D4"], stageCards: [:], settings: nil, at: noon)
        #expect(saved.language == .ptBR)
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent("cf229-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vault) }
        let fs = LocalVaultFiles()
        for folder in ["Features", "Cards"] { try fs.createFolder(vault.appendingPathComponent(folder, isDirectory: true)) }
        let oldFeature = vault.appendingPathComponent(featureNotePath("Saved cart")), oldCard = vault.appendingPathComponent(cardNotePath("CF-301"))
        let oldFeatureBytes = Data(try fixture("notes-en/feature.md").utf8), oldCardBytes = Data(try fixture("notes-en/card.md").utf8)
        try oldFeatureBytes.write(to: oldFeature)
        try oldCardBytes.write(to: oldCard)

        let event = featureCreatedEvent(saved, cards: created.map { ($0.id, $0.title, $0.repo) }, index: [], at: noon)
        _ = try applyVaultEvent(event, vault: vault, fs: fs, on: noon)
        #expect(try Data(contentsOf: oldFeature) == oldFeatureBytes)
        #expect(try Data(contentsOf: oldCard) == oldCardBytes)
        let newFeature = try String(contentsOf: vault.appendingPathComponent(featureNotePath("Carrinhos salvos")), encoding: .utf8)
        #expect(newFeature.contains("\nlang: pt-BR\n") && newFeature.contains("## Cenários") && newFeature.contains("S1 Abro a loja"))
        for c in created {
            let note = try String(contentsOf: vault.appendingPathComponent(cardNotePath(c.id)), encoding: .utf8)
            #expect(note.contains("\nlang: pt-BR\n") && note.contains("## Registro de revisão"), "\(c.id)")
            #expect(newFeature.contains("[[Cards/\(c.id)]]"))
        }
    }
}
