import AppKit
import CherryCore

/// `--sample --deliverable-probe <dir>` (CF-343): drives the real Deliverables form on the sample board, which keeps
/// everything in memory, so nothing is read from or written to a real board. It pastes a long name and a long link (each
/// with a line break) into the form's own fields, measures that they grew to more lines instead of scrolling, presses a
/// real Return key in each, and reopens the saved deliverable. Screenshots of the form go into <dir>. One `PASS` or
/// `FAIL` line per scenario; exit 0 when all pass, 1 otherwise, 2 for a wrong command line.
@MainActor enum DeliverableProbe {
    static let folder: String? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--deliverable-probe") else { return nil }
        guard args.contains("--sample") else { stop(2, "--deliverable-probe needs --sample: it runs on the sample board only") }
        guard i + 1 < args.count else { stop(2, "--deliverable-probe needs a folder for the screenshots") }
        return args[i + 1]
    }()
    static var on: Bool { folder != nil }
    private static var started = false
    private static var failed = false

    static func stop(_ code: Int32, _ why: String) -> Never {
        FileHandle.standardError.write(Data("deliverable-probe: \(why)\n".utf8))
        exit(code)
    }
    private static func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
    private static func check(_ ok: Bool, _ id: String, _ what: String) {
        say("\(ok ? "PASS" : "FAIL") \(id) \(what)")
        if !ok { failed = true }
    }

    static func start(model: AppModel, open: @escaping (Deliverable) -> Void) {
        guard on, !started else { return }
        started = true
        Task {
            do { try await run(model: model, open: open) } catch { stop(1, "FAIL \(error)") }
            exit(failed ? 1 : 0)
        }
    }

    struct Timeout: Error, CustomStringConvertible { let description: String }

    private static func wait(_ what: String, upTo seconds: Double = 5, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { throw Timeout(description: "timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static var sheet: NSWindow? { NSApp.windows.first { $0.isSheet && $0.isVisible } }

    /// The form's editable text fields, top to bottom: Feature, Name, What you will be able to do, Link, Steps.
    private static func fields(_ sheet: NSWindow) -> [NSTextField] {
        guard let content = sheet.contentView else { return [] }
        var found: [NSTextField] = []
        func walk(_ v: NSView) {
            if let t = v as? NSTextField, t.isEditable, !t.isHidden { found.append(t) }
            for s in v.subviews { walk(s) }
        }
        walk(content)
        return found.sorted { $0.convert($0.bounds, to: content).minY < $1.convert($1.bounds, to: content).minY }
    }

    private static func shoot(_ sheet: NSWindow, _ name: String) throws {
        guard let folder, let view = sheet.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
        say("shot \(url.path)")
    }

    /// Pastes `text` into `field` the way the field editor takes typed or pasted text.
    private static func paste(_ text: String, into field: NSTextField, in sheet: NSWindow) async throws {
        sheet.makeKeyAndOrderFront(nil)
        guard sheet.makeFirstResponder(field), let editor = sheet.firstResponder as? NSTextView else { throw Timeout(description: "the field did not take the keyboard") }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(600)) // the binding writes back and the form lays out again
    }

    /// A Return key press for the sheet, queued with `NSApp.postEvent` like one from the keyboard, so the default button (Save) sees it too.
    private static func pressReturn(in sheet: NSWindow) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                                        context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { NSApp.postEvent(e, atStart: false) }
        }
    }

    private static func run(model: AppModel, open: @escaping (Deliverable) -> Void) async throws {
        NSApp.activate(ignoringOtherApps: true)
        try await wait("the sample board", upTo: 10) { model.canEditDeliverables && !model.snapshot.projects.isEmpty }
        let project = model.snapshot.projects.first ?? ""
        guard let feature = model.boardCards.features(project: project).first(where: { f in !model.book.deliverables.contains { $0.feature == f } }) else {
            stop(1, "FAIL the sample board has no feature without a deliverable")
        }
        let longName = "Pay for an order with a gift card, a store credit and a card together, and see what is left on each one at checkout"
        let pastedName = longName.replacingOccurrences(of: ", and see", with: ",\nand see")
        let longLink = "https://example.com/deliverables/pay-with-a-gift-card-a-store-credit-and-a-card-together/checkout?order=1234567890&step=review&from=probe"
        let pastedLink = longLink.replacingOccurrences(of: "&step", with: "\n&step")

        // S1: a long name wraps onto more lines in the new form.
        open(Deliverable(project: project, feature: feature, name: ""))
        try await wait("the form") { sheet.map { fields($0).count >= 5 } == true }
        guard var form = sheet else { return }
        var f = fields(form)
        let line = f[0].frame.height // Feature: one line, the height a field has before it wraps
        let nameWidth = f[1].frame.width
        try await paste(pastedName, into: f[1], in: form)
        f = fields(form)
        check(f[1].frame.height >= line * 2 - 1 && f[1].frame.width <= nameWidth + 1, "S1",
              "Name wraps: \(Int(f[1].frame.height)) pt tall for a \(Int(line)) pt line, \(Int(f[1].frame.width)) pt wide (was \(Int(nameWidth)))")
        try shoot(form, "S1-name-wraps.png")

        // S3 for Name: Return saves the form, and the saved name is one line.
        pressReturn(in: form)
        let closedName = (try? await wait("Save after Return in Name") { sheet == nil && model.book.deliverables.contains { $0.feature == feature } }) != nil
        let saved = model.book.deliverables.first { $0.feature == feature }
        check(closedName, "S3", "Return in Name saved the form and closed it")
        check(saved?.name == oneLineField(pastedName).trimmingCharacters(in: .whitespaces) && saved?.name.contains(where: \.isNewline) == false, "AC2",
              "saved Name is one line: \(saved?.name ?? "nothing saved")")
        guard let saved else { return }

        // S4: the saved deliverable opens with its long name wrapped.
        open(saved)
        try await wait("the saved deliverable's form") { sheet.map { fields($0).count >= 5 && fields($0)[1].stringValue == saved.name } == true }
        form = sheet!
        try await Task.sleep(for: .milliseconds(400))
        f = fields(form)
        check(f[1].frame.height >= line * 2 - 1, "S4", "the saved name opens wrapped: \(Int(f[1].frame.height)) pt tall")
        try shoot(form, "S4-saved-name-wraps.png")

        // S2: a long link pasted with a line break shows whole, on lines that follow each other.
        let linkWidth = f[3].frame.width
        try await paste(pastedLink, into: f[3], in: form)
        f = fields(form)
        check(f[3].frame.height >= line * 2 - 1 && f[3].frame.width <= linkWidth + 1, "S2",
              "Link wraps: \(Int(f[3].frame.height)) pt tall, \(Int(f[3].frame.width)) pt wide (was \(Int(linkWidth)))")
        try shoot(form, "S2-link-wraps.png")

        // S3 for Link: Return saves, and the saved link is one line and still an address.
        pressReturn(in: form)
        let closedLink = (try? await wait("Save after Return in Link") { sheet == nil && model.book.deliverables.first(where: { $0.id == saved.id })?.link.isEmpty == false }) != nil
        let after = model.book.deliverables.first { $0.id == saved.id }
        check(closedLink, "S3", "Return in Link saved the form and closed it")
        check(after?.link == longLink && after?.url != nil, "AC2", "saved Link is the pasted address on one line: \(after?.link ?? "nothing saved")")
        check(after?.name == saved.name, "S3", "saving the link left the name as it was")
    }
}
