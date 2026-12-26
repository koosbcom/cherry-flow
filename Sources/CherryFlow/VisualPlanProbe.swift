import AppKit
import ApplicationServices
import CherryCore

/// `--sample --visual-plan-probe <dir>` (CF-591): drives the visual plan on the sample board, which keeps everything in memory,
/// so nothing is read from or written to a real board. It locks an invented feature, lets the sample helpers plan it, and then
/// works the real screens through their accessibility tree: it finds the user flow and the folded plan list, unfolds it and
/// opens a card, presses Create, opens the created deliverable and an older one without a flow, and opens the full text of a
/// diagram box, a timeline step and a scenario card. One screenshot per scenario goes into <dir>. One `PASS` or `FAIL` line
/// per scenario; exit 0 when all pass, 1 otherwise, 2 for a wrong command line.
@MainActor enum VisualPlanProbe {
    static let folder: String? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--visual-plan-probe") else { return nil }
        guard args.contains("--sample") else { stop(2, "--visual-plan-probe needs --sample: it runs on the sample board only") }
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { stop(2, "--visual-plan-probe needs a folder for the screenshots") }
        return args[i + 1]
    }()
    static var on: Bool { folder != nil }
    private static var started = false
    private static var failed = false
    /// The plan screen's editor state, handed over by PlanReviewView while it shows.
    private(set) static weak var ui: FlowUI?
    static let draftID = "visual-plan-probe"

    /// PlanReviewView appeared with this editor state. Does nothing outside the probe.
    static func planShown(_ ui: FlowUI) { if on { self.ui = ui } }

    static func stop(_ code: Int32, _ why: String) -> Never {
        FileHandle.standardError.write(Data("visual-plan-probe: \(why)\n".utf8))
        exit(code)
    }
    private static func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
    private static func check(_ ok: Bool, _ id: String, _ what: String) {
        say("\(ok ? "PASS" : "FAIL") \(id) \(what)")
        if !ok { failed = true }
    }

    static func start(model: AppModel) {
        guard on, !started else { return }
        started = true
        Task {
            do { try await run(model: model) } catch { stop(1, "FAIL \(error)") }
            exit(failed ? 1 : 0)
        }
    }

    struct Timeout: Error, CustomStringConvertible { let description: String }

    private static func wait(_ what: String, upTo seconds: Double = 5, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else {
                let windows = NSApp.windows.map { "\(type(of: $0)) visible \($0.isVisible) main \($0.canBecomeMain)" }.joined(separator: "; ")
                throw Timeout(description: "timed out waiting for \(what) (windows: \(windows))")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    /// Like `wait`, but false instead of an error, so one scenario failing still lets the next ones run.
    private static func waited(_ what: String, upTo seconds: Double = 5, _ done: () -> Bool) async -> Bool {
        (try? await wait(what, upTo: seconds, done)) != nil
    }

    // MARK: The accessibility tree

    /// One element of the tree, with the text VoiceOver reads from it. SwiftUI's elements answer the accessibility
    /// messages without declaring the protocol in Swift, so they are reached through Objective-C dispatch.
    struct Element {
        let node: NSObject
        let label: String
        let value: String
        let hint: String
        var text: String { [label, value, hint].joined(separator: " ") }
        /// Where it is on screen, as AppKit reports it to assistive apps.
        var frame: NSRect? { (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue }
    }

    private static var window: NSWindow? { NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }
    private static var popover: NSWindow? { NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") } }

    /// SwiftUI builds its accessibility elements only once an assistive app asks for them. One question through the
    /// accessibility API, the way VoiceOver would ask, from another thread so the main thread is free to answer it.
    private static func wakeAccessibility() async {
        let pid = getpid()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                let app = AXUIElementCreateApplication(pid)
                _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                var windows: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                done.resume()
            }
        }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// An accessibility message that returns an object, sent by name: SwiftUI's elements answer it without declaring the protocol.
    private static func ask(_ node: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    /// Every element under `root`, depth first.
    private static func elements(_ root: Any?) -> [Element] {
        var found: [Element] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ any: Any, depth: Int) {
            guard depth < 60, found.count < 4000, let node = any as? NSObject, seen.insert(ObjectIdentifier(node)).inserted else { return }
            func text(_ name: String) -> String { ask(node, name).map { $0 as? String ?? "\($0)" } ?? "" }
            let label = text("accessibilityLabel").isEmpty ? text("accessibilityTitle") : text("accessibilityLabel")
            found.append(Element(node: node, label: label, value: text("accessibilityValue"), hint: text("accessibilityHelp")))
            for child in ask(node, "accessibilityChildren") as? [Any] ?? [] { walk(child, depth: depth + 1) }
            // SwiftUI builds its elements when they are asked for: go through the views too, not only what the window lists.
            if let window = any as? NSWindow, let content = window.contentView { walk(content, depth: depth + 1) }
            if let view = any as? NSView { for sub in view.subviews where !sub.isHidden { walk(sub, depth: depth + 1) } }
        }
        if let root { walk(root, depth: 0) }
        return found
    }
    private static func find(_ root: Any?, _ match: (Element) -> Bool) -> Element? { elements(root).first(where: match) }
    private static func all(_ root: Any?, _ match: (Element) -> Bool) -> [Element] { elements(root).filter(match) }

    /// A real click, a mouse down and up queued at the middle of the element, so the view gets it as from the mouse.
    private static func click(_ element: Element?) -> Bool {
        guard let element, let frame = element.frame, frame.width > 0, let w = window else { return false }
        w.makeKeyAndOrderFront(nil)
        let point = w.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return false }
            NSApp.postEvent(e, atStart: false)
        }
        return true
    }

    /// Spaces and line breaks made one space, so text laid out on lines compares with the text it came from.
    private static func flat(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Presses `element`, waits for the popover and checks it shows `full` whole. Closes it after.
    private static func popoverShows(_ element: Element?, _ full: String, shot: String? = nil) async throws -> Bool {
        guard click(element) else { return false }
        guard await waited("the popover", { popover != nil }) else { return false }
        try await Task.sleep(for: .milliseconds(300))
        let want = flat(full)
        let shown = await waited("the full text in the popover") {
            let texts = elements(popover).map { flat($0.text) }
            return texts.contains { $0.contains(want) } || flat(texts.joined(separator: " ")).contains(want)
        }
        if let shot, let p = popover { try shoot(p, shot) }
        await closePopover()
        return shown
    }

    private static func closePopover() async {
        guard let p = popover else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: p.windowNumber,
                                        context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) { NSApp.postEvent(e, atStart: false) }
        }
        if !(await waited("the popover to close", upTo: 2) { popover == nil }) { popover?.close() }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// The window as it is on screen, glass included, with `screencapture`; where that is not allowed, AppKit draws the view
    /// again, which leaves out the glass of the feature flow.
    private static func shoot(_ window: NSWindow, _ name: String) throws {
        guard let folder else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        capture.standardError = FileHandle.nullDevice // "could not create image" without the permission; the fallback below draws it
        if (try? capture.run()) != nil { capture.waitUntilExit() }
        let captured = capture.terminationStatus == 0 && ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) > 0
        if !captured, let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        say("shot \(url.path)")
    }

    // MARK: The scenarios

    /// The invented feature the probe locks: the sample deliverable, with local on, dev turned off and prod on.
    private static func feature(project: String, repo: String) -> FeatureDraft {
        var d = FeatureDraft(id: draftID, project: project, description: "Saved carts across devices", at: Date(), language: .en)
        d.size = .small // the interviewer has answered, so the deliverable can be locked
        if case let .proposeLock(deliverable) = SampleFeature.reply(.interviewer, draft: d, expecting: [], reopened: nil, repo: repo) {
            d.deliverable = deliverable
        }
        d.deliverable.feature = "Saved carts, visual plan probe"
        d.deliverable.stages = [StageChoice(kind: .local, on: true), StageChoice(kind: .dev, on: false, reason: "No dev server for the probe"),
                                StageChoice(kind: .prod, on: true, environment: "production", defaultEnvironment: true)]
        return d
    }

    private static func run(model: AppModel) async throws {
        NSApp.activate(ignoringOtherApps: true)
        try await wait("the sample board", upTo: 15) { model.canPlanFeatures && !model.snapshot.projects.isEmpty }
        model.showWindow()
        try await wait("the main window", upTo: 10) { window != nil }
        await wakeAccessibility()
        // Big enough that the diagram, the timeline and the cards are all laid out at once.
        if let w = window, let screen = w.screen ?? NSScreen.main { w.setFrame(screen.visibleFrame, display: true) }
        window?.makeKeyAndOrderFront(nil)

        let project = model.snapshot.tasks.first(where: { $0.repo != nil })?.project ?? model.snapshot.projects[0]
        let repo = model.featureRepos(project).first ?? "acme/storefront"
        model.addVisualPlanProbeDraft(feature(project: project, repo: repo))
        model.openFeatureFlow(draftID)
        model.lockFeature(draftID)
        guard model.featureDraft(draftID)?.locked == true else { stop(1, "FAIL the sample feature did not lock: \(model.featureProblems[draftID] ?? "no reason")") }

        // S1: the proposed plan shows the user flow, with the plan list folded.
        try await wait("the proposed plan", upTo: 90) {
            guard let d = model.featureDraft(draftID) else { return false }
            return d.phase == .review && !model.featureEstimating(draftID) && find(window) { $0.label == userFlowWord } != nil
        }
        try await Task.sleep(for: .milliseconds(800)) // the review has slid in
        guard let plan = model.featureDraft(draftID)?.plan else { stop(1, "FAIL the sample feature has no plan") }
        let row = find(window, isPlanRow)
        let cardsShown = all(window) { e in plan.cards.contains { cardMatch(e, $0) } }
        check(plan.userFlow != nil && find(window) { $0.label == userFlowWord } != nil && row?.value == collapsedWord && cardsShown.isEmpty, "S1",
              "plan shows User flow, list \(row?.value ?? "missing"), \(cardsShown.count) cards on screen")
        if let w = window { try shoot(w, "S1-plan-user-flow.png") }

        // S2: a click on the row shows the cards; a click on a card opens it in the side panel.
        let pressedRow = click(row)
        let first = plan.cards[0]
        let unfolded = await waited("the cards") { find(window) { cardMatch($0, first) } != nil }
        let pressedCard = click(find(window) { cardMatch($0, first) })
        let opened = await waited("the card in the side panel") { ui?.editing == first.ref && ui?.inspectorCollapsed == false }
        check(pressedRow && unfolded && pressedCard && opened, "S2",
              "row opened: \(unfolded), cards: \(all(window) { e in plan.cards.contains { cardMatch(e, $0) } }.count), editing \(ui?.editing ?? "nothing"), panel \(ui?.inspectorCollapsed == false ? "open" : "closed")")
        try await Task.sleep(for: .milliseconds(500))
        if let w = window { try shoot(w, "S2-plan-card-open.png") }

        // S3: Create, then the created deliverable shows the diagram, Local and Production without Dev, and a card per scenario.
        ui?.open(nil)
        try await wait("the editor to close", upTo: 3) { ui?.inspectorCollapsed != false }
        guard click(find(window, { $0.label == createWord })) else { stop(1, "FAIL the Create feature button was not found or did not press") }
        try await wait("the deliverable", upTo: 30) { model.featureDraft(draftID)?.phase == .created }
        if model.featureOpen { _ = await waited("the flow to close", upTo: 15) { !model.featureOpen } }
        if model.featureOpen { model.closeFeatureFlow() }
        let feature = feature(project: project, repo: repo).deliverable.feature
        try await wait("the deliverable to be saved", upTo: 15) { model.book.deliverables.contains { $0.project == project && $0.feature == feature } }
        guard let made = model.book.deliverables.first(where: { $0.project == project && $0.feature == feature }) else { return }
        try await open(made, model: model)
        let steps = stageTimeline(made, settings: model.projectBook.projects[project])
        let shown = try await timelineAndCards(made, steps: steps)
        let diagram = find(window) { $0.label == userFlowWord } != nil
        let dev = find(window) { e in isTile(e) && e.label.lowercased().hasPrefix("dev") } != nil
        check(made.userFlow != nil && diagram && steps.map(\.kind) == [.local, .prod] && steps[0].short.hasPrefix(localWord) && steps[1].short.hasPrefix(productionWord)
              && shown.steps && !dev && shown.cards == made.scenarios.count, "S3",
              "deliverable shows User flow: \(diagram), steps \(steps.map(\.short)), Dev shown: \(dev), \(shown.cards) of \(made.scenarios.count) scenario cards with a state")
        if let w = window { try shoot(w, "S3-deliverable.png") }

        // S4: a box, a step and a card each open their whole text.
        let nodes = made.userFlow.map(diagramNodes) ?? []
        let box = nodes.first { $0.shape == .roundedRect } ?? nodes.first
        let boxFull = try await popoverShows(box.flatMap { b in find(window) { $0.label == b.accessibilityLabel && $0.hint.contains(b.accessibilityHint) } }, box?.accessibilityHint ?? "-")
        let stepFull = try await popoverShows(steps.first.flatMap { s in find(window) { isTile($0) && $0.label == s.short } }, steps.first?.full ?? "-")
        let scenario = made.scenarios.first
        let cardFull = try await popoverShows(scenario.flatMap { s in find(window) { isTile($0) && $0.label.hasPrefix("\(s.id) · ") } }, scenario?.text ?? "-",
                                              shot: "S4-full-text.png")
        check(boxFull && stepFull && cardFull, "S4", "full text in the popover: box \(boxFull), step \(stepFull), card \(cardFull)")

        // S5: a sample deliverable saved without a flow shows the timeline and the cards, and no diagram.
        guard let old = model.book.deliverables.first(where: { d in
            d.userFlow == nil && !d.scenarios.isEmpty && !stageTimeline(d, settings: model.projectBook.projects[d.project]).isEmpty
        }) else { stop(1, "FAIL the sample board has no deliverable without a flow that has stages and scenarios") }
        try await open(old, model: model)
        let oldSteps = stageTimeline(old, settings: model.projectBook.projects[old.project])
        let oldShown = try await timelineAndCards(old, steps: oldSteps)
        let oldDiagram = find(window) { $0.label == userFlowWord } != nil
        check(oldShown.steps && oldShown.cards == old.scenarios.count && !oldDiagram, "S5",
              "\(old.name) without a flow: steps \(oldSteps.map(\.short)) shown \(oldShown.steps), \(oldShown.cards) of \(old.scenarios.count) scenario cards, User flow shown: \(oldDiagram)")
        if let w = window { try shoot(w, "S5-old-deliverable.png") }
    }

    /// Opens `d` on the Deliverables screen and waits for its name.
    private static func open(_ d: Deliverable, model: AppModel) async throws {
        model.screen = .deliverables
        model.pickedDeliverable = d.id
        try await wait("\(d.name) on the Deliverables screen", upTo: 10) { find(window) { $0.text.contains(d.name) } != nil }
        try await Task.sleep(for: .milliseconds(800))
    }

    /// Whether every timeline step shows as its tile, and how many scenario cards show with a test state.
    private static func timelineAndCards(_ d: Deliverable, steps: [TimelineStep]) async throws -> (steps: Bool, cards: Int) {
        let stepsShown = await waited("the timeline", upTo: 5) { steps.allSatisfy { s in find(window) { isTile($0) && $0.label == s.short } != nil } }
        var cards = 0
        _ = await waited("the scenario cards", upTo: 5) {
            cards = d.scenarios.filter { s in
                find(window) { e in isTile(e) && e.label.hasPrefix("\(s.id) · ") && stateWords.contains { e.value.hasPrefix($0) } } != nil
            }.count
            return cards == d.scenarios.count
        }
        return (!steps.isEmpty && stepsShown, cards)
    }

    // MARK: What the screens say, in the app's language

    private static var userFlowWord: String { String(localized: "User flow", table: "UserFlow", bundle: .cherry) }
    private static var collapsedWord: String { String(localized: "collapsed", table: "Feature", bundle: .cherry) }
    private static var expandedWord: String { String(localized: "expanded", table: "Feature", bundle: .cherry) }
    private static var createWord: String { String(localized: "Create feature", table: "Feature", bundle: .cherry) }
    private static var tileHint: String { String(localized: "Opens the full text", table: "UserFlow", bundle: .cherry) }
    private static var localWord: String { coreText("Local", table: "Deliverables") }
    private static var productionWord: String { coreText("Production", table: "Deliverables") }
    private static var stateWords: [String] {
        ["Not tested", "Works", "Doesn't work", "Couldn't try"].map { String(localized: String.LocalizationValue($0), table: "ScenarioCards", bundle: .cherry) }
    }

    /// The folded or unfolded row of the plan's waves and cards.
    private static func isPlanRow(_ e: Element) -> Bool { e.value == collapsedWord || e.value == expandedWord }
    /// A full-text tile: a timeline step or a scenario card.
    private static func isTile(_ e: Element) -> Bool { e.hint == tileHint }
    /// A planned card on the board: a button that shows its ref and title.
    private static func cardMatch(_ e: Element, _ card: CardDraft) -> Bool {
        e.label.contains(card.ref) && e.label.contains(parseTitle(card.title).title)
    }
}
