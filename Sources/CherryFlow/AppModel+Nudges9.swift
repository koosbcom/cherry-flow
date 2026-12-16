import Foundation
import CherryCore

// Step 9, part 4: nudges about what waits for Sergio, and upkeep. The rules are in CherryCore (Nudges.swift, Upkeep.swift);
// this file gathers the app's data, shows the notifications and deletes only what CherryCore picks.

/// When nudges were last looked at. They are checked at most once a minute.
@MainActor private var nudgesChecked = Date.distantPast
private let featureFilesCleanedKey = "featureFilesCleaned"

extension AppModel {
    /// What a nudge says beyond its title, and where a click goes.
    private struct NudgeText { var kind: CherryCore.Alert.Kind; var card: String?; var body: String }

    /// Decisions waiting for him (the Decisions screen's list) and stages waiting for his approval. A stage card is also a
    /// decision on the board; it is nudged once, as the stage.
    private func waitingItems() -> [(item: WaitingItem, text: NudgeText)] {
        var out: [(item: WaitingItem, text: NudgeText)] = []
        var stageCards: Set<String> = []
        for d in book.deliverables {
            guard let stage = d.awaiting, let card = stage.card, !answered(card) else { continue }
            stageCards.insert(card)
            let asked = menuDecisions.first { $0.card.map { $0.id == card || $0.shortLink == card } == true }
            guard let since = asked?.askedAt ?? snapshot.tasks.first(where: { $0.id == card || $0.shortLink == card })?.since else { continue }
            let item = WaitingItem(id: "stage-\(d.id)-\(stage.kind.rawValue)-\(stage.round)", project: d.project, title: d.name, since: since)
            let body = String(localized: "\(d.project) · \(d.feature). \(stageName(stage)) waits for your approval; the next stage can't start until then.", table: "Alerts", bundle: .cherry)
            out.append((item, NudgeText(kind: .deliverable, card: d.id, body: body)))
        }
        for decision in menuDecisions {
            guard let card = decision.card, !stageCards.contains(card.id), !stageCards.contains(card.shortLink), let item = waitingDecision(decision) else { continue }
            let facts = facts(for: decision)
            let place = ([facts.project] + [facts.deliverable ?? facts.feature].compactMap { $0 }).joined(separator: " · ")
            let more = facts.frees > 0 ? " " + String(localized: "\(facts.frees) more tasks wait on it.", table: "Alerts", bundle: .cherry) : ""
            let body = String(localized: "\(place). The task is stopped until you answer.", table: "Alerts", bundle: .cherry) + more
            out.append((item, NudgeText(kind: .decision, card: card.id, body: body)))
        }
        return out
    }

    /// The stage's line as Deliverables' `stageLine` words it, in the language shown. Environment names stay as configured.
    private func stageName(_ stage: Stage) -> String {
        switch stage.kind {
        case .local: String(localized: "Ready to try locally", table: "Alerts", bundle: .cherry)
        case .dev: stage.environment.map { String(localized: "Ready on \($0)", table: "Alerts", bundle: .cherry) } ?? String(localized: "Ready on dev", table: "Alerts", bundle: .cherry)
        case .prod: stage.environment.map { String(localized: "Ready in \($0)", table: "Alerts", bundle: .cherry) } ?? String(localized: "Ready in production", table: "Alerts", bundle: .cherry)
        }
    }

    /// Called every tick: notifies what `nudgesDue` returns and records it in `nudgeBook`. At most once a minute, and only once the
    /// board has been read, so a restart does not take everything for answered.
    func checkNudges() {
        let at = Date()
        guard !sample, trello.value != nil, at.timeIntervalSince(nudgesChecked) >= 60 else { return }
        nudgesChecked = at
        let waiting = waitingItems(), items = waiting.map(\.item)
        // A question whose comments can't be read right now keeps its entry, so it is not taken for a new one when they can.
        let holding = menuDecisions.filter { $0.ask == nil }.compactMap { $0.card.map { decisionNudgePrefix(card: $0.id) } }
        let before = nudgeBook, kept = nudgeBook.pruned(keeping: items, holding: holding, now: at)
        let stopped = nudgeBook.last.keys.filter { kept.last[$0] == nil }.map { "nudge-\($0)" }
        notifier?.remove(stopped) // answered or approved: its reminder goes too
        nudgeBook = kept
        let factors = step9ByProject.compactMapValues(\.nudgeFactor)
        let due = nudgesDue(items, settings: appSettings.nudges, factors: factors, book: nudgeBook, now: at)
        if let notifier {
            for item in due {
                guard let text = waiting.first(where: { $0.item.id == item.id })?.text else { continue }
                notifier.show(CherryCore.Alert(id: "nudge-\(item.id)", kind: text.kind, title: nudgeTitle(item, now: at), body: text.body, card: text.card))
            }
            nudgeBook.record(due, at: at)
        }
        if !due.isEmpty || !stopped.isEmpty || kept != before { saveNudgeBook() }
    }

    /// Settings ▸ Advanced ▸ Check: t3ctl, graphify, git, gh, node — version or problem, into `toolCheck`. All at once, each on a
    /// GCD thread (the calls block) with a 10-second limit.
    func checkTools() async {
        let checks = ToolChecks(upkeep: appSettings.upkeep, config: try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")),
                                node: Node.find(dispatcher: folder))
        let found = await withTaskGroup(of: (String, String).self) { group -> [String: String] in
            for name in ToolChecks.names {
                group.addTask { await withCheckedContinuation { done in DispatchQueue.global().async { done.resume(returning: (name, checks.line(name))) } } }
            }
            var all: [String: String] = [:]
            for await (name, line) in group { all[name] = line }
            return all
        }
        toolCheck = found
    }

    /// Removes feature-files/ drafts older than `upkeep.featureFilesDays` for features created or dropped. At most once a day;
    /// CherryCore picks the folders, from the drafts of every board, and nothing goes when one board's drafts can't be read.
    func cleanFeatureFiles() {
        let at = Date(), defaults = UserDefaults.standard
        guard !sample else { return }
        let last = defaults.object(forKey: featureFilesCleanedKey) as? Date ?? .distantPast
        if last > at { defaults.set(at, forKey: featureFilesCleanedKey); return } // recorded while the clock was ahead: counts as now
        guard at.timeIntervalSince(last) >= 86_400 else { return }
        defaults.set(at, forKey: featureFilesCleanedKey)
        let base = AppModel.support, days = appSettings.upkeep.featureFilesDays
        let open = featureDrafts.active + featureDrafts.archived // also those not saved yet
        let form = [featureStartForm.id] // the start screen copies files before any draft exists
        Task.detached {
            let drafts = loadAllFeatureDrafts(in: base).map { $0 + open }
            for name in featureFoldersToClean(featureFilesFolders(base: base), drafts: drafts, days: days, now: at, keeping: form) {
                try? FileManager.default.removeItem(at: base.appendingPathComponent("feature-files").appendingPathComponent(name, isDirectory: true))
            }
        }
    }
}

/// What Settings ▸ Advanced ▸ Check runs. Each `line` blocks while its tool runs.
private struct ToolChecks: Sendable {
    static let names = ["t3ctl", "graphify", "git", "gh", "node"]
    var upkeep: UpkeepSettings
    var config: Data?
    var node: Node?
    let home = NSHomeDirectory()
    let dirs: [String]
    let environment: [String: String]

    init(upkeep: UpkeepSettings, config: Data?, node: Node?) {
        self.upkeep = upkeep; self.config = config; self.node = node
        let env = ProcessInfo.processInfo.environment
        dirs = toolSearchDirs(home: home, path: [node?.path, env["PATH"], "/usr/bin:/bin"].compactMap { $0 }.joined(separator: ":"))
        environment = env.merging(["PATH": dirs.joined(separator: ":")]) { $1 }
    }

    func line(_ name: String) -> String {
        switch name {
        case "t3ctl": t3ctl()
        case "graphify": graphify()
        case "gh": gh()
        case "node": plain("node", at: node?.tool)
        default: plain(name)
        }
    }

    private func run(_ path: String, _ args: [String]) -> CommandResult? { runTool(path, args, timeout: 10, environment: environment) }
    private func missing(_ path: String) -> String? { FileManager.default.isExecutableFile(atPath: path) ? nil : String(localized: "Not found at \(path)", table: "Alerts", bundle: .cherry) }

    private func t3ctl() -> String {
        struct C: Decodable { var t3ctl: String? }
        let fromConfig = config.flatMap { try? JSONDecoder().decode(C.self, from: $0) }?.t3ctl
        let set = upkeep.t3ctlPath.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        guard let path = findTool("t3ctl", configured: set ?? fromConfig, dirs: [], home: home) else { return String(localized: "Not set: the dispatcher's config.json names no t3ctl", table: "Alerts", bundle: .cherry) }
        guard FileManager.default.fileExists(atPath: path) else { return String(localized: "Not found at \(path)", table: "Alerts", bundle: .cherry) }
        guard let node else { return String(localized: "node was not found, and t3ctl runs on node", table: "Alerts", bundle: .cherry) }
        var r = run(node.tool, [path, "--help"])
        // Some versions print their usage and exit 1 on --help: it still ran.
        if let got = r, got.status != 0, (got.out + got.err).lowercased().contains("usage") { r?.status = 0 }
        return toolReport("t3ctl", r)
    }

    private func graphify() -> String {
        let pin = graphifyPinned(config: config)
        guard let path = findTool("graphify", configured: upkeep.graphifyPath, dirs: dirs, home: home) else {
            return String(localized: "Not installed. Install it with: \("uv tool install \"graphifyy[terraform]==\(pin)\"")", table: "Alerts", bundle: .cherry)
        }
        return missing(path) ?? toolReport("graphify", run(path, ["--version"]), expected: pin)
    }

    private func plain(_ name: String, at given: String? = nil) -> String {
        guard let path = given ?? findTool(name, configured: nil, dirs: dirs, home: home) else { return String(localized: "Not found in \(dirs.prefix(3).joined(separator: ", ")) or PATH", table: "Alerts", bundle: .cherry) }
        return missing(path) ?? toolReport(name, run(path, ["--version"]))
    }

    private func gh() -> String {
        guard let path = findTool("gh", configured: nil, dirs: dirs, home: home) else { return String(localized: "Not installed. Install it with: \("brew install gh")", table: "Alerts", bundle: .cherry) }
        let version = run(path, ["--version"])
        guard version?.status == 0 else { return ghReport(version: version, auth: nil) }
        return ghReport(version: version, auth: run(path, ["auth", "status"]))
    }
}
