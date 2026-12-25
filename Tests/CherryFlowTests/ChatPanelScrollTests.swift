import AppKit
import SwiftUI
import Testing
@testable import CherryCore
@testable import CherryFlow

/// CF-505: UI tests driving the real `RootView` and `ChatPanel` inside an AppKit window to verify final scroll offsets.
@Suite(.serialized) @MainActor struct ChatPanelScrollTests {
    private let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

    private func makeTurns(count: Int) -> [ChatTurn] {
        (1...count).map { index in
            let answer: String
            if index == count {
                answer = (1...8)
                    .map { "Line \($0) of the final reply in turn \(index) explaining the full board state clearly." }
                    .joined(separator: "\n")
            } else if index.isMultiple(of: 3) {
                answer = String(
                    repeating: "Detailed explanation for turn \(index) covering the board state and vault notes. ",
                    count: 8
                )
            } else {
                answer = "Short answer for turn \(index)."
            }
            let blocks: [ExplainBlock]? = index == count
                ? [.note("Final line of the latest reply that must stay completely visible at the bottom of the chat.")]
                : nil
            return ChatTurn(
                id: "turn-\(index)",
                question: "Question \(index): what happened on this card?",
                context: context,
                answer: answer,
                blocks: blocks,
                pending: false
            )
        }
    }

    private func hostRoot(_ model: AppModel) -> (window: NSWindow, hosting: NSHostingView<AnyView>) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let hosting = NSHostingView(rootView: AnyView(RootView().environment(model).preferredColorScheme(.dark)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "main")
        window.contentView = hosting
        window.orderBack(nil)
        window.layoutIfNeeded()
        return (window, hosting)
    }

    // Let SwiftUI and the scroll tracker finish their main-actor work between events.
    private func pump(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func chatScrollView(in root: NSView, windowWidth: CGFloat) -> NSScrollView? {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let sv = view as? NSScrollView {
                found.append(sv)
            }
            for sub in view.subviews {
                walk(sub)
            }
        }
        walk(root)
        return found.first { sv in
            let rect = sv.convert(sv.bounds, to: nil)
            return rect.width >= 420 && rect.width <= 470 && rect.height >= 350 && rect.maxX >= windowWidth - 40
        }
    }

    private func distanceFromBottom(_ scrollView: NSScrollView) -> CGFloat {
        let visible = scrollView.documentVisibleRect
        let document = scrollView.documentView?.bounds ?? .zero
        let maxY = max(0, document.height - visible.height)
        let flipped = scrollView.documentView?.isFlipped ?? true
        return flipped ? max(0, maxY - visible.origin.y) : max(0, visible.origin.y)
    }

    /// Trackpad scrolls carry a phase so SwiftUI can distinguish them from programmatic movement.
    private func wheelScrollUp(_ scrollView: NSScrollView, deltaY: Int32 = 300, steps: Int = 20) async throws {
        func send(_ phase: CGScrollPhase, delta: Int32) async throws {
            let cg = try #require(CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: delta,
                wheel2: 0,
                wheel3: 0
            ))
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            scrollView.scrollWheel(with: try #require(NSEvent(cgEvent: cg)))
            await pump(0.02)
        }

        try await send(.began, delta: 0)
        for _ in 0..<steps {
            try await send(.changed, delta: deltaY)
        }
        try await send(.ended, delta: 0)
    }

    @Test("CF-505 F1 returning from New Feature in a 26-turn chat lands at the bottom") func returnFromNewFeatureLandsAtBottom() async throws {
        let model = AppModel(sample: true)
        await model.start()?.value
        model.chat = ChatSession(id: "sess-26", turns: makeTurns(count: 26))
        model.chatOpen = true

        let (window, hosting) = hostRoot(model)
        defer { window.close() }
        await pump(1.0)

        let scrollView = try #require(chatScrollView(in: hosting, windowWidth: window.frame.width))
        #expect(distanceFromBottom(scrollView) <= 1.0, "initial open gap=\(distanceFromBottom(scrollView))")

        // Scroll up to the top of the 26-turn conversation via real wheel events.
        try await wheelScrollUp(scrollView)
        await pump(0.4)
        #expect(distanceFromBottom(scrollView) > 1000, "expected scrolled up before opening New Feature")

        // Open New Feature and return to the chat with default animations enabled.
        model.openFeatureFlow()
        window.toolbar?.isVisible = false
        await pump(1.0)
        #expect(model.featureOpen)

        model.closeFeatureFlow()
        window.toolbar?.isVisible = true
        await pump(2.0)

        let finalScrollView = try #require(chatScrollView(in: hosting, windowWidth: window.frame.width))
        let finalGap = distanceFromBottom(finalScrollView)
        #expect(finalGap <= 1.0, "after returning from New Feature, gap from bottom was \(finalGap) pt")

        // Repeat a second scroll-up + New Feature return cycle to confirm repeated returns still land at the bottom.
        try await wheelScrollUp(finalScrollView, deltaY: 220, steps: 10)
        await pump(0.4)
        #expect(distanceFromBottom(finalScrollView) > 500, "expected scrolled up before second New Feature trip")

        model.openFeatureFlow()
        await pump(0.9)
        model.closeFeatureFlow()
        await pump(1.5)

        let secondGap = distanceFromBottom(finalScrollView)
        #expect(secondGap <= 1.0, "after second return from New Feature, gap from bottom was \(secondGap) pt")
    }

    @Test("CF-505 closing and reopening a 26-turn chat returns to the bottom") func closeAndReopenLandsAtBottom() async throws {
        let model = AppModel(sample: true)
        await model.start()?.value
        model.chat = ChatSession(id: "sess-26", turns: makeTurns(count: 26))
        model.chatOpen = true

        let (window, hosting) = hostRoot(model)
        defer { window.close() }
        await pump(1.0)

        let scrollView = try #require(chatScrollView(in: hosting, windowWidth: window.frame.width))
        try await wheelScrollUp(scrollView)
        await pump(0.4)
        #expect(distanceFromBottom(scrollView) > 1000)

        model.chatOpen = false
        await pump(0.6)
        model.chatOpen = true
        await pump(1.5)

        let reopenedScrollView = try #require(chatScrollView(in: hosting, windowWidth: window.frame.width))
        let finalGap = distanceFromBottom(reopenedScrollView)
        #expect(finalGap <= 1.0, "after reopening chat, gap from bottom was \(finalGap) pt")
    }

    @Test("CF-505 opening while loading then receiving 26 messages positions at the bottom") func asyncLoadLandsAtBottom() async throws {
        let model = AppModel(sample: true)
        await model.start()?.value
        model.chat = ChatSession(working: true)
        model.chatOpen = true

        let (window, hosting) = hostRoot(model)
        defer { window.close() }
        await pump(0.5)

        model.chat = ChatSession(id: "sess-loaded", turns: makeTurns(count: 26), working: false)
        await pump(1.5)

        let scrollView = try #require(chatScrollView(in: hosting, windowWidth: window.frame.width))
        let finalGap = distanceFromBottom(scrollView)
        #expect(finalGap <= 1.0, "after messages finished loading, gap from bottom was \(finalGap) pt")
    }

    @Test("CF-505 manual scroll up after opening stays where the user scrolled") func manualScrollUpIsNotHijacked() async throws {
        let model = AppModel(sample: true)
        await model.start()?.value
        model.chat = ChatSession(id: "sess-26", turns: makeTurns(count: 26))
        model.chatOpen = true

        let (window, hosting) = hostRoot(model)
        defer { window.close() }
        await pump(1.2)

        let scrollView = try #require(chatScrollView(in: hosting, windowWidth: window.frame.width))
        #expect(distanceFromBottom(scrollView) <= 1.0)

        try await wheelScrollUp(scrollView, deltaY: 200, steps: 8)
        await pump(1.2)
        #expect(distanceFromBottom(scrollView) > 500, "manual scroll up should stay above the bottom")
    }
}
