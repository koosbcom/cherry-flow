import AppKit
import CherryCore
import SwiftUI

/// Visual stacking levels for dismissible panels so a higher panel always closes before one behind it.
enum PanelLayer {
    static let inlinePanel = 5
    static let taskDetail = 10
    static let inspector = 15
    static let chat = 20
    static let sheet = 25
    static let menuBar = 30
}

/// How a SwiftUI panel is hosted on screen for outside-click detection.
enum PanelKind {
    /// Drawn inside its host window (e.g. ChatPanel, TaskDetail, TestPanel, HelperPanel, CardEditor).
    case overlay
    /// Presented via `.sheet(...)` as an attached modal sheet window.
    case sheet
    /// Presented in its own transient floating window (e.g. MenuPanel in MenuBarExtra).
    case transientWindow
}

extension View {
    /// Dismisses this panel when the user clicks outside it or presses Escape.
    /// When multiple panels are open at once, only the topmost panel handles the event.
    func dismissOnOutsideClick(
        id: String,
        isPresented: @escaping () -> Bool = { true },
        kind: PanelKind = .overlay,
        zOrder: Int = 0,
        canDismiss: @escaping () -> Bool = { true },
        dismissOnEscape: Bool = true,
        dismiss: @escaping () -> Void
    ) -> some View {
        modifier(DismissOnOutsideClickModifier(
            id: id,
            isPresented: isPresented,
            kind: kind,
            zOrder: zOrder,
            canDismiss: canDismiss,
            dismissOnEscape: dismissOnEscape,
            dismiss: dismiss
        ))
    }
}

private struct DismissOnOutsideClickModifier: ViewModifier {
    let id: String
    let isPresented: () -> Bool
    let kind: PanelKind
    let zOrder: Int
    let canDismiss: () -> Bool
    let dismissOnEscape: Bool
    let dismiss: () -> Void

    func body(content: Content) -> some View {
        content.background(
            PanelAnchorView(
                id: id,
                isPresented: isPresented,
                kind: kind,
                zOrder: zOrder,
                canDismiss: canDismiss,
                dismissOnEscape: dismissOnEscape,
                dismiss: dismiss
            )
            .allowsHitTesting(false)
        )
    }
}

/// Transparent zero-hit-test view that reports the panel's live NSWindow and bounds to `PanelDismissCoordinator`.
private final class PassthroughAnchorView: NSView {
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct PanelAnchorView: NSViewRepresentable {
    let id: String
    let isPresented: () -> Bool
    let kind: PanelKind
    let zOrder: Int
    let canDismiss: () -> Bool
    let dismissOnEscape: Bool
    let dismiss: () -> Void

    final class Coordinator {
        let token = UUID()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PassthroughAnchorView {
        let view = PassthroughAnchorView()
        PanelDismissCoordinator.shared.register(
            token: context.coordinator.token,
            id: id,
            view: view,
            kind: kind,
            zOrder: zOrder,
            isPresented: isPresented,
            canDismiss: canDismiss,
            dismissOnEscape: dismissOnEscape,
            dismiss: dismiss
        )
        return view
    }

    func updateNSView(_ nsView: PassthroughAnchorView, context: Context) {
        PanelDismissCoordinator.shared.update(
            token: context.coordinator.token,
            id: id,
            view: nsView,
            kind: kind,
            zOrder: zOrder,
            isPresented: isPresented,
            canDismiss: canDismiss,
            dismissOnEscape: dismissOnEscape,
            dismiss: dismiss
        )
    }

    static func dismantleNSView(_ nsView: PassthroughAnchorView, coordinator: Coordinator) {
        PanelDismissCoordinator.shared.unregister(token: coordinator.token)
    }
}

/// Coordinates outside-click and Escape dismissal across all open panels, delegating every decision to CherryCore.
@MainActor
final class PanelDismissCoordinator {
    static let shared = PanelDismissCoordinator()

    private struct Entry {
        let token: UUID
        var id: String
        let sequence: Int
        weak var view: NSView?
        var kind: PanelKind
        var zOrder: Int
        var isPresented: () -> Bool
        var canDismiss: () -> Bool
        var dismissOnEscape: Bool
        var dismiss: () -> Void
    }

    private var entries: [UUID: Entry] = [:]
    private var nextSequence = 0
    private var localMonitor: Any?
    private var globalMonitor: Any?

    func register(
        token: UUID,
        id: String,
        view: NSView,
        kind: PanelKind,
        zOrder: Int,
        isPresented: @escaping () -> Bool,
        canDismiss: @escaping () -> Bool,
        dismissOnEscape: Bool,
        dismiss: @escaping () -> Void
    ) {
        nextSequence += 1
        entries[token] = Entry(
            token: token,
            id: id,
            sequence: nextSequence,
            view: view,
            kind: kind,
            zOrder: zOrder,
            isPresented: isPresented,
            canDismiss: canDismiss,
            dismissOnEscape: dismissOnEscape,
            dismiss: dismiss
        )
        syncMonitors()
    }

    func update(
        token: UUID,
        id: String,
        view: NSView,
        kind: PanelKind,
        zOrder: Int,
        isPresented: @escaping () -> Bool,
        canDismiss: @escaping () -> Bool,
        dismissOnEscape: Bool,
        dismiss: @escaping () -> Void
    ) {
        if var existing = entries[token] {
            existing.id = id
            existing.view = view
            existing.kind = kind
            existing.zOrder = zOrder
            existing.isPresented = isPresented
            existing.canDismiss = canDismiss
            existing.dismissOnEscape = dismissOnEscape
            existing.dismiss = dismiss
            entries[token] = existing
            syncMonitors()
        } else {
            register(
                token: token,
                id: id,
                view: view,
                kind: kind,
                zOrder: zOrder,
                isPresented: isPresented,
                canDismiss: canDismiss,
                dismissOnEscape: dismissOnEscape,
                dismiss: dismiss
            )
        }
    }

    func unregister(token: UUID) {
        entries.removeValue(forKey: token)
        syncMonitors()
    }

    private func syncMonitors() {
        let needsMonitors = !entries.isEmpty

        if needsMonitors, localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    // Never coalesce nil back to `event`: nil tells AppKit to consume the click/Escape.
                    guard let self else { return event }
                    return self.handleLocalEvent(event)
                }
            }
        } else if !needsMonitors, let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }

        if needsMonitors, globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleOutsideAppClick()
                }
            }
        } else if !needsMonitors, let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
    }

    private func windowID(_ window: NSWindow) -> Int {
        Int(bitPattern: ObjectIdentifier(window))
    }

    private func isAnyMenuWindowVisible(excluding ownWindowIDs: Set<Int>) -> Bool {
        NSApp.windows.contains { window in
            guard window.isVisible, !ownWindowIDs.contains(windowID(window)) else { return false }
            let name = NSStringFromClass(type(of: window))
            return name.contains("Menu") && !name.contains("MenuBarExtra")
        }
    }

    private func isStandardWindowButtonClick(window: NSWindow, locationInWindow: NSPoint) -> Bool {
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(type), !button.isHidden {
                let rect = button.convert(button.bounds, to: nil)
                if rect.contains(locationInWindow) { return true }
            }
        }
        return false
    }

    private func isStatusBarWindow(_ window: NSWindow, excluding ownWindowIDs: Set<Int>) -> Bool {
        guard !ownWindowIDs.contains(windowID(window)) else { return false }
        return window.level == .statusBar || NSStringFromClass(type(of: window)).contains("StatusBar")
    }

    /// True for popup menus, context menus, popovers, or auxiliary floating popups that belong to a control.
    private func isAuxPopupWindow(_ window: NSWindow, excluding ownWindowIDs: Set<Int>) -> Bool {
        guard !ownWindowIDs.contains(windowID(window)) else { return false }
        let name = NSStringFromClass(type(of: window))
        if (name.contains("Menu") && !name.contains("MenuBarExtra")) || name.contains("Popover") {
            return true
        }
        return window.level.rawValue >= Int(CGWindowLevelForKey(.popUpMenuWindow))
    }

    /// Computes the visible clipping rectangle for `view` in window coordinates by intersecting
    /// enclosing clipping containers (such as a `ScrollView`'s clip view) and `view.visibleRect`.
    private func clipRect(for view: NSView) -> PanelRect? {
        var clip: NSRect?
        var current = view.superview
        while let ancestor = current {
            if let clipView = ancestor as? NSClipView {
                let rect = clipView.convert(clipView.documentVisibleRect, to: nil)
                clip = clip.map { $0.intersection(rect) } ?? rect
            } else if ancestor.clipsToBounds || ancestor is NSScrollView {
                let rect = ancestor.convert(ancestor.bounds, to: nil)
                clip = clip.map { $0.intersection(rect) } ?? rect
            }
            current = ancestor.superview
        }
        let visible = view.visibleRect
        if !visible.isNull {
            let visibleInWindow = view.convert(visible, to: nil)
            clip = clip.map { $0.intersection(visibleInWindow) } ?? visibleInWindow
        }
        guard let clip else { return nil }
        if clip.isNull || clip.isEmpty {
            return .empty
        }
        return PanelRect(x: clip.origin.x, y: clip.origin.y, width: clip.size.width, height: clip.size.height)
    }

    /// Builds a live snapshot of all visible open panels, deduplicated by logical panel id (newest wins).
    private func snapshot() -> (panels: [OpenPanel], actions: [String: () -> Void], ownWindowIDs: Set<Int>) {
        var latestByID: [String: (entry: Entry, view: NSView, window: NSWindow)] = [:]
        for entry in entries.values {
            guard entry.isPresented(),
                  let view = entry.view,
                  let window = view.window,
                  window.isVisible,
                  !view.isHiddenOrHasHiddenAncestor else { continue }
            if let current = latestByID[entry.id], current.entry.sequence > entry.sequence {
                continue
            }
            latestByID[entry.id] = (entry, view, window)
        }

        let ownWindowIDs = Set(latestByID.values.map { windowID($0.window) })
        let menuOpen = isAnyMenuWindowVisible(excluding: ownWindowIDs)
        let modalWindow = NSApp.modalWindow

        var panels: [OpenPanel] = []
        var actions: [String: () -> Void] = [:]
        panels.reserveCapacity(latestByID.count)

        for (id, item) in latestByID {
            let entry = item.entry
            let view = item.view
            let window = item.window
            let winID = windowID(window)

            let presentation: PanelPresentation
            switch entry.kind {
            case .overlay:
                presentation = .overlay
            case .sheet:
                if let parent = window.sheetParent {
                    presentation = .sheet(parentWindowID: windowID(parent))
                } else {
                    presentation = .overlay
                }
            case .transientWindow:
                presentation = .transientWindow
            }

            let bounds = view.bounds
            let frame: PanelRect?
            let clip: PanelRect?
            if bounds.width > 0 && bounds.height > 0 {
                let rect = view.convert(bounds, to: nil)
                frame = PanelRect(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
                clip = clipRect(for: view)
            } else {
                frame = nil
                clip = nil
            }

            let hasAttachedSheet = window.attachedSheet?.isVisible == true
            let hasPopover = (window.childWindows ?? []).contains { child in
                child.isVisible
                    && !ownWindowIDs.contains(windowID(child))
                    && NSStringFromClass(type(of: child)).contains("Popover")
            }
            let hasOtherModal = modalWindow != nil && modalWindow !== window
            let hasModalChild = hasAttachedSheet || hasPopover || hasOtherModal || menuOpen

            panels.append(OpenPanel(
                id: id,
                windowID: winID,
                zOrder: entry.zOrder,
                sequence: entry.sequence,
                presentation: presentation,
                canDismiss: entry.canDismiss(),
                dismissOnEscape: entry.dismissOnEscape,
                frame: frame,
                clipRect: clip,
                hasModalChild: hasModalChild
            ))
            actions[id] = entry.dismiss
        }

        return (panels, actions, ownWindowIDs)
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        let (panels, actions, ownWindowIDs) = snapshot()
        guard !panels.isEmpty else { return event }

        let input: PanelDismissInput
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard let window = event.window else { return event }
            let pt = PanelPoint(x: event.locationInWindow.x, y: event.locationInWindow.y)
            input = .localClick(
                windowID: windowID(window),
                location: pt,
                isStandardWindowButton: isStandardWindowButtonClick(window: window, locationInWindow: event.locationInWindow),
                isStatusBarWindow: isStatusBarWindow(window, excluding: ownWindowIDs),
                isAuxPopupWindow: isAuxPopupWindow(window, excluding: ownWindowIDs)
            )
        case .keyDown:
            // Virtual key code 53 is Escape across macOS keyboard layouts.
            guard event.keyCode == 53 else { return event }
            guard let window = event.window ?? NSApp.keyWindow else { return event }
            let hasModifiers = !event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            input = .escape(windowID: windowID(window), hasModifiers: hasModifiers)
        default:
            return event
        }

        switch decidePanelDismiss(panels: panels, input: input) {
        case .ignore:
            return event
        case .dismiss(let panelID, let consumeEvent):
            if let action = actions[panelID] {
                // Defer past AppKit's event-monitor callback so sheet/window teardown never re-enters sendEvent.
                DispatchQueue.main.async { action() }
            }
            return consumeEvent ? nil : event
        }
    }

    private func handleOutsideAppClick() {
        let (panels, actions, _) = snapshot()
        guard !panels.isEmpty else { return }
        if case .dismiss(let panelID, _) = decidePanelDismiss(panels: panels, input: .outsideAppClick),
           let action = actions[panelID] {
            DispatchQueue.main.async { action() }
        }
    }
}
