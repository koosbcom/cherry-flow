import Foundation

// New feature, part B: the checks a plan must pass before its cards can be created, run live in the review.
// The To Do rules match `Store.createTask`; the rest keep the plan's shape (decisions 1, 2, 8, 24).

/// Something wrong with a plan. `card` is the ref it is about, nil for the whole plan.
/// A blocking problem stops the plan from being created; a warning (an AC that may need a person) is only shown,
/// because the refuter, not a pattern, is the real judge of sign-offs (decision 8).
/// `fix` says how to fix it (CF-421): every blocking problem has one; warnings have none.
public struct PlanProblem: Equatable, Sendable {
    public var card: String?
    public var message: String
    public var blocking: Bool
    public var fix: PlanFix?
    /// Which card of the plan it is about, by position: two cards may share a ref (CF-421 F3). Nil for problems found by ref only.
    public var index: Int?
    public init(card: String?, message: String, blocking: Bool = true, fix: PlanFix? = nil, index: Int? = nil) {
        self.card = card; self.message = message; self.blocking = blocking; self.fix = fix; self.index = index
    }
}

/// What the app can do about a problem (CF-421): ask the planner, register a repo for the project, or nothing but edit the card.
public enum PlanFixKind: Hashable, Sendable {
    /// A button sends `PlanFix.request` to the planner.
    case askPlanner
    /// A button opens Add project… for `project`; the how also names the other way, asking the planner for one of its repos.
    case registerRepo(repo: String, project: String)
    /// No button: only he can rewrite the line, so the how says what to write.
    case editCard
}

/// How to fix one problem. `how` is shown, in his language; `request` is what `.askPlanner` sends, always English (machine-read).
public struct PlanFix: Hashable, Sendable {
    public var kind: PlanFixKind
    public var how: String
    public var request: String?
    /// For `.registerRepo`: the project that already claims the repo. Add project… would refuse it, so no button is offered.
    public var owner: String?
    public init(kind: PlanFixKind, how: String, request: String? = nil, owner: String? = nil) { self.kind = kind; self.how = how; self.request = request; self.owner = owner }
}

/// The repos a project's cards may name, with what the repo problem needs to explain itself (CF-421, from `featureProjectRepos`).
/// `owners`: a repo another project uses or added, and that project. `business`: the project's business in config.json.
public struct ProjectRepos: Equatable, Sendable {
    public var repos: Set<String>
    public var owners: [String: String]
    /// Repos of `owners` registered for that project (Add project… or config.json), which Add project… won't take again.
    public var registered: Set<String>
    public var business: String
    public init(repos: Set<String>, owners: [String: String] = [:], registered: Set<String> = [], business: String) {
        self.repos = repos; self.owners = owners; self.registered = registered; self.business = business
    }
}

/// The problems that stop creation. Empty means **Create feature** can be pressed.
public func blockingProblems(_ problems: [PlanProblem]) -> [PlanProblem] { problems.filter(\.blocking) }

/// Every problem with the plan, warnings included. No blocking ones (`blockingProblems`) means it can be created.
public func checkPlan(_ plan: FeaturePlan, deliverable: DeliverableDraft, project: String, repos: Set<String>, existing: Set<String>) -> [PlanProblem] {
    checkPlan(plan, deliverable: deliverable, project: project, repos: ProjectRepos(repos: repos, business: project.trimmingCharacters(in: .whitespaces).lowercased()), existing: existing)
}

/// `checkPlan` with what the repo problem needs to say how to fix it. Each `.askPlanner` fix carries its English request.
public func checkPlan(_ plan: FeaturePlan, deliverable: DeliverableDraft, project: String, repos: ProjectRepos, existing: Set<String>) -> [PlanProblem] {
    let shown = planProblems(plan, deliverable: deliverable, project: project, repos: repos, existing: existing)
    // The planner reads English: with a translation in effect the same checks run again in English, in the same order.
    let english = CoreText.current == nil ? shown : withCoreText({ key, _ in key }) {
        planProblems(plan, deliverable: deliverable, project: project, repos: repos, existing: existing)
    }
    return zip(shown, english).map { p, e in
        var p = p
        if p.fix?.kind == .askPlanner { p.fix?.request = plannerRequest(card: p.card, message: e.message) }
        return p
    }
}

/// "In D3, fix what the plan check found: …": the English line `.askPlanner` sends. Machine-read (Fixtures/machine-read/Feature.txt).
func plannerRequest(card: String?, message: String) -> String {
    guard let card else { return String(format: "In the plan, fix what the plan check found: %@", message) }
    return String(format: "In %@, fix what the plan check found: %@", card, message)
}

private func planProblems(_ plan: FeaturePlan, deliverable: DeliverableDraft, project: String, repos: ProjectRepos, existing: Set<String>) -> [PlanProblem] {
    var problems: [PlanProblem] = []
    let refs = Set(plan.cards.map(\.ref))
    var seen: Set<String> = []
    let graph = plannedGraph(plan)
    for (i, c) in plan.cards.enumerated() {
        if c.ref.wholeMatch(of: /D\d+/) == nil { problems.append(PlanProblem(card: c.ref, message: coreText("%@ is not a ref like D1, D2…", table: "Feature", c.ref), fix: askPlanner(.heading), index: i)) }
        if !seen.insert(c.ref).inserted { problems.append(PlanProblem(card: c.ref, message: coreText("More than one card is %@.", table: "Feature", c.ref), fix: askPlanner(.heading), index: i)) }
    }
    for (i, c) in plan.cards.enumerated() {
        problems += toDoProblems(c, feature: deliverable.feature, project: project, repos: repos).map { PlanProblem(card: c.ref, message: $0.0, fix: $0.1, index: i) }
        problems += dependencyProblems(c, refs: refs, existing: existing, graph: graph).map { PlanProblem(card: c.ref, message: $0, fix: askPlanner(.dependencies), index: i) }
        problems += needsSergio(c.desc).map { line, need in
            let edit = PlanFix(kind: .editCard, how: coreText("Open the card and rewrite that line so a test, a log, a PR state or a diff proves it, then save. Nobody signs it off for the agent.", table: "Feature"))
            return switch need {
            case .sergio: PlanProblem(card: c.ref, message: coreText("This acceptance criterion needs Sergio; make it a test, log, PR state or diff: “%@”", table: "Feature", line), fix: edit, index: i)
            case .namedApprover: PlanProblem(card: c.ref, message: coreText("This acceptance criterion waits for a named person's approval; make it a test, log, PR state or diff: “%@”", table: "Feature", line), fix: edit, index: i)
            case .maybe: PlanProblem(card: c.ref, message: coreText("May need a person: %@", table: "Feature", line), blocking: false, index: i)
            }
        }
    }
    problems += cycles(plan).map { PlanProblem(card: $0.first, message: coreText("Dependency cycle: %@", table: "Feature", $0.joined(separator: " → ")), fix: askPlanner(.cycle)) }
    problems += shapeProblems(plan, scenarios: deliverable.scenarios.map(\.id), stages: deliverable.stages).map { p in
        var p = p
        p.fix = askPlanner(.shape)
        return p
    }
    return problems
}

/// Which family of rule an `.askPlanner` problem comes from, for its how line.
/// `heading`: the title or the ref, which the card editor can't change (it saves the text only), so only the planner can.
enum PlannerFix { case text, heading, size, dependencies, cycle, shape }

/// An `.askPlanner` fix with its how line; `checkPlan` adds the request.
func askPlanner(_ family: PlannerFix) -> PlanFix {
    let how = switch family {
    case .text: coreText("Ask the planner to fix the card's text, or edit it here and save.", table: "Feature")
    case .heading: coreText("Ask the planner to change the card's title or ref; the editor here changes only the card's text.", table: "Feature")
    case .size: coreText("Ask the planner to shorten the card or split it in two.", table: "Feature")
    case .dependencies: coreText("Ask the planner to fix what the card waits for and its Depends on: line.", table: "Feature")
    case .cycle: coreText("Ask the planner to break the cycle, so one of the cards no longer waits for the other.", table: "Feature")
    case .shape: coreText("Ask the planner to fix the plan's shape: the scenarios each card serves, the end-to-end card and the last card.", table: "Feature")
    }
    return PlanFix(kind: .askPlanner, how: how)
}

/// The repo problem's fix: register the repo for the project, or ask the planner for one of the project's repos (listed, at most 5).
/// A repo another project uses names that project; one registered nowhere says both ways to register it.
func registerRepoFix(_ repo: String, project: String, repos: ProjectRepos) -> PlanFix {
    let names = repos.repos.sorted()
    let listed = names.count > 5 ? coreText("%@ and %lld more", table: "Feature", names.prefix(5).joined(separator: ", "), names.count - 5) : names.joined(separator: ", ")
    let other = names.isEmpty ? coreText("%@ has no repo yet, so register one.", table: "Feature", project)
        : coreText("Or ask the planner to use one of %@'s repos: %@.", table: "Feature", project, listed)
    if let owner = repos.owners[repo], !repos.registered.contains(repo) {
        // Only another project's cards use it: registering it for this project makes it this one's too.
        let used = coreText("%1$@ is used by %2$@'s cards. Register it for %3$@ with Add project… → %3$@ → the repo's folder if both projects work in it.", table: "Feature", repo, owner, project)
        return PlanFix(kind: .registerRepo(repo: repo, project: project), how: used + " " + other)
    }
    if let owner = repos.owners[repo] {
        // Already registered for another project (Add project… or its business in config.json): registering it again would be refused.
        let claimed = coreText("%1$@ belongs to %2$@, so it can't be registered for %3$@. If this card is %2$@'s work, plan it as a %2$@ feature.", table: "Feature", repo, owner, project)
        return PlanFix(kind: .registerRepo(repo: repo, project: project), how: claimed + " " + other, owner: owner)
    }
    let register = coreText("Register it with Add project… → %1$@ → the repo's folder, or add it to repos in the dispatcher's config.json with \"business\": \"%2$@\".", table: "Feature", project, repos.business)
    return PlanFix(kind: .registerRepo(repo: repo, project: project), how: register + " " + other)
}

/// Refs grouped by dependency depth: a card's wave is one after the deepest planned card it waits for.
/// Cards caught in a cycle come last, together, so the review can still show them.
public func waves(_ plan: FeaturePlan) -> [[String]] {
    let graph = plannedGraph(plan)
    var placed: Set<String> = [], left = Set(graph.keys), result: [[String]] = []
    while !left.isEmpty {
        let wave = left.filter { graph[$0]!.isSubset(of: placed) }
        if wave.isEmpty { result.append(left.sorted(by: refOrder)); break }
        result.append(wave.sorted(by: refOrder))
        placed.formUnion(wave); left.subtract(wave)
    }
    return result
}

/// The order to create cards in, so every card's dependencies exist before it.
public func orderForCreation(_ plan: FeaturePlan) -> [String] { waves(plan).flatMap { $0 } }

/// Replaces every `{{Dn}}` by its id. A placeholder with no id is left as it is (and `checkPlan` reports it).
public func resolve(desc: String, ids: [String: String]) -> String {
    desc.replacing(placeholder) { ids[String($0.1)] ?? String($0.0) }
}

// MARK: Per card

/// `{{D1}}` in a card's text: the id of planned card D1 until it exists.
private var placeholder: Regex<(Substring, Substring)> { /\{\{(D\d+)\}\}/ }

/// The rules `Store.createTask` applies to To Do, plus the `Topic:` line and the card's repo. Messages only, for callers that show them.
func toDoProblems(_ c: CardDraft, feature: String, project: String, repos: Set<String>) -> [String] {
    toDoProblems(c, feature: feature, project: project, repos: ProjectRepos(repos: repos, business: project.lowercased())).map(\.0)
}

/// The rules `Store.createTask` applies to To Do, plus the `Topic:` line and the card's repo, each with how to fix it.
func toDoProblems(_ c: CardDraft, feature: String, project: String, repos: ProjectRepos) -> [(String, PlanFix)] {
    var out: [(String, PlanFix)] = []
    let text = askPlanner(.text)
    let heading = askPlanner(.heading)
    let title = c.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if let m = title.wholeMatch(of: /\[([^\]\n]+)\]\s+\S.*/), m.1.trimmingCharacters(in: .whitespaces) == project {} else {
        out.append((coreText("The title must start with [%@] and then say what the card does.", table: "Feature", project), heading))
    }
    if let named = c.desc.firstMatch(of: /(?m)^Repo:\s*(\S+)/)?.1 {
        if named != c.repo { out.append((coreText("The Repo: line names %@, but the card's repo is %@.", table: "Feature", String(named), c.repo), text)) }
    } else { out.append((coreText("It needs a Repo: line naming %@.", table: "Feature", c.repo), text)) }
    if !repos.repos.contains(c.repo) { out.append((coreText("%@ is not one of %@'s repos.", table: "Feature", c.repo, project), registerRepoFix(c.repo, project: project, repos: repos))) }
    if c.desc.firstMatch(of: /(?m)^## Acceptance criteria\s*$/) == nil { out.append((coreText("It needs an ## Acceptance criteria section.", table: "Feature"), text)) }
    if c.desc.firstMatch(of: /(?m)^Depends on:(.*)$/) == nil { out.append((coreText("It needs a Depends on: line (or Depends on: none).", table: "Feature"), text)) }
    if let topic = c.desc.firstMatch(of: /(?m)^Topic:[ \t]*(\S.*?)[ \t\r]*$/)?.1 {
        if topic.lowercased() != feature.lowercased() { out.append((coreText("The Topic: line says %@, but the feature is %@.", table: "Feature", String(topic), feature), text)) }
    } else { out.append((coreText("It needs a Topic: %@ line.", table: "Feature", feature), text)) }
    let size = c.desc.replacing(placeholder) { _ in "CF-9999999" }.utf16.count
    if size > 8_000 { out.append((coreText("The description is %@ characters once ids are filled in; at most 8,000.", table: "Feature", shownCount(size)), askPlanner(.size))) }
    return out
}

/// `dependsOn` names real cards, the `Depends on:` line names exactly the same ones, and every placeholder names a planned card
/// this one waits for, directly or not, so its id exists when this card is created.
func dependencyProblems(_ c: CardDraft, refs: Set<String>, existing: Set<String>, graph: [String: Set<String>]) -> [String] {
    var out: [String] = []
    for d in c.dependsOn where !refs.contains(d) && !existing.contains(d) {
        out.append(coreText("It depends on %@, which is neither a card of this plan nor an existing card.", table: "Feature", d))
    }
    for p in Set(c.desc.matches(of: placeholder).map { String($0.1) }).subtracting(refs).sorted(by: refOrder) {
        out.append(coreText("{{%@}} names no card of this plan.", table: "Feature", p))
    }
    let direct = Set(c.dependsOn).intersection(refs)
    let waits = direct.reduce(into: direct) { $0.formUnion(reach($1, graph)) }
    for p in Set(c.desc.matches(of: placeholder).map { String($0.1) }).intersection(refs).subtracting(waits).sorted(by: refOrder) {
        out.append(coreText("{{%@}} names a card this one does not wait for, so it has no id yet when this card is created.", table: "Feature", p))
    }
    guard let line = c.desc.firstMatch(of: /(?m)^Depends on:(.*)$/)?.1 else { return out }
    var named: Set<String> = []
    if line.prefixMatch(of: /\s*none\b/.ignoresCase()) == nil {
        for m in line.matches(of: /\b([A-Z]\d+[a-z]?)\s+(?:\{\{(D\d+)\}\}|(CF-\d+|[A-Za-z0-9]{8})\b)/) {
            if let ref = m.2 {
                named.insert(String(ref))
                if m.1 != ref { out.append(coreText("The Depends on: line writes {{%1$@}} under %2$@; write it %1$@ {{%1$@}}.", table: "Feature", String(ref), String(m.1))) }
            } else if let id = m.3 { named.insert(String(id)) }
        }
    }
    let wanted = Set(c.dependsOn)
    for d in wanted.subtracting(named).sorted(by: refOrder) {
        out.append(refs.contains(d) ? coreText("The Depends on: line does not name %1$@; write it %1$@ {{%1$@}}.", table: "Feature", d)
                                     : coreText("The Depends on: line does not name %1$@; write it D<n> %1$@.", table: "Feature", d))
    }
    for d in named.subtracting(wanted).sorted(by: refOrder) {
        out.append(coreText("The Depends on: line names %@, but the card does not depend on it.", table: "Feature", d))
    }
    return out
}

/// Why an acceptance criterion may need a person. `sergio` and `namedApprover` block the plan; `maybe` is a warning.
enum PersonNeed: Equatable { case sergio, namedApprover, maybe }

/// Lines under `## Acceptance criteria` that name Sergio or a named approver (blocking) or may need another person (a warning).
/// The `##` heading stays English in every language; the line itself may be English or Brazilian Portuguese.
func needsSergio(_ desc: String) -> [(line: String, need: PersonNeed)] {
    var inSection = false, out: [(line: String, need: PersonNeed)] = []
    for raw in desc.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.wholeMatch(of: /## Acceptance criteria\s*/) != nil { inSection = true; continue }
        if line.prefixMatch(of: /#{1,2}\s/) != nil { inSection = false; continue }
        guard inSection, !line.isEmpty else { continue }
        let text = line.replacing(/^[-*]\s*(?:\[[ xX]\]\s*)?/, with: "")
        if text.firstMatch(of: /\bS[eé]rgio\b/.ignoresCase()) != nil { out.append((text, .sergio)) }
        else if approvedByNamePT(text) { out.append((text, .namedApprover)) }
        else if mayNeedAPerson(text) || mayNeedAPersonPT(text) { out.append((text, .maybe)) }
    }
    return out
}

/// A person may be needed: a sign-off, an approval, a manual check, QA, a role or a named person reviewing.
/// Only a warning, so a false alarm costs a glance; tools ("Playwright checks the toast") and things in the app
/// ("the approval list", "the sign-off modal", "Signed-off-by trailer") are left alone where a short pattern can tell.
func mayNeedAPerson(_ line: String) -> Bool {
    let patterns: [Regex<Substring>] = [
        /\b(?:signs?|signed)[- ]off\b(?!-by)(?![- ](?:dialog|button|screen|test|modal|page|sheet|form)\b)/.ignoresCase(),
        /\b(?:approved|accepted) by\b|\b(?:is|are|be|been|gets?|got|was|were)\s+(?:approved|accepted|signed off)\b|\bapproval from\b/.ignoresCase(),
        /\bmanual(?:ly)?\b|\bby hand\b|\bin person\b/.ignoresCase(),
        /\bQA\b|\b[Rr]eviewed by [A-Z]\w+|\b[Aa]sk [A-Z]\w+ to\b/,
        /\b(?:team|designer|reviewer|owner|PM|lead|stakeholder|client|customer|someone|person|human|product)s?\s+(?:reviews?|checks?|confirms?|approves?|verif(?:y|ies)|signs? off|accepts?|tests?)\b/.ignoresCase(),
    ]
    if patterns.contains(where: { line.firstMatch(of: $0) != nil }) { return true }
    // "Ana reviews the PR": a capitalised word doing what people do. Not sentence starters and review bots.
    let notPeople: Set<String> = ["The", "This", "That", "It", "Each", "Every", "Agent", "Refuter", "Dispatcher", "Bot", "Danger", "Renovate",
                                  "Dependabot", "Copilot", "Mergify", "Codecov", "Middleware", "Server", "App", "Store", "Script", "Workflow"]
    return line.matches(of: /\b([A-Z][a-z]+) (?:reviews|approves|signs off)\b/).contains { !notPeople.contains(String($0.1)) }
}

/// "Aprovado por Ana antes do merge": a pt-BR criterion that waits for a named person's approval. It blocks, as the
/// pt-BR card decided, because nobody is there to give it. Quoted text is evidence the app shows, not a gate, and tools approve
/// automatically, so neither counts.
func approvedByNamePT(_ line: String) -> Bool {
    unquoted(line).matches(of: /\b(?i:aprovad[oa]s?|assinad[oa]s?|validad[oa]s?) (?i:por|pel[oa]) ([A-ZÀ-Ý][\p{L}]*)(?!\p{L})/)
        .contains { isPersonPT(String($0.1)) }
}

/// The same idea as `mayNeedAPerson`, in Brazilian Portuguese: an approval, a review or a sign-off by someone, a manual check
/// ("validação manual", "QA manual"; `\bmanual\b` and `\bQA\b` already match those) or a named person confirming.
func mayNeedAPersonPT(_ line: String) -> Bool {
    let line = unquoted(line)
    // "aprovado por/pelo <someone>": a person or a role, not a tool such as GitHub or the CI.
    let by = line.matches(of: /\b(?:aprovad|revisad|assinad|validad|homologad)[oa]s? (?:por|pel[oa]) (?:a |o |um |uma )?([\p{L}]+)/.ignoresCase())
    if by.contains(where: { isPersonPT(String($0.1)) }) { return true }
    // "A aprovação de Ana é necessária": an approval from a named person or a role, not from a tool or of a thing ("do pagamento").
    let named = line.matches(of: /\b(?i:aprovação) (?i:de|do|da|dos|das) ([A-ZÀ-Ý][\p{L}]*)/)
    if named.contains(where: { isPersonPT(String($0.1)) }) { return true }
    if line.firstMatch(of: approvalOfRolePT) != nil { return true }
    let patterns: [Regex<Substring>] = [
        /\bvisto (?:de|do|da)\b/.ignoresCase(),
        /\b(?:é|são|for|forem|foi|foram|ser|seja|sejam|esteja)\s+(?:aprovad|homologad|assinad)[oa]s?\b(?! (?:por|pel[oa])\b)/.ignoresCase(),
        /\bmanualmente\b|\bà mão\b|\bpessoalmente\b/.ignoresCase(),
        /\b[Pp]edir? (?:para|a|ao|à) [A-ZÀ-Ý][a-zà-ÿ]+\b/,
        roleDoesPT,
    ]
    if patterns.contains(where: { line.firstMatch(of: $0) != nil }) { return true }
    // "Ana revisa o PR": a capitalised word doing what people do. Not sentence starters and tools.
    return line.matches(of: /\b([A-ZÀ-Ý][\p{L}]*) (?:revisa|aprova|confirma|assina)\b/).contains { isPersonPT(String($0.1)) }
}

/// People and roles who may be asked to sign off, as a regex alternation.
private let rolesPT = "equipe|time|designer|revisor|revisora|dono|dona|responsável|PM|lead|cliente|alguém|pessoa|humano|produto|QA"
/// "A equipe de QA confirma o fluxo": a role doing what people do.
nonisolated(unsafe) private let roleDoesPT = try! Regex<Substring>("\\b(?:\(rolesPT))s?\\s+(?:revisa|confere|confirma|aprova|valida|verifica|assina|aceita|testa|homologa)m?\\b").ignoresCase()
/// "A aprovação do gerente": an approval from a role, plus a few roles that only come up there.
nonisolated(unsafe) private let approvalOfRolePT = try! Regex<Substring>("\\baprovação (?:de|do|da|dos|das) (?:um |uma )?(?:\(rolesPT)|gerente|diretor|diretora|jurídico)s?\\b").ignoresCase()

/// The line without text in quotes or backticks: "O teste mostra “Aprovado por Ana”" names what the screen shows.
private func unquoted(_ line: String) -> String { line.replacing(/“[^”]*”|"[^"]*"|«[^»]*»|`[^`]*`|'[^']*'/, with: "…") }

/// Not a sentence starter, a pronoun or a tool that approves on its own.
private func isPersonPT(_ word: String) -> Bool { !notPeoplePT.contains(word.lowercased()) }

/// Words that start pt-BR sentences or name tools and automation, never a person who signs off. Lower case.
private let notPeoplePT: Set<String> = ["o", "a", "os", "as", "um", "uma", "isso", "isto", "este", "esta", "esse", "essa", "cada", "todo", "toda", "ele", "ela",
                                        "agente", "refuter", "dispatcher", "bot", "bots", "servidor", "app", "script", "workflow", "middleware", "teste", "testes",
                                        "lint", "playwright", "jest", "danger", "renovate", "dependabot", "copilot", "mergify", "codecov", "ninguém", "nada",
                                        "github", "gitlab", "ci", "actions", "jenkins", "pipeline", "sistema", "robô", "automação", "linter", "verificador",
                                        "checagem", "checagens", "check", "checks", "cherry", "flow", "revisor-automático"]

// MARK: The whole plan

/// Scenario coverage, one end-to-end card that waits for every card but the rollout, one rollout card that waits for everything.
func shapeProblems(_ plan: FeaturePlan, scenarios: [String], stages: [StageChoice]? = nil) -> [PlanProblem] {
    var out: [PlanProblem] = []
    let known = Set(scenarios)
    // Per card, with its place in the plan, so two cards sharing a ref both count when grouped (CF-421 F3).
    for (i, c) in plan.cards.enumerated() {
        for s in c.scenarios where !known.contains(s) { out.append(PlanProblem(card: c.ref, message: coreText("Scenario %@ is not one of the deliverable's.", table: "Feature", s), index: i)) }
    }
    // Built by some card, and tested by the end-to-end card: the end-to-end card alone does not count as building it.
    let served = Set(plan.cards.filter { !$0.isEndToEnd }.flatMap(\.scenarios))
    for s in scenarios where !served.contains(s) { out.append(PlanProblem(card: nil, message: coreText("No card but the end-to-end one serves scenario %@.", table: "Feature", s))) }

    let e2e = plan.cards.filter(\.isEndToEnd), rollouts = plan.cards.filter(\.isRollout)
    if e2e.count != 1 {
        out.append(PlanProblem(card: nil, message: e2e.isEmpty ? coreText("The plan needs exactly one end-to-end card; it has %lld.", table: "Feature", e2e.count)
            : coreText("The plan needs exactly one end-to-end card; it has %lld: %@.", table: "Feature", e2e.count, e2e.map(\.ref).joined(separator: ", "))))
    }
    if let stages {
        // Step 8: Cherry Flow adds the stage cards; the planner writes none, and exactly one per chosen stage is there.
        for (i, r) in plan.cards.enumerated() where r.isRollout && r.stage == nil {
            out.append(PlanProblem(card: r.ref, message: coreText("Cherry Flow adds the stage cards for this feature; %@ should not be a rollout card.", table: "Feature", r.ref), index: i))
        }
        for kind in stages.filter(\.on).map(\.kind) {
            let n = plan.cards.filter { $0.stage == kind }.count
            if n != 1 { out.append(PlanProblem(card: nil, message: coreText("The plan needs one stage card for %@; it has %lld.", table: "Feature", kind.rawValue, n))) }
        }
    } else if rollouts.count != 1 {
        out.append(PlanProblem(card: nil, message: rollouts.isEmpty ? coreText("The plan needs exactly one rollout card; it has %lld.", table: "Feature", rollouts.count)
            : coreText("The plan needs exactly one rollout card; it has %lld: %@.", table: "Feature", rollouts.count, rollouts.map(\.ref).joined(separator: ", "))))
    }
    let graph = plannedGraph(plan)
    if stages == nil, let r = rollouts.first, rollouts.count == 1 {
        let missing = Set(graph.keys).subtracting(reach(r.ref, graph)).subtracting([r.ref]).sorted(by: refOrder)
        if !missing.isEmpty { out.append(PlanProblem(card: r.ref, message: coreText("The rollout card must come after every other card; it does not wait for %@.", table: "Feature", missing.joined(separator: ", ")))) }
        for (i, c) in plan.cards.enumerated() where c.ref != r.ref && c.dependsOn.contains(r.ref) {
            out.append(PlanProblem(card: c.ref, message: coreText("%@ depends on the rollout card %@, which must be last.", table: "Feature", c.ref, r.ref), index: i))
        }
    }
    if let e = e2e.first, e2e.count == 1 {
        if e.isRollout { out.append(PlanProblem(card: e.ref, message: coreText("The end-to-end card and the rollout card must be two cards.", table: "Feature"))) }
        let missing = scenarios.filter { !e.scenarios.contains($0) }
        if !missing.isEmpty { out.append(PlanProblem(card: e.ref, message: coreText("The end-to-end card does not cover %@.", table: "Feature", missing.joined(separator: ", ")))) }
        let direct = Set(e.dependsOn)
        let notWaited = plan.cards.filter { !$0.isRollout && $0.stage == nil && $0.promotes == nil && $0.ref != e.ref && !direct.contains($0.ref) }.map(\.ref)
        if !notWaited.isEmpty { out.append(PlanProblem(card: e.ref, message: coreText("The end-to-end card must depend on every other card but the rollout; it does not depend on %@.", table: "Feature", notWaited.joined(separator: ", ")))) }
    }
    return out
}

/// Each planned ref and the planned refs it waits for. Ids of existing cards are left out; the first card wins a repeated ref.
func plannedGraph(_ plan: FeaturePlan) -> [String: Set<String>] {
    let refs = Set(plan.cards.map(\.ref))
    var graph: [String: Set<String>] = [:]
    for c in plan.cards where graph[c.ref] == nil { graph[c.ref] = Set(c.dependsOn).intersection(refs) }
    return graph
}

/// Every planned card `ref` waits for, directly or not.
func reach(_ ref: String, _ graph: [String: Set<String>]) -> Set<String> {
    var seen: Set<String> = [], todo = Array(graph[ref] ?? [])
    while let r = todo.popLast() {
        if seen.insert(r).inserted { todo += graph[r, default: []].subtracting(seen) }
    }
    return seen
}

/// Each dependency cycle once, as refs from its lowest ref back to it: ["D1", "D2", "D1"].
func cycles(_ plan: FeaturePlan) -> [[String]] {
    let graph = plannedGraph(plan)
    var state: [String: Int] = [:], stack: [String] = [], found: [[String]] = [], keys: Set<String> = []
    func visit(_ r: String) {
        state[r] = 1; stack.append(r)
        for d in graph[r, default: []].sorted(by: refOrder) {
            if state[d] == 1, let i = stack.firstIndex(of: d) {
                var loop = Array(stack[i...])
                let low = loop.indices.min { refOrder(loop[$0], loop[$1]) }!
                loop = Array(loop[low...] + loop[..<low])
                if keys.insert(loop.joined(separator: " ")).inserted { found.append(loop + [loop[0]]) }
            } else if state[d] == nil { visit(d) }
        }
        stack.removeLast(); state[r] = 2
    }
    for r in graph.keys.sorted(by: refOrder) where state[r] == nil { visit(r) }
    return found
}

/// D2 before D10; anything not shaped like D<n> after, by text.
func refOrder(_ a: String, _ b: String) -> Bool {
    func n(_ s: String) -> Int { s.wholeMatch(of: /D(\d+)/).flatMap { Int($0.1) } ?? .max }
    return (n(a), a) < (n(b), b)
}
