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
            let asked = allDecisions.first { $0.card.map { $0.id == card || $0.shortLink == card } == true }
            guard let since = asked?.askedAt ?? snapshot.tasks.first(where: { $0.id == card || $0.shortLink == card })?.since else { continue }
            let item = WaitingItem(id: "stage-\(d.id)-\(stage.kind.rawValue)-\(stage.round)", project: d.project, title: d.name, since: since)
            let body = "\(d.project) · \(d.feature). \(d.stageLine ?? "A stage") waits for your approval; the next stage can't start until then."
            out.append((item, NudgeText(kind: .deliverable, card: d.id, body: body)))
        }
        for decision in allDecisions {
            guard let card = decision.card, !stageCards.contains(card.id), !stageCards.contains(card.shortLink) else { continue }
            let facts = facts(for: decision)
            guard let since = facts.waitingSince else { continue }
            let item = WaitingItem(id: "decision-\(card.id)@\(Int(since.timeIntervalSince1970))", project: card.project, title: card.title, since: since)
            let place = ([facts.project] + [facts.deliverable ?? facts.feature].compactMap { $0 }).joined(separator: " · ")
            let more = facts.frees == 1 ? " 1 more task waits on it." : facts.frees > 1 ? " \(facts.frees) more tasks wait on it." : ""
            out.append((item, NudgeText(kind: .decision, card: card.id, body: "\(place). The task is stopped until you answer.\(more)")))
        }
        return out
    }

    /// Called every tick: notifies what `nudgesDue` returns and records it in `nudgeBook`. At most once a minute, and only once the
    /// board has been read, so a restart does not take everything for answered.
    func checkNudges() {
        let at = Date()
        guard !sample, trello.value != nil, at.timeIntervalSince(nudgesChecked) >= 60 else { return }
        nudgesChecked = at
        let waiting = waitingItems(), items = waiting.map(\.item)
        let kept = nudgeBook.pruned(keeping: items)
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
        if !due.isEmpty || !stopped.isEmpty { saveNudgeBook() }
    }

    /// Settings ▸ Advanced ▸ Check: t3ctl, graphify, git, gh, node — version or problem, into `toolCheck`. Runs off the main actor,
    /// each tool with a 10-second limit, all at once.
    func checkTools() async {
        let upkeep = appSettings.upkeep, base = URL(fileURLWithPath: folder)
        let node = Node.find(dispatcher: folder)
        let found = await Task.detached { () -> [String: String] in
            let config = try? Data(contentsOf: base.appendingPathComponent("config.json"))
            let home = NSHomeDirectory(), env = ProcessInfo.processInfo.environment
            let dirs = toolSearchDirs(home: home, path: [node?.path, env["PATH"], "/usr/bin:/bin"].compactMap { $0 }.joined(separator: ":"))
            let environment = env.merging(["PATH": dirs.joined(separator: ":")]) { $1 }
            let files = FileManager.default
            func run(_ path: String, _ args: [String]) -> CommandResult? { runTool(path, args, timeout: 10, environment: environment) }
            func missing(_ path: String) -> String? { files.isExecutableFile(atPath: path) ? nil : "Not found at \(path)" }

            func t3ctl() -> String {
                struct C: Decodable { var t3ctl: String? }
                let fromConfig = config.flatMap { try? JSONDecoder().decode(C.self, from: $0) }?.t3ctl
                let set = upkeep.t3ctlPath.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
                guard let path = findTool("t3ctl", configured: set ?? fromConfig, dirs: [], home: home) else {
                    return "Not set: the dispatcher's config.json names no t3ctl"
                }
                guard files.fileExists(atPath: path) else { return "Not found at \(path)" }
                guard let node else { return "node was not found, and t3ctl runs on node" }
                var r = run(node.tool, [path, "--help"])
                // Some versions print their usage and exit 1 on --help: it still ran.
                if let got = r, got.status != 0, (got.out + got.err).lowercased().contains("usage") { r?.status = 0 }
                return toolReport("t3ctl", r)
            }
            func graphify() -> String {
                let pin = graphifyPinned(config: config)
                guard let path = findTool("graphify", configured: upkeep.graphifyPath, dirs: dirs, home: home) else {
                    return "Not installed. Install it with: uv tool install \"graphifyy[terraform]==\(pin)\""
                }
                return missing(path) ?? toolReport("graphify", run(path, ["--version"]), expected: pin)
            }
            func plain(_ name: String, at given: String? = nil) -> String {
                guard let path = given ?? findTool(name, configured: nil, dirs: dirs, home: home) else { return "Not found in \(dirs.prefix(3).joined(separator: ", ")) or PATH" }
                return missing(path) ?? toolReport(name, run(path, ["--version"]))
            }
            func gh() -> String {
                guard let path = findTool("gh", configured: nil, dirs: dirs, home: home) else { return "Not installed. Install it with: brew install gh" }
                let version = run(path, ["--version"])
                guard version?.status == 0 else { return ghReport(version: version, auth: nil) }
                return ghReport(version: version, auth: run(path, ["auth", "status"]))
            }

            let checks: [(String, () -> String)] = [("t3ctl", t3ctl), ("graphify", graphify), ("git", { plain("git") }), ("gh", gh), ("node", { plain("node", at: node?.tool) })]
            final class Results: @unchecked Sendable { let lock = NSLock(); var found: [String: String] = [:] }
            let results = Results()
            DispatchQueue.concurrentPerform(iterations: checks.count) { i in
                let line = checks[i].1()
                results.lock.withLock { results.found[checks[i].0] = line }
            }
            return results.found
        }.value
        toolCheck = found
    }

    /// Removes feature-files/ drafts older than `upkeep.featureFilesDays` for features created or dropped. At most once a day;
    /// CherryCore picks the folders, from the drafts of every board, and nothing goes when one board's drafts can't be read.
    func cleanFeatureFiles() {
        let at = Date(), defaults = UserDefaults.standard
        guard !sample, at.timeIntervalSince(defaults.object(forKey: featureFilesCleanedKey) as? Date ?? .distantPast) >= 86_400 else { return }
        defaults.set(at, forKey: featureFilesCleanedKey)
        let base = AppModel.support, days = appSettings.upkeep.featureFilesDays
        let open = featureDrafts.active + featureDrafts.archived // also those not saved yet
        Task.detached {
            let drafts = loadAllFeatureDrafts(in: base).map { $0 + open }
            for name in featureFoldersToClean(featureFilesFolders(base: base), drafts: drafts, days: days, now: at) {
                try? FileManager.default.removeItem(at: base.appendingPathComponent("feature-files").appendingPathComponent(name, isDirectory: true))
            }
        }
    }
}
