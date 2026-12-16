import Foundation

/// A point in window coordinates (points). Kept independent of CoreGraphics so CherryCore builds on Linux.
public struct PanelPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// A rectangle in window coordinates (points).
public struct PanelRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// An empty rectangle that contains no points (for example, a measured panel scrolled completely out of view).
    public static let empty = PanelRect(x: 0, y: 0, width: 0, height: 0)

    /// True when `point` lies inside or on the boundary of a non-empty rectangle.
    public func contains(_ point: PanelPoint) -> Bool {
        guard width > 0, height > 0 else { return false }
        return point.x >= x && point.x <= x + width
            && point.y >= y && point.y <= y + height
    }

    /// Returns the overlapping area of two rectangles, or `.empty` when either is empty or they do not overlap.
    public func intersection(_ other: PanelRect) -> PanelRect {
        guard width > 0, height > 0, other.width > 0, other.height > 0 else { return .empty }
        let minX = max(x, other.x)
        let minY = max(y, other.y)
        let maxX = min(x + width, other.x + other.width)
        let maxY = min(y + height, other.y + other.height)
        guard maxX > minX, maxY > minY else { return .empty }
        return PanelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// How an open panel relates to its window for outside-click and stacking rules.
public enum PanelPresentation: Equatable, Sendable {
    /// Drawn inside a host window (e.g. ChatPanel, TaskDetail, TestPanel, HelperPanel, CardEditor).
    case overlay
    /// Presented as an attached modal sheet on top of a parent window.
    case sheet(parentWindowID: Int)
    /// Presented in its own floating transient window (e.g. MenuPanel in MenuBarExtra).
    case transientWindow

    /// Stacking tier: transient floating windows sit above sheets, which sit above in-window overlays.
    var layerRank: Int {
        switch self {
        case .overlay: return 1
        case .sheet: return 2
        case .transientWindow: return 3
        }
    }
}

/// Snapshot of one currently open panel, used to decide whether an input event closes it.
public struct OpenPanel: Equatable, Sendable {
    public var id: String
    public var windowID: Int
    public var zOrder: Int
    public var sequence: Int
    public var presentation: PanelPresentation
    public var canDismiss: Bool
    public var dismissOnEscape: Bool
    /// Frame in `windowID`'s coordinate space. `nil` before initial layout completes.
    public var frame: PanelRect?
    /// Optional visible clipping region in `windowID`'s coordinate space (e.g. an enclosing scroll view's viewport).
    public var clipRect: PanelRect?
    /// True when a modal sheet, alert, popover, or menu is currently open above this panel's window.
    public var hasModalChild: Bool

    public init(
        id: String,
        windowID: Int,
        zOrder: Int = 0,
        sequence: Int = 0,
        presentation: PanelPresentation = .overlay,
        canDismiss: Bool = true,
        dismissOnEscape: Bool = true,
        frame: PanelRect? = nil,
        clipRect: PanelRect? = nil,
        hasModalChild: Bool = false
    ) {
        self.id = id
        self.windowID = windowID
        self.zOrder = zOrder
        self.sequence = sequence
        self.presentation = presentation
        self.canDismiss = canDismiss
        self.dismissOnEscape = dismissOnEscape
        self.frame = frame
        self.clipRect = clipRect
        self.hasModalChild = hasModalChild
    }

    /// Visible hit-test frame in `windowID`'s coordinate space: `frame` intersected with `clipRect` when present.
    /// Returns `nil` only when `frame` itself has not been measured yet.
    public var hitFrame: PanelRect? {
        guard let frame else { return nil }
        guard let clipRect else { return frame }
        return frame.intersection(clipRect)
    }
}

/// An input event that might dismiss an open panel.
public enum PanelDismissInput: Equatable, Sendable {
    /// A mouse-down inside one of the app's windows.
    case localClick(
        windowID: Int,
        location: PanelPoint,
        isStandardWindowButton: Bool = false,
        isStatusBarWindow: Bool = false,
        isAuxPopupWindow: Bool = false
    )
    /// A mouse-down outside the app (desktop or another application). Never closes a panel: switching apps keeps
    /// every panel open until the user is back in Cherry Flow and clicks outside it there (CF-350).
    case outsideAppClick
    /// Escape pressed while `windowID` is the active window.
    case escape(
        windowID: Int,
        hasModifiers: Bool = false
    )
}

/// Decision for a single input event: ignore it, or dismiss one specific panel.
public enum PanelDismissOutcome: Equatable, Sendable {
    case ignore
    case dismiss(panelID: String, consumeEvent: Bool)
}

/// Orders panels from topmost to bottommost: presentation tier first, then explicit `zOrder`, then recency (`sequence`).
public func orderedOpenPanels(_ panels: [OpenPanel]) -> [OpenPanel] {
    panels.sorted { lhs, rhs in
        if lhs.presentation.layerRank != rhs.presentation.layerRank {
            return lhs.presentation.layerRank > rhs.presentation.layerRank
        }
        if lhs.zOrder != rhs.zOrder {
            return lhs.zOrder > rhs.zOrder
        }
        return lhs.sequence > rhs.sequence
    }
}

/// Pure decision function: given all currently open panels and one input event, decides whether to dismiss
/// the single topmost matching panel or ignore the event. Never dismisses more than one panel per event.
public func decidePanelDismiss(panels: [OpenPanel], input: PanelDismissInput) -> PanelDismissOutcome {
    guard !panels.isEmpty else { return .ignore }
    let ordered = orderedOpenPanels(panels)

    switch input {
    case .outsideAppClick:
        // Clicking another program only moves focus away; the user is not done with the panel (CF-350).
        return .ignore

    case .localClick(let windowID, let location, let isStandardWindowButton, let isStatusBarWindow, let isAuxPopupWindow):
        if isStandardWindowButton || isStatusBarWindow || isAuxPopupWindow {
            return .ignore
        }
        // Only the single topmost open panel handles the click so at most one panel closes per click.
        guard let top = ordered.first else { return .ignore }
        if top.hasModalChild { return .ignore }

        switch top.presentation {
        case .transientWindow:
            if windowID == top.windowID {
                guard let frame = top.hitFrame else { return .ignore }
                if frame.contains(location) { return .ignore }
                return top.canDismiss ? .dismiss(panelID: top.id, consumeEvent: true) : .ignore
            } else {
                return top.canDismiss ? .dismiss(panelID: top.id, consumeEvent: true) : .ignore
            }

        case .sheet(let parentWindowID):
            if windowID == top.windowID {
                // Any click inside the sheet window stays inside the sheet and blocks overlays below.
                return .ignore
            }
            if windowID == parentWindowID {
                return top.canDismiss ? .dismiss(panelID: top.id, consumeEvent: true) : .ignore
            }
            // Click in another app window outside the sheet consumes the click so only this sheet closes
            // and the click does not also activate a control that dismisses a panel below.
            return top.canDismiss ? .dismiss(panelID: top.id, consumeEvent: true) : .ignore

        case .overlay:
            if windowID == top.windowID {
                guard let frame = top.hitFrame else { return .ignore }
                if frame.contains(location) { return .ignore }
                return top.canDismiss ? .dismiss(panelID: top.id, consumeEvent: true) : .ignore
            } else {
                // Click in another app window outside this panel's window consumes the click so at most
                // one panel closes per click.
                return top.canDismiss ? .dismiss(panelID: top.id, consumeEvent: true) : .ignore
            }
        }

    case .escape(let windowID, let hasModifiers):
        if hasModifiers { return .ignore }
        for panel in ordered {
            let matches: Bool
            switch panel.presentation {
            case .transientWindow, .overlay:
                matches = windowID == panel.windowID
            case .sheet(let parentWindowID):
                matches = windowID == panel.windowID || windowID == parentWindowID
            }
            guard matches else { continue }
            if panel.hasModalChild || !panel.dismissOnEscape || !panel.canDismiss {
                return .ignore
            }
            return .dismiss(panelID: panel.id, consumeEvent: true)
        }
        return .ignore
    }
}

/// Value-type stack of open panels that assigns monotonic sequences and evaluates dismiss events in order.
public struct PanelDismissStack: Equatable, Sendable {
    public private(set) var panels: [OpenPanel] = []
    private var nextSequence = 0

    public init() {}

    /// Registers or updates an open panel. Re-opening an existing `id` moves it to the newest sequence.
    public mutating func open(
        id: String,
        windowID: Int,
        zOrder: Int = 0,
        presentation: PanelPresentation = .overlay,
        canDismiss: Bool = true,
        dismissOnEscape: Bool = true,
        frame: PanelRect? = nil,
        clipRect: PanelRect? = nil,
        hasModalChild: Bool = false
    ) {
        nextSequence += 1
        panels.removeAll { $0.id == id }
        panels.append(OpenPanel(
            id: id,
            windowID: windowID,
            zOrder: zOrder,
            sequence: nextSequence,
            presentation: presentation,
            canDismiss: canDismiss,
            dismissOnEscape: dismissOnEscape,
            frame: frame,
            clipRect: clipRect,
            hasModalChild: hasModalChild
        ))
    }

    public mutating func close(id: String) {
        panels.removeAll { $0.id == id }
    }

    public mutating func updateFrame(id: String, frame: PanelRect?) {
        guard let i = panels.firstIndex(where: { $0.id == id }) else { return }
        panels[i].frame = frame
    }

    public mutating func setCanDismiss(id: String, _ allowed: Bool) {
        guard let i = panels.firstIndex(where: { $0.id == id }) else { return }
        panels[i].canDismiss = allowed
    }

    public mutating func setHasModalChild(id: String, _ hasModal: Bool) {
        guard let i = panels.firstIndex(where: { $0.id == id }) else { return }
        panels[i].hasModalChild = hasModal
    }

    public var topmost: OpenPanel? {
        orderedOpenPanels(panels).first
    }

    public func decide(_ input: PanelDismissInput) -> PanelDismissOutcome {
        decidePanelDismiss(panels: panels, input: input)
    }

    /// Decides whether `input` closes a panel, and removes that panel from the stack if dismissed.
    @discardableResult
    public mutating func apply(_ input: PanelDismissInput) -> PanelDismissOutcome {
        let outcome = decide(input)
        if case .dismiss(let panelID, _) = outcome {
            close(id: panelID)
        }
        return outcome
    }
}

/// Whether AppKit may close a popover it is about to close on its own (a click outside it, or its window losing key).
/// While Cherry Flow is not the active app the close came from switching to another program, so the popover stays (CF-350).
public func popoverMayClose(appIsActive: Bool) -> Bool {
    appIsActive
}
