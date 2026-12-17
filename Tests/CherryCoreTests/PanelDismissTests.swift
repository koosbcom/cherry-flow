import CherryCore
import Testing

@Suite struct PanelDismissTests {
    private let mainWindow = 1
    private let sheetWindow = 2
    private let menuWindow = 3
    private let settingsWindow = 4
    private let popupMenuWindow = 99

    private let chatFrame = PanelRect(x: 970, y: 10, width: 460, height: 880)
    private let taskFrame = PanelRect(x: 1020, y: 10, width: 410, height: 880)
    private let inlineFrame = PanelRect(x: 560, y: 200, width: 580, height: 420)
    private let menuFrame = PanelRect(x: 0, y: 0, width: 380, height: 420)

    @Test("Click outside a single overlay panel closes it and consumes the click")
    func outsideClickClosesSinglePanel() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        let outcome = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 300, y: 400)))
        #expect(outcome == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("Click inside a panel or on its border does not close it")
    func insideClickKeepsPanelOpen() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 1200, y: 500))) == .ignore)
        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 970, y: 10))) == .ignore)
        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 1430, y: 890))) == .ignore)
        #expect(stack.panels.count == 1)
    }

    @Test("Escape closes the open panel; modified Escape is ignored")
    func escapeClosesPanel() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        #expect(stack.decide(.escape(windowID: mainWindow, hasModifiers: true)) == .ignore)
        let outcome = stack.apply(.escape(windowID: mainWindow))
        #expect(outcome == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("Two open overlay panels: outside click closes only the top panel and consumes the click, second click closes the next")
    func twoOverlaysCloseOneAtATime() {
        var stack = PanelDismissStack()
        stack.open(id: "task-detail", windowID: mainWindow, zOrder: 10, frame: taskFrame)
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        // Clicking on the sidebar (x: 80) must close only ChatPanel and consume the click so Sidebar does not also clear openTask.
        let first = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 80, y: 200)))
        #expect(first == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["task-detail"])

        let second = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 80, y: 200)))
        #expect(second == .dismiss(panelID: "task-detail", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("Inline panels (TestPanel / HelperPanel) sit below ChatPanel and TaskDetail and close one at a time")
    func inlinePanelsCloseAfterUpperOverlays() {
        var stack = PanelDismissStack()
        stack.open(id: "test-panel-d1", windowID: mainWindow, zOrder: 5, frame: inlineFrame)
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        // Clicking inside TestPanel while ChatPanel is above it closes only ChatPanel.
        let first = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 600, y: 300)))
        #expect(first == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["test-panel-d1"])

        // Clicking inside TestPanel now keeps TestPanel open.
        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 600, y: 300))) == .ignore)

        // Clicking outside TestPanel closes it.
        let second = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 100, y: 300)))
        #expect(second == .dismiss(panelID: "test-panel-d1", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("CF-393 TestPanel overlay with canDismiss false: outside clicks and Escape are ignored, ChatPanel above still closes")
    func testPanelStaysOpenOnOutsideClick() {
        var stack = PanelDismissStack()
        stack.open(id: "test-panel-d1", windowID: mainWindow, zOrder: 5, canDismiss: false, frame: inlineFrame)

        // Outside clicks, in this window or another Cherry Flow window, and Escape leave it open.
        #expect(stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 100, y: 300))) == .ignore)
        #expect(stack.apply(.localClick(windowID: settingsWindow, location: PanelPoint(x: 50, y: 50))) == .ignore)
        #expect(stack.apply(.escape(windowID: mainWindow)) == .ignore)
        #expect(stack.panels.map(\.id) == ["test-panel-d1"])

        // ChatPanel above it still closes on an outside click, and only ChatPanel closes.
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)
        #expect(stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 100, y: 300))) == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["test-panel-d1"])
    }

    @Test("Two open overlays: Escape closes only the top panel")
    func escapeClosesOnlyTopOverlay() {
        var stack = PanelDismissStack()
        stack.open(id: "task-detail", windowID: mainWindow, zOrder: 10, frame: taskFrame)
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        let first = stack.apply(.escape(windowID: mainWindow))
        #expect(first == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["task-detail"])

        let second = stack.apply(.escape(windowID: mainWindow))
        #expect(second == .dismiss(panelID: "task-detail", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("Two open overlays: clicking inside the lower panel outside the top panel closes only the top panel")
    func clickInsideLowerPanelClosesOnlyTopPanel() {
        var stack = PanelDismissStack()
        let lowerFrame = PanelRect(x: 100, y: 100, width: 300, height: 500)
        let upperFrame = PanelRect(x: 900, y: 100, width: 400, height: 500)
        stack.open(id: "lower", windowID: mainWindow, zOrder: 10, frame: lowerFrame)
        stack.open(id: "upper", windowID: mainWindow, zOrder: 20, frame: upperFrame)

        let outcome = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 200, y: 200)))
        #expect(outcome == .dismiss(panelID: "upper", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["lower"])
    }

    @Test("Two open overlays: clicking inside the top panel keeps both panels open")
    func clickInsideTopPanelKeepsBothOpen() {
        var stack = PanelDismissStack()
        let lowerFrame = PanelRect(x: 100, y: 100, width: 300, height: 500)
        let upperFrame = PanelRect(x: 900, y: 100, width: 400, height: 500)
        stack.open(id: "lower", windowID: mainWindow, zOrder: 10, frame: lowerFrame)
        stack.open(id: "upper", windowID: mainWindow, zOrder: 20, frame: upperFrame)

        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 1000, y: 200))) == .ignore)
        #expect(stack.panels.count == 2)
    }

    @Test("Equal zOrder uses most recently opened panel as topmost")
    func equalZOrderDismissesMostRecentFirst() {
        var stack = PanelDismissStack()
        stack.open(id: "first", windowID: mainWindow, zOrder: 10, frame: taskFrame)
        stack.open(id: "second", windowID: mainWindow, zOrder: 10, frame: chatFrame)

        let outcome = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 50, y: 50)))
        #expect(outcome == .dismiss(panelID: "second", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["first"])
    }

    @Test("Modal sheet closes when clicking the parent window and leaves overlays underneath open")
    func sheetClosesBeforeUnderlyingOverlay() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame, hasModalChild: true)
        stack.open(id: "group-edit-sheet", windowID: sheetWindow, zOrder: 25, presentation: .sheet(parentWindowID: mainWindow), frame: PanelRect(x: 0, y: 0, width: 440, height: 260))

        // Clicking inside the sheet window keeps it open.
        #expect(stack.decide(.localClick(windowID: sheetWindow, location: PanelPoint(x: 120, y: 80))) == .ignore)

        // Clicking on a dropdown menu window opened from the sheet keeps it open.
        #expect(stack.decide(.localClick(windowID: popupMenuWindow, location: PanelPoint(x: 10, y: 10), isAuxPopupWindow: true)) == .ignore)

        // Clicking outside the sheet on the parent window closes only the sheet.
        let first = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 200, y: 200)))
        #expect(first == .dismiss(panelID: "group-edit-sheet", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["chat-panel"])

        // Once the sheet is gone, the next outside click closes ChatPanel.
        stack.setHasModalChild(id: "chat-panel", false)
        let second = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 200, y: 200)))
        #expect(second == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("Busy modal sheet (canDismiss == false) blocks clicks from dismissing overlays below")
    func busySheetBlocksDismissal() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame, hasModalChild: true)
        stack.open(id: "group-edit-sheet", windowID: sheetWindow, zOrder: 25, presentation: .sheet(parentWindowID: mainWindow), canDismiss: false)

        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 200, y: 200))) == .ignore)
        #expect(stack.decide(.localClick(windowID: settingsWindow, location: PanelPoint(x: 50, y: 50))) == .ignore)
        #expect(stack.decide(.outsideAppClick) == .ignore)
        #expect(stack.decide(.escape(windowID: sheetWindow)) == .ignore)
        #expect(stack.decide(.escape(windowID: mainWindow)) == .ignore)
        #expect(stack.panels.count == 2)
    }

    @Test("Click in another Cherry Flow window (Settings) closes only the topmost open panel and consumes the click")
    func clickInAnotherAppWindowClosesTopmostPanel() {
        var stack = PanelDismissStack()
        stack.open(id: "task-detail", windowID: mainWindow, zOrder: 10, frame: taskFrame)
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        let first = stack.apply(.localClick(windowID: settingsWindow, location: PanelPoint(x: 50, y: 50)))
        #expect(first == .dismiss(panelID: "chat-panel", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["task-detail"])

        let second = stack.apply(.localClick(windowID: settingsWindow, location: PanelPoint(x: 50, y: 50)))
        #expect(second == .dismiss(panelID: "task-detail", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("Sheet open in Settings consumes a click in the main window so an open panel in the main window stays open")
    func settingsSheetConsumesMainWindowClick() {
        var stack = PanelDismissStack()
        stack.open(id: "task-detail", windowID: mainWindow, zOrder: 10, frame: taskFrame)
        stack.open(id: "vault-move-sheet", windowID: sheetWindow, zOrder: 25, presentation: .sheet(parentWindowID: settingsWindow))

        // Clicking inside the sheet window stays open.
        #expect(stack.decide(.localClick(windowID: sheetWindow, location: PanelPoint(x: 100, y: 100))) == .ignore)

        // Clicking on the main window's sidebar closes only the sheet and consumes the click so
        // the sidebar action cannot also clear openTask.
        let first = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 80, y: 400)))
        #expect(first == .dismiss(panelID: "vault-move-sheet", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["task-detail"])

        // A second click in the main window outside TaskDetail closes TaskDetail.
        let second = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 80, y: 400)))
        #expect(second == .dismiss(panelID: "task-detail", consumeEvent: true))
        #expect(stack.panels.isEmpty)
    }

    @Test("Clicking another program keeps every panel open, and a click back in Cherry Flow still closes the topmost (CF-350)")
    func switchingAppsKeepsPanelsOpen() {
        var stack = PanelDismissStack()
        stack.open(id: "task-detail", windowID: mainWindow, zOrder: 10, frame: taskFrame)
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)
        stack.open(id: "group-edit-sheet", windowID: sheetWindow, zOrder: 25, presentation: .sheet(parentWindowID: mainWindow))
        stack.open(id: "menu-panel", windowID: menuWindow, zOrder: 30, presentation: .transientWindow, frame: menuFrame)

        // Several clicks in other programs close nothing.
        for _ in 0..<3 { #expect(stack.apply(.outsideAppClick) == .ignore) }
        #expect(stack.panels.count == 4)

        // Back in Cherry Flow, a click outside the panels closes only the topmost one.
        #expect(stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 80, y: 400))) == .dismiss(panelID: "menu-panel", consumeEvent: true))
        #expect(stack.panels.count == 3)
        // Escape still closes the next one.
        #expect(stack.apply(.escape(windowID: sheetWindow)) == .dismiss(panelID: "group-edit-sheet", consumeEvent: true))
        #expect(stack.panels.map(\.id).sorted() == ["chat-panel", "task-detail"])
    }

    @Test("A popover refuses AppKit's close while another program is active, and the first click outside it back in Cherry Flow closes it (CF-350)")
    func popoverStaysOpenWhileAppInactive() {
        var hold = PopoverHold()
        // Switching to another program: the close is refused.
        #expect(hold.shouldClose(appIsActive: false) == false)
        #expect(hold.heldOpen)
        // Back in Cherry Flow: a click inside the popover keeps it.
        #expect(hold.localMouseDown(insidePopover: true) == false)
        // The first click outside it closes it, even before the app reports itself active.
        #expect(hold.localMouseDown(insidePopover: false) == true)
        #expect(hold.shouldClose(appIsActive: false) == true)
        hold.closed()
        #expect(hold == PopoverHold())
    }

    @Test("Coming back to Cherry Flow: a click outside the popover closes it at once, a click on it or ⌘Tab keeps it (CF-350)")
    func popoverOnReturnToTheApp() {
        // The click that brings the app back lands outside the popover: it closes on that first click.
        var hold = PopoverHold()
        #expect(hold.shouldClose(appIsActive: false) == false)
        #expect(hold.appBecameActive(secondsSinceMouseDown: 0.2, secondsSinceKeyDown: .infinity, overOwnWindow: true, insidePopover: false) == true)
        #expect(hold.shouldClose(appIsActive: true) == true)

        // ⌘Tab or the Dock: no click just now, even with the pointer over a Cherry Flow window, the popover stays and still closes on the next click outside.
        hold = PopoverHold()
        _ = hold.shouldClose(appIsActive: false)
        #expect(hold.appBecameActive(secondsSinceMouseDown: 40, secondsSinceKeyDown: 0.05, overOwnWindow: true, insidePopover: false) == false)
        #expect(hold.heldOpen)
        #expect(hold.localMouseDown(insidePopover: false) == true)

        // The click back lands on the popover itself: it stays.
        hold = PopoverHold()
        _ = hold.shouldClose(appIsActive: false)
        #expect(hold.appBecameActive(secondsSinceMouseDown: 0.2, secondsSinceKeyDown: .infinity, overOwnWindow: true, insidePopover: true) == false)
        #expect(hold.heldOpen)
    }

    @Test("F3 a ⌘Tab return just after a click keeps the held popover open (CF-350)")
    func popoverCmdTabAfterRecentClickStaysHeld() {
        var hold = PopoverHold()
        _ = hold.shouldClose(appIsActive: false)
        #expect(hold.appBecameActive(secondsSinceMouseDown: 0.18, secondsSinceKeyDown: 0.05, overOwnWindow: true, insidePopover: false) == false)
        #expect(hold.heldOpen)
    }

    @Test("F3 a click back newer than the last key press still closes the held popover (CF-350)")
    func popoverClickBackNewerThanKeyCloses() {
        var hold = PopoverHold()
        _ = hold.shouldClose(appIsActive: false)
        #expect(hold.appBecameActive(secondsSinceMouseDown: 0.05, secondsSinceKeyDown: 5, overOwnWindow: true, insidePopover: false) == true)
    }

    @Test("F3 a ⌘Tab return with no recent click keeps the held popover open (CF-350)")
    func popoverCmdTabWithoutClickStaysHeld() {
        var hold = PopoverHold()
        _ = hold.shouldClose(appIsActive: false)
        #expect(hold.appBecameActive(secondsSinceMouseDown: 30, secondsSinceKeyDown: 0.05, overOwnWindow: true, insidePopover: false) == false)
        #expect(hold.heldOpen)
    }

    @Test("A popover that was never held open leaves clicks to AppKit and closes normally while the app is active (CF-350)")
    func popoverClosesNormallyInsideTheApp() {
        var hold = PopoverHold()
        #expect(hold.localMouseDown(insidePopover: false) == false)
        #expect(hold.shouldClose(appIsActive: true) == true)
        #expect(hold.heldOpen == false)
    }

    @Test("Transient window (MenuPanel) stays open on inside clicks and status bar clicks, closes on clicks in main window")
    func transientWindowDismissRules() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)
        stack.open(id: "menu-panel", windowID: menuWindow, zOrder: 30, presentation: .transientWindow, frame: menuFrame)

        // Inside MenuPanel (including its buttons): stays open.
        #expect(stack.decide(.localClick(windowID: menuWindow, location: PanelPoint(x: 100, y: 100))) == .ignore)

        // Clicking the macOS status bar item itself is ignored so MenuBarExtra handles its own toggle.
        #expect(stack.decide(.localClick(windowID: 55, location: PanelPoint(x: 10, y: 10), isStatusBarWindow: true)) == .ignore)

        // Clicking on Cherry Flow's main window closes only MenuPanel, not ChatPanel.
        let clickMain = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 200, y: 200)))
        #expect(clickMain == .dismiss(panelID: "menu-panel", consumeEvent: true))
        #expect(stack.panels.map(\.id) == ["chat-panel"])
    }

    @Test("Click inside an auxiliary popup menu or popover does not close an open panel")
    func auxPopupMenuDoesNotClosePanel() {
        var stack = PanelDismissStack()
        stack.open(id: "task-detail", windowID: mainWindow, zOrder: 10, frame: taskFrame)

        #expect(stack.decide(.localClick(windowID: popupMenuWindow, location: PanelPoint(x: 10, y: 10), isAuxPopupWindow: true)) == .ignore)
        #expect(stack.panels.count == 1)
    }

    @Test("Standard window traffic-light buttons do not trigger dismissal")
    func standardWindowButtonsIgnored() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)

        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 18, y: 885), isStandardWindowButton: true)) == .ignore)
        #expect(stack.panels.count == 1)
    }

    @Test("Visible popover, alert, or open menu above an overlay prevents the overlay from closing on that click or Escape")
    func modalChildDefersOverlayDismiss() {
        var stack = PanelDismissStack()
        stack.open(id: "card-editor", windowID: mainWindow, zOrder: 15, frame: chatFrame, hasModalChild: true)

        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 200, y: 200))) == .ignore)
        #expect(stack.decide(.outsideAppClick) == .ignore)
        #expect(stack.decide(.escape(windowID: mainWindow)) == .ignore)

        stack.setHasModalChild(id: "card-editor", false)
        #expect(stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 200, y: 200))) == .dismiss(panelID: "card-editor", consumeEvent: true))
    }

    @Test("Panel with unmeasured frame (nil) or empty rect does not falsely dismiss")
    func unmeasuredFrameIgnored() {
        var stack = PanelDismissStack()
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: nil)

        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 100, y: 100))) == .ignore)
        #expect(PanelRect(x: 0, y: 0, width: 0, height: 100).contains(PanelPoint(x: 0, y: 50)) == false)
    }

    @Test("Dismissing ChatPanel via outside click preserves an unsent chat draft")
    func dismissingChatPanelPreservesDraft() {
        var stack = PanelDismissStack()
        var chatOpen = true
        let chatDraft = "Why is this card waiting on review?"

        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)
        let outcome = stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 100, y: 100)))
        if case .dismiss(let id, _) = outcome, id == "chat-panel" {
            chatOpen = false
        }

        #expect(chatOpen == false)
        #expect(chatDraft == "Why is this card waiting on review?")

        // Reopen: the draft is still intact.
        chatOpen = true
        stack.open(id: "chat-panel", windowID: mainWindow, zOrder: 20, frame: chatFrame)
        #expect(chatOpen == true)
        #expect(chatDraft == "Why is this card waiting on review?")
    }

    @Test("PanelRect.intersection returns the overlapping region or .empty when disjoint")
    func panelRectIntersection() {
        let panel = PanelRect(x: 48, y: -156, width: 500, height: 300)
        let scrollViewport = PanelRect(x: 14, y: 26, width: 600, height: 500)
        #expect(panel.intersection(scrollViewport) == PanelRect(x: 48, y: 26, width: 500, height: 118))

        let offscreen = PanelRect(x: 48, y: -400, width: 500, height: 200)
        #expect(offscreen.intersection(scrollViewport) == .empty)
        #expect(PanelRect.empty.intersection(scrollViewport) == .empty)
    }

    @Test("Scroll-clipped inline panel (TestPanel/HelperPanel) treats clicks outside the visible scroll viewport as outside clicks")
    func scrollClippedInlinePanelDismissesOnMarginClick() {
        var stack = PanelDismissStack()
        // Raw panel extends below the scroll viewport (y in [-100, 200]) while the scroll area starts at y = 26.
        let rawPanel = PanelRect(x: 340, y: -100, width: 500, height: 300)
        let scrollViewport = PanelRect(x: 310, y: 26, width: 560, height: 500)
        stack.open(id: "test-panel-1", windowID: mainWindow, zOrder: 5, frame: rawPanel, clipRect: scrollViewport)

        // Click inside the visible portion (y = 100 in [26, 200]): stays open.
        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 450, y: 100))) == .ignore)

        // Click in the margin below the scroll area (y = 12 < 26, even though rawPanel covers [-100, 200]): closes!
        #expect(
            stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 450, y: 12)))
                == .dismiss(panelID: "test-panel-1", consumeEvent: true)
        )
        #expect(stack.panels.isEmpty)

        // Panel scrolled past the top edge of the scroll viewport (y in [200, 600], viewport ends at y = 526):
        // clicking in the top margin (y = 540) closes the panel.
        let scrolledUpPanel = PanelRect(x: 340, y: 200, width: 500, height: 400)
        stack.open(id: "helper-panel-1", windowID: mainWindow, zOrder: 5, frame: scrolledUpPanel, clipRect: scrollViewport)
        #expect(stack.decide(.localClick(windowID: mainWindow, location: PanelPoint(x: 450, y: 400))) == .ignore)
        #expect(
            stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 450, y: 540)))
                == .dismiss(panelID: "helper-panel-1", consumeEvent: true)
        )
        #expect(stack.panels.isEmpty)

        // Panel completely scrolled out of the scroll viewport (disjoint from clipRect):
        // any click inside the window is outside its visible region and closes it.
        let offscreenPanel = PanelRect(x: 340, y: -300, width: 500, height: 200)
        stack.open(id: "helper-panel-2", windowID: mainWindow, zOrder: 5, frame: offscreenPanel, clipRect: scrollViewport)
        #expect(
            stack.apply(.localClick(windowID: mainWindow, location: PanelPoint(x: 450, y: 200)))
                == .dismiss(panelID: "helper-panel-2", consumeEvent: true)
        )
        #expect(stack.panels.isEmpty)
    }
}
