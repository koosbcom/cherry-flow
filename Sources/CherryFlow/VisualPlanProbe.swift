import AppKit
import ApplicationServices
import CherryCore
import SwiftUI

/// `--sample --visual-plan-probe <dir>` (CF-591): drives the visual plan on the sample board, which keeps everything in memory,
/// so nothing is read from or written to a real board. It locks an invented feature, lets the sample helpers plan it, and then
/// works the real screens through their accessibility tree: it finds the user flow and the folded plan list, unfolds it and
/// opens a card, presses Create, opens the created deliverable and an older one without a flow, and opens the full text of a
/// diagram box, a timeline step and a scenario card. One screenshot per scenario goes into <dir>. One `PASS` or `FAIL` line
/// per scenario; exit 0 when all pass, 1 otherwise, 2 for a wrong command line.
///
/// `--sample --infra-diagram-probe <dir>` (CF-623) is a mode of its own: it gives the same proposed plan an invented infra
/// diagram, then checks on the plan and on the created deliverable that the diagram sits right of the user flow and its
/// support list under it. One `PASS` or `FAIL` line each for `plan` and `deliverable`; the five scenarios above do not run.
@MainActor enum VisualPlanProbe {
    /// True with `--infra-diagram-probe`, the CF-623 mode.
    static let infraMode = CommandLine.arguments.contains("--infra-diagram-probe")
    static let folder: String? = {
        let args = CommandLine.arguments
        if args.contains("--visual-plan-probe"), infraMode { stop(2, "--visual-plan-probe and --infra-diagram-probe run one at a time") }
        if infraMode {
            guard args.contains("--sample") else { stop(2, "--infra-diagram-probe needs --sample: it runs on the sample board only") }
            guard let i = args.firstIndex(of: "--infra-diagram-probe"), i + 1 < args.count, !args[i + 1].hasPrefix("--") else {
                stop(2, "--infra-diagram-probe needs a folder for the screenshots")
            }
            return args[i + 1]
        }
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

    /// The feature flow's editor state, each time FeatureFlowView makes one. Does nothing outside the probe.
    static func flowShown(_ ui: FlowUI) { if on { self.ui = ui } }

    static func stop(_ code: Int32, _ why: String) -> Never {
        FileHandle.standardError.write(Data("visual-plan-probe: \(why)\n".utf8))
        exit(code)
    }
    private static func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
    /// The scenarios that have printed their line.
    private static var reported = Set<String>()
    private static var scenarios: [String] { infraMode ? ["plan", "deliverable"] : ["S1", "S2", "S3", "S4", "S5"] }
    /// The scenarios that printed FAIL, so the ones that build on them can say they were skipped.
    private static var failedIDs = Set<String>()
    /// Prints the scenario's one line, `PASS Sn: …` or `FAIL Sn: …`.
    private static func check(_ ok: Bool, _ id: String, _ what: String) {
        guard !reported.contains(id) else { return }
        say("\(ok ? "PASS" : "FAIL") \(id): \(what)")
        reported.insert(id)
        if !ok { failed = true; failedIDs.insert(id) }
    }
    /// `FAIL Sn: skipped, Sm failed` when the scenario this one builds on failed; true when it was skipped.
    private static func skipped(_ id: String, after before: String) -> Bool {
        guard failedIDs.contains(before) else { return false }
        check(false, id, "skipped, \(before) failed")
        return true
    }

    static func start(model: AppModel) {
        guard on, !started else { return }
        started = true
        Task {
            do { try await (infraMode ? runInfra(model: model) : run(model: model)) } catch {
                // The board or the window never came: every scenario still gets its own line, saying why it did not run.
                for id in scenarios where !reported.contains(id) { check(false, id, "did not run: \(error)") }
            }
            exit(failed || reported.count < scenarios.count ? 1 : 0)
        }
    }

    struct Timeout: Error, CustomStringConvertible { let description: String }

    private static func wait(_ what: String, upTo seconds: Double = 5, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else {
                let windows = NSApp.windows.map { "\(type(of: $0)) visible \($0.isVisible) main \($0.canBecomeMain)" }.joined(separator: "; ")
                throw Timeout(description: "timed out waiting for \(what) (windows: \(windows); policy \(NSApp.activationPolicy().rawValue), active \(NSApp.isActive), screens \(NSScreen.screens.count))")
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
        /// The `accessibilityIdentifier` the view set, such as `infra-diagram`.
        var identifier = ""
        var text: String { [label, value, hint].joined(separator: " ") }
        /// Where it is on screen, as AppKit reports it to assistive apps.
        var frame: NSRect? { (node.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue }
    }

    private static var window: NSWindow? { ownWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }
    private static var popover: NSWindow? { NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") } }

    /// A panel that can be key and main like the Window scene's window, without making the app active.
    private final class ProbeWindow: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }
    /// The probe's own window, when SwiftUI did not open its Window scene at launch.
    private static var ownWindow: NSWindow?
    /// Hosts RootView, as the Window scene does, in a window of the probe's own. On some launches from a shell SwiftUI never
    /// opens the scene's window and its menu item does nothing, so the probe would wait for a window that never comes.
    private static func openOwnWindow(model: AppModel) {
        let root = RootView().environment(model).preferredColorScheme(.dark).frame(minWidth: 1120, minHeight: 720)
        // A panel that does not need the app active: macOS may leave a shell-started app inactive, and an inactive window
        // takes a click on a button as the click that activates it, so Create and the cards would never be pressed.
        let w = ProbeWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        w.hidesOnDeactivate = false
        w.isFloatingPanel = false
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: root)
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless() // also when macOS did not make the app active
        ownWindow = w
        // SwiftUI may still open the scene's window later: closed as it comes, so clicks and the plan's state are in one window.
        Task {
            while true {
                for other in NSApp.windows where other !== w && other.isVisible && other.canBecomeMain { other.close() }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Presses the Window menu's item that opens the main window, the way a click on it would.
    private static func openFromWindowMenu() {
        func walk(_ menu: NSMenu) -> (NSMenu, Int)? {
            for (i, item) in menu.items.enumerated() {
                if item.title == "Cherry Flow", item.action != nil, !item.hasSubmenu { return (menu, i) }
                if let sub = item.submenu, let found = walk(sub) { return found }
            }
            return nil
        }
        if let main = NSApp.mainMenu, let (menu, i) = walk(main) { menu.performActionForItem(at: i) }
    }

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
            found.append(Element(node: node, label: label, value: text("accessibilityValue"), hint: text("accessibilityHelp"),
                                 identifier: text("accessibilityIdentifier")))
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

    /// Clicks `element`, waits for its popover and checks it shows `full` whole. Shoots the popover, or the window when no
    /// popover came, so S4 always has its screenshot. Closes the popover after.
    private static func popoverShows(_ element: Element?, _ full: String, shot: String? = nil) async -> (shown: Bool, shot: Bool) {
        var opened = click(element) ? await waited("the popover") { popover != nil } : false
        // Just after a screen opens, its first click can be lost while the view settles: one more click, the same check.
        if !opened, element != nil { opened = click(element) ? await waited("the popover") { popover != nil } : false }
        var shown = false
        if opened {
            try? await Task.sleep(for: .milliseconds(300))
            let want = flat(full)
            shown = await waited("the full text in the popover") {
                let texts = elements(popover).map { flat($0.text) }
                return texts.contains { $0.contains(want) } || flat(texts.joined(separator: " ")).contains(want)
            }
        }
        // The screenshot is of the popover itself, taken while it is still on screen and still shows the text; without a
        // popover the window is written for the record, and the screenshot does not count.
        var shotOK = true
        if let shot {
            if let open = popover, open.isVisible {
                shotOK = shoot(open, shot) && open.isVisible && popover === open
            } else {
                if let w = window { shoot(w, shot) }
                shotOK = false
            }
        }
        await closePopover()
        return (shown, shotOK)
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

    // MARK: Screenshots

    /// Draws the window again with AppKit (`screencapture` and the window server need the Screen Recording permission) and
    /// says whether a real picture of this run is on disk: a PNG written now, not all one color.
    @discardableResult private static func shoot(_ window: NSWindow, _ name: String) -> Bool {
        guard let folder else { return false }
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        let started = Date()
        guard let view = window.contentView, let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: drawn)
        // What the window server adds (the backdrop behind the feature flow, glass) is not drawn here and comes out clear;
        // the app is dark, so it goes on black, where its white text shows.
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(drawn)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: drawn.pixelsWide, pixelsHigh: drawn.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        if let rep, let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor.black.setFill()
            NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
            image.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let rep, let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else {
            say("shot \(url.path) not written")
            return false
        }
        let written = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        let picture = written >= started.addingTimeInterval(-1) && showsSomething(rep)
        say("shot \(url.path)\(picture ? "" : " is blank")")
        return picture
    }

    /// At least 2% of a grid of samples differ clearly from the most common color, so it is not a blank window.
    private static func showsSomething(_ rep: NSBitmapImageRep) -> Bool {
        guard rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return false }
        var samples: [(Int, Int, Int)] = []
        for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 60)) {
            for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 60)) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                samples.append((Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255)))
            }
        }
        let counts = Dictionary(samples.map { ("\($0.0 / 16)-\($0.1 / 16)-\($0.2 / 16)", 1) }, uniquingKeysWith: +)
        guard let common = counts.values.max(), !samples.isEmpty else { return false }
        return Double(samples.count - common) / Double(samples.count) >= 0.02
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

    /// The window open, sized to the screen, with its accessibility tree awake.
    private static func openWindow(model: AppModel) async throws {
        NSApp.activate(ignoringOtherApps: true)
        try await wait("the sample board", upTo: 15) { model.canPlanFeatures && !model.snapshot.projects.isEmpty }
        model.showWindow()
        // `showWindow` goes through RootView, so it can't open the first window; SwiftUI's own Window menu item usually can.
        if !(await waited("the main window", upTo: 3) { window != nil }) { openFromWindowMenu() }
        // Still none: the probe opens RootView in its own window.
        if !(await waited("the main window", upTo: 3) { window != nil }) { openOwnWindow(model: model) }
        try await wait("the main window", upTo: 10) { window != nil }
        await wakeAccessibility()
        // Big enough that the diagram, the timeline and the cards are all laid out at once.
        if let w = window, let screen = w.screen ?? NSScreen.main { w.setFrame(screen.visibleFrame, display: true) }
        window?.makeKeyAndOrderFront(nil)
    }

    private static func run(model: AppModel) async throws {
        try await openWindow(model: model)
        let project = model.snapshot.tasks.first(where: { $0.repo != nil })?.project ?? model.snapshot.projects[0]
        let repo = model.featureRepos(project).first ?? "acme/storefront"
        let made = await planAndCreate(model: model, project: project, repo: repo)
        await s4(made, model: model)
        await s5(model: model)
    }

    /// S1 to S3: locks the feature, checks the proposed plan and its list, presses Create and checks the deliverable it made.
    /// Each scenario prints its own line, also when the one before it failed. Returns the deliverable for S4.
    private static func planAndCreate(model: AppModel, project: String, repo: String) async -> Deliverable? {
        model.addVisualPlanProbeDraft(feature(project: project, repo: repo))
        model.openFeatureFlow(draftID)
        model.lockFeature(draftID)
        guard model.featureDraft(draftID)?.locked == true else {
            check(false, "S1", "the sample feature did not lock: \(model.featureProblems[draftID] ?? "no reason")")
            _ = skipped("S2", after: "S1"); _ = skipped("S3", after: "S1")
            return nil
        }

        // S1: the proposed plan shows the user flow, with the plan list folded.
        let reviewed = await waited("the proposed plan", upTo: 90) {
            model.featureDraft(draftID).map { $0.phase == .review && !model.featureEstimating(draftID) } ?? false
        }
        guard reviewed, let plan = model.featureDraft(draftID)?.plan else {
            check(false, "S1", "the proposed plan did not open: \(model.featureDraft(draftID).map { "\($0.phase)" } ?? "no draft"), \(model.featureProblems[draftID] ?? "no problem")")
            _ = skipped("S2", after: "S1"); _ = skipped("S3", after: "S1")
            return nil
        }
        // S1: first the wait for the screen, then the checks on it.
        if await waited("the user flow on the plan", { find(window) { $0.label == userFlowWord } != nil }) {
            try? await Task.sleep(for: .milliseconds(800)) // the review has slid in
            let row = find(window, isPlanRow)
            let cardsShown = all(window) { e in plan.cards.contains { cardMatch(e, $0) } }
            let shot1 = window.map { shoot($0, "S1-plan-user-flow.png") } ?? false
            check(plan.userFlow != nil && row?.value == collapsedWord && cardsShown.isEmpty && shot1, "S1",
                  "plan shows User flow: true, list \(row?.value ?? "missing"), \(cardsShown.count) cards on screen, screenshot \(shot1)")
        } else {
            check(false, "S1", "plan sheet without \"User flow\"")
        }

        // S2: a click on the row unfolds it and shows every card once; a click on a card opens it in the side panel.
        if !skipped("S2", after: "S1") { await s2(plan) }
        return await s3(model: model, project: project, repo: repo)
    }

    private static func s2(_ plan: FeaturePlan) async {
        let clickedRow = click(find(window, isPlanRow))
        func visible() -> Set<String> { Set(plan.cards.filter { c in all(window) { cardMatch($0, c) }.count == 1 }.map(\.ref)) }
        let expanded = await waited("the list to unfold") { find(window, isPlanRow)?.value == expandedWord && !visible().isEmpty }
        // The lower waves are below the window's edge: scroll down through the plan and count every card seen once.
        let seen = expanded ? await scrolledThrough(visible) : []
        let unfolded = expanded && seen.count == plan.cards.count
        let first = plan.cards[0]
        let clickedCard = unfolded && click(find(window) { cardMatch($0, first) })
        let opened = clickedCard ? await waited("the card in the side panel") { ui?.editing == first.ref && ui?.inspectorCollapsed == false } : false
        try? await Task.sleep(for: .milliseconds(500))
        let shot2 = window.map { shoot($0, "S2-plan-card-open.png") } ?? false
        check(clickedRow && unfolded && opened && shot2, "S2",
              "list \(find(window, isPlanRow)?.value ?? "missing"), \(seen.count) of \(plan.cards.count) cards shown once, editing \(ui?.editing ?? "nothing"), panel \(ui?.inspectorCollapsed == false ? "open" : "closed"), screenshot \(shot2)")
    }

    /// S3: Create, then the created deliverable shows the diagram, Local and Production without Dev, and a card per scenario.
    /// Returns the deliverable for S4.
    private static func s3(model: AppModel, project: String, repo: String) async -> Deliverable? {
        ui?.open(nil)
        _ = await waited("the editor to close", upTo: 3) { ui?.inspectorCollapsed != false }
        guard click(find(window, { $0.label == createWord })),
              await waited("the cards to be created", upTo: 30, { model.featureDraft(draftID)?.phase == .created }) else {
            check(false, "S3", "Create feature did not create the cards: \(model.featureProblems[draftID] ?? "no problem")")
            return nil
        }
        if model.featureOpen { _ = await waited("the flow to close", upTo: 15) { !model.featureOpen } }
        if model.featureOpen { model.closeFeatureFlow() }
        let name = feature(project: project, repo: repo).deliverable.feature
        guard await waited("the deliverable to be saved", upTo: 15, { model.book.deliverables.contains { $0.project == project && $0.feature == name } }),
              let made = model.book.deliverables.first(where: { $0.project == project && $0.feature == name }) else {
            check(false, "S3", "the deliverable was not saved after Create")
            return nil
        }
        // First the wait for the screen, then the checks on it.
        guard await open(made, model: model),
              await waited("the user flow on the deliverable", { find(window) { $0.label == userFlowWord } != nil }) else {
            check(false, "S3", "deliverable screen without \"User flow\"")
            return nil
        }
        let steps = stageTimeline(made, settings: model.projectBook.projects[project])
        let stepsShown = await timeline(steps)
        // Nothing was tested yet, so every card must say Not tested.
        let expected = made.testRun == nil ? Dictionary(uniqueKeysWithValues: made.scenarios.map { ($0.id, ScenarioResult.notTested) }) : [:]
        let cards = await scenarioCardsShown(made, expected: expected)
        let diagram = find(window) { $0.label == userFlowWord } != nil
        let dev = find(window) { e in isTile(e) && e.label.lowercased().hasPrefix("dev") } != nil
        let shot3 = window.map { shoot($0, "S3-deliverable.png") } ?? false
        check(made.userFlow != nil && diagram && steps.map(\.kind) == [.local, .prod] && steps.first?.short.hasPrefix(localWord) == true
              && steps.last?.short.hasPrefix(productionWord) == true && stepsShown && !dev && !expected.isEmpty && cards.ok && shot3, "S3",
              "deliverable shows User flow: \(diagram), steps \(steps.map(\.short)) shown \(stepsShown), Dev shown: \(dev), cards \(cards.seen), screenshot \(shot3)")
        return failedIDs.contains("S3") ? nil : made
    }

    /// S4: on the created deliverable, a box, a step and a card each open their whole text.
    private static func s4(_ made: Deliverable?, model: AppModel) async {
        guard !skipped("S4", after: "S3"), let made else {
            check(false, "S4", "no deliverable to open: S3 did not create one")
            return
        }
        let nodes = made.userFlow.map(diagramNodes) ?? []
        let box = nodes.first { $0.shape == .roundedRect } ?? nodes.first
        let steps = stageTimeline(made, settings: model.projectBook.projects[made.project])
        let step = steps.first.flatMap { s in find(window) { isTile($0) && $0.label == s.short } }
        let boxFull = await popoverShows(box.flatMap { b in find(window) { $0.label == b.accessibilityLabel && $0.hint.contains(b.accessibilityHint) } },
                                         box?.accessibilityHint ?? "-").shown
        let stepFull = await popoverShows(step, step.map { s in steps.first { $0.short == s.label }?.full ?? "-" } ?? "-").shown
        let scenario = made.scenarios.first
        let card = await popoverShows(scenario.flatMap { s in find(window) { isTile($0) && $0.label.hasPrefix("\(s.id) · ") } }, scenario?.text ?? "-",
                                      shot: "S4-full-text.png")
        check(boxFull && stepFull && card.shown && card.shot, "S4",
              "full text in the popover: box \(boxFull), step \(stepFull), card \(card.shown), screenshot \(card.shot)")
    }

    /// S5: a sample deliverable saved without a flow shows the timeline and the cards, and no diagram.
    private static func s5(model: AppModel) async {
        guard let old = model.book.deliverables.first(where: { d in
            d.userFlow == nil && !d.scenarios.isEmpty && !stageTimeline(d, settings: model.projectBook.projects[d.project]).isEmpty
        }) else {
            check(false, "S5", "the sample board has no deliverable without a flow that has stages and scenarios")
            return
        }
        let steps = stageTimeline(old, settings: model.projectBook.projects[old.project])
        // First the wait for the screen, then the checks on it.
        guard await open(old, model: model), await timeline(steps) else {
            check(false, "S5", "deliverable screen without the stage timeline")
            return
        }
        let plan = testPlan(old, note: nil, settings: model.projectBook.projects[old.project])
        let expected = Dictionary(uniqueKeysWithValues: scenarioCards(plan: plan, run: scenarioCardsRun(old, plan: plan)).map { ($0.id, $0.result) })
        let cards = await scenarioCardsShown(old, expected: expected)
        let diagram = find(window) { $0.label == userFlowWord } != nil
        let shot5 = window.map { shoot($0, "S5-old-deliverable.png") } ?? false
        check(cards.ok && !diagram && shot5, "S5",
              "\(old.name) without a flow: steps \(steps.map(\.short)) shown true, cards \(cards.seen), User flow shown: \(diagram), screenshot \(shot5)")
    }

    /// Everything `seen` finds while each scroll view in the window that can scroll goes from its top to its bottom, a screen
    /// at a time; then every scroll view is put back where it was.
    private static func scrolledThrough(_ seen: () -> Set<String>) async -> Set<String> {
        var found = seen()
        var scrolls: [NSScrollView] = []
        func walk(_ v: NSView) { if let s = v as? NSScrollView { scrolls.append(s) }; v.subviews.forEach(walk) }
        if let content = window?.contentView { walk(content) }
        for scroll in scrolls {
            let clip = scroll.contentView
            guard let doc = scroll.documentView, doc.frame.height > clip.bounds.height + 1 else { continue }
            let start = clip.bounds.origin
            var y: CGFloat = 0
            while y < doc.frame.height {
                clip.scroll(to: NSPoint(x: start.x, y: doc.isFlipped ? y : max(0, doc.frame.height - clip.bounds.height - y)))
                scroll.reflectScrolledClipView(clip)
                try? await Task.sleep(for: .milliseconds(400))
                found.formUnion(seen())
                y += clip.bounds.height * 0.8
            }
            clip.scroll(to: start)
            scroll.reflectScrolledClipView(clip)
        }
        try? await Task.sleep(for: .milliseconds(300))
        return found
    }

    /// Opens `d` on the Deliverables screen and waits for its name.
    private static func open(_ d: Deliverable, model: AppModel) async -> Bool {
        model.screen = .deliverables
        model.pickedDeliverable = d.id
        let shown = await waited("\(d.name) on the Deliverables screen", upTo: 10) { find(window) { $0.text.contains(d.name) } != nil }
        try? await Task.sleep(for: .milliseconds(800))
        return shown
    }

    /// Whether every timeline step shows as its tile.
    private static func timeline(_ steps: [TimelineStep]) async -> Bool {
        guard !steps.isEmpty else { return false }
        return await waited("the timeline", upTo: 5) { steps.allSatisfy { s in find(window) { isTile($0) && $0.label == s.short } != nil } }
    }

    /// Whether each scenario shows as exactly one card, saying the state `expected` gives it; and what was seen, for the line.
    private static func scenarioCardsShown(_ d: Deliverable, expected: [String: ScenarioResult]) async -> (ok: Bool, seen: String) {
        func seen() -> [(id: String, count: Int, state: String)] {
            d.scenarios.map { s in
                let tiles = all(window) { isTile($0) && $0.label.hasPrefix("\(s.id) · ") }
                return (s.id, tiles.count, stateWords.first { w in tiles.first?.value.hasPrefix(w.word) == true }.map { "\($0.result)" } ?? "none")
            }
        }
        let ok = await waited("the scenario cards", upTo: 5) {
            seen().allSatisfy { c in c.count == 1 && expected[c.id].map { "\($0)" } == c.state }
        }
        return (ok, seen().map { "\($0.id) ×\($0.count) \($0.state) (want \(expected[$0.id].map { "\($0)" } ?? "none"))" }.joined(separator: ", "))
    }

    // MARK: What the screens say, in the app's language

    private static var userFlowWord: String { String(localized: "User flow", table: "UserFlow", bundle: .cherry) }
    private static var collapsedWord: String { String(localized: "collapsed", table: "Feature", bundle: .cherry) }
    private static var expandedWord: String { String(localized: "expanded", table: "Feature", bundle: .cherry) }
    private static var createWord: String { String(localized: "Create feature", table: "Feature", bundle: .cherry) }
    private static var tileHint: String { String(localized: "Opens the full text", table: "UserFlow", bundle: .cherry) }
    private static var localWord: String { coreText("Local", table: "Deliverables") }
    private static var productionWord: String { coreText("Production", table: "Deliverables") }
    /// Each test state and the word its card starts its value with, as ScenarioCardGrid says it.
    private static var stateWords: [(result: ScenarioResult, word: String)] {
        [(.notTested, String(localized: "Not tested", table: "ScenarioCards", bundle: .cherry)),
         (.works, String(localized: "Works", table: "ScenarioCards", bundle: .cherry)),
         (.doesntWork, String(localized: "Doesn't work", table: "ScenarioCards", bundle: .cherry)),
         (.couldntTry, String(localized: "Couldn't try", table: "ScenarioCards", bundle: .cherry))]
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

// MARK: - CF-623: the infra diagram beside the user flow

extension VisualPlanProbe {
    /// Invented: one item of each of the 8 kinds, each change at least once, one fake, a link from an item to itself (one
    /// on the last column, with a long label), one that skips a row in its column, and 2 support items.
    static let infraSample = InfraDiagram(
        items: [
            .init(id: "web", kind: .web, label: "Storefront", detail: "The shop's web app, with the saved cart page", change: .changed),
            .init(id: "api", kind: .service, label: "Cart API", detail: "The cart service that keeps carts per account", change: .changed),
            .init(id: "merge", kind: .function, label: "Merge carts", detail: "Merges a guest cart into the account's on sign in", change: .added),
            .init(id: "events", kind: .queue, label: "Cart events", detail: "Events sent when a cart changes", change: .added),
            .init(id: "carts", kind: .database, label: "Carts table", detail: "A table for saved carts", change: .added),
            .init(id: "session", kind: .cache, label: "Session cache", detail: "The old session cache that held guest carts", change: .removed),
            .init(id: "exports", kind: .storage, label: "Cart exports", detail: "A bucket for cart exports", change: .added),
            .init(id: "pay", kind: .external, label: "Payments", detail: "A stub of the payment provider", change: .added, fake: true),
        ],
        links: [.init(from: "web", to: "api", label: "HTTPS"), .init(from: "api", to: "carts"), .init(from: "api", to: "events"),
                .init(from: "events", to: "merge"), .init(from: "api", to: "pay"), .init(from: "events", to: "events", label: "retry"),
                .init(from: "pay", to: "pay", label: "billing events synchronize synchronize")],
        support: [.init(label: "DNS record for the cart API", change: .added), .init(label: "IAM role of the session cache", change: .removed)])

    static func runInfra(model: AppModel) async throws {
        try await openWindow(model: model)
        let project = model.snapshot.tasks.first(where: { $0.repo != nil })?.project ?? model.snapshot.projects[0]
        let repo = model.featureRepos(project).first ?? "acme/storefront"
        let feature = feature(project: project, repo: repo)
        model.addVisualPlanProbeDraft(feature)
        model.openFeatureFlow(draftID)
        model.lockFeature(draftID)
        let reviewed = await waited("the proposed plan", upTo: 90) {
            model.featureDraft(draftID).map { $0.phase == .review && !model.featureEstimating(draftID) && $0.plan != nil } ?? false
        }
        if reviewed { model.setVisualPlanProbeInfra(draftID, infraSample) }
        guard reviewed, model.featureDraft(draftID)?.plan?.infraDiagram == infraSample, model.featureDraft(draftID)?.plan?.userFlow != nil else {
            check(false, "plan", "the proposed plan did not open with a user flow and the infra diagram: \(model.featureProblems[draftID] ?? "no problem")")
            _ = skipped("deliverable", after: "plan")
            return
        }
        let plan = await infraPlaced(shot: "plan-infra-diagram.png")
        check(plan.ok, "plan", plan.line)

        // Create, then the deliverable it made.
        ui?.open(nil)
        _ = await waited("the editor to close", upTo: 3) { ui?.inspectorCollapsed != false }
        guard click(find(window, { $0.label == createWord })),
              await waited("the cards to be created", upTo: 30, { model.featureDraft(draftID)?.phase == .created }) else {
            check(false, "deliverable", "Create feature did not create the cards: \(model.featureProblems[draftID] ?? "no problem")")
            return
        }
        if model.featureOpen { _ = await waited("the flow to close", upTo: 15) { !model.featureOpen } }
        if model.featureOpen { model.closeFeatureFlow() }
        let name = feature.deliverable.feature
        guard await waited("the deliverable to be saved", upTo: 15, { model.book.deliverables.contains { $0.project == project && $0.feature == name } }),
              let made = model.book.deliverables.first(where: { $0.project == project && $0.feature == name }) else {
            check(false, "deliverable", "the deliverable was not saved after Create")
            return
        }
        guard made.infraDiagram == infraSample, await open(made, model: model) else {
            check(false, "deliverable", "the deliverable did not open with the infra diagram: carried \(made.infraDiagram == infraSample)")
            return
        }
        let shown = await infraPlaced(shot: "deliverable-infra-diagram.png")
        check(shown.ok, "deliverable", shown.line)
    }

    /// Waits for both diagrams, then checks that `infra-diagram` is right of the user flow, beside it, with `infra-support`
    /// under it and every item shown. Shoots the window for the record.
    private static func infraPlaced(shot: String) async -> (ok: Bool, line: String) {
        let ready = await waited("the user flow and the infra diagram", upTo: 10) {
            let tree = elements(window)
            return tree.contains { $0.label == userFlowWord } && tree.contains { $0.identifier == "infra-diagram" }
        }
        guard ready else { return (false, "screen without \"User flow\" or infra-diagram") }
        try? await Task.sleep(for: .milliseconds(800)) // the screen has slid in and measured its width
        // Side by side needs 900 pt for the two diagrams. On a narrow display the sidebars leave less, and the app rightly
        // stacks them: widen the window by what is missing, past the screen's edge if need be, then measure again.
        let need = CGFloat(InfraDiagramLayout.sideBySideMinWidth)
        var room = elements(window).first { $0.identifier == "flow-and-infra" }?.frame?.width ?? 0
        for _ in 0..<3 where room < need {
            guard let w = window else { break }
            var frame = w.frame
            frame.size.width += need - room + 16
            w.setFrame(frame, display: true)
            try? await Task.sleep(for: .milliseconds(800))
            room = elements(window).first { $0.identifier == "flow-and-infra" }?.frame?.width ?? 0
        }
        guard room >= need else { return (false, "the diagrams got \(Int(room)) pt, under the \(Int(need)) pt side by side needs, after widening the window") }
        let tree = elements(window)
        let flow = tree.first { $0.label == userFlowWord }?.frame
        let infra = tree.first { $0.identifier == "infra-diagram" }?.frame
        let support = tree.first { $0.identifier == "infra-support" }?.frame
        let items = infraSample.items.filter { item in tree.contains { $0.identifier == "infra-item-\(item.id)" } }.count
        // AppKit's screen frames grow upwards: right of means a larger x, under means a smaller y.
        var right = false, under = false
        if let flow, let infra {
            right = infra.minX >= flow.maxX - 1 && infra.minY < flow.maxY && infra.maxY > flow.minY
        }
        if let infra, let support {
            under = support.maxY <= infra.minY + 1 && support.minX >= infra.minX - 1 && support.minX < infra.maxX
        }
        let shotOK = window.map { shoot($0, shot) } ?? false
        func describe(_ r: NSRect?) -> String { r.map { "x \(Int($0.minX))-\(Int($0.maxX)) y \(Int($0.minY))-\(Int($0.maxY))" } ?? "missing" }
        return (right && under && items == infraSample.items.count && shotOK,
                "infra-diagram right of the user flow: \(right), infra-support under it: \(under), \(items) of \(infraSample.items.count) items shown, "
                + "diagram space \(Int(room)) pt, flow \(describe(flow)), infra \(describe(infra)), support \(describe(support)), screenshot \(shotOK)")
    }
}
