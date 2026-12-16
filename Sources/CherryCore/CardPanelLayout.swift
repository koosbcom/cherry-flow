import Foundation

/// CF-313: where the card panel sits and how the content around it lays out, so a long feature name
/// or a narrow window never cuts a label or hides part of a screen behind the panel.
/// Widths are in points, the same numbers the SwiftUI views use.
public enum CardPanelLayout {
    /// The panel's fixed width and its inner padding.
    public static let width: Double = 410
    public static let padding: Double = 24
    /// The gap the window keeps around the panel.
    public static let inset: Double = 10
    /// The width the panel's rows get: the move buttons wrap inside it.
    public static var innerWidth: Double { width - 2 * padding }
    /// The strip the panel takes from the content when it stands beside it.
    public static var reserved: Double { width + 2 * inset }

    /// The main window's smallest size and the sidebar beside the content.
    public static let minWindowWidth: Double = 1120
    public static let sidebarWidth: Double = 216
    /// What a screen gets at the smallest window: the least any screen was laid out for.
    public static var screenMinWidth: Double { minWindowWidth - sidebarWidth }

    /// The board: six columns of at least 150, 8 apart, inside 10 + 16 of padding.
    public static let boardColumns = 6
    public static let columnMinWidth: Double = 150
    public static let columnSpacing: Double = 8
    public static let boardPadding: Double = 26
    public static var boardMinWidth: Double { Double(boardColumns) * columnMinWidth + Double(boardColumns - 1) * columnSpacing + boardPadding }

    /// Below this content width the open panel stands beside the content instead of over it.
    /// Wide windows (the default 1440 gives 1224) keep the panel floating over the right of the screen, as before.
    public static let docksBelow: Double = 1064

    public static func docks(contentWidth: Double, panelOpen: Bool) -> Bool { panelOpen && contentWidth < docksBelow }

    /// The width left to the screen: all of it, or what the docked panel leaves.
    public static func room(contentWidth: Double, panelOpen: Bool) -> Double {
        docks(contentWidth: contentWidth, panelOpen: panelOpen) ? max(0, contentWidth - reserved) : contentWidth
    }

    /// The width a screen is laid out at. When the room is smaller than the screen needs, the screen keeps
    /// its own width and scrolls sideways, so nothing is clipped. When it fits, this is the room: no change.
    public static func layoutWidth(room: Double, board: Bool) -> Double { max(room, board ? boardMinWidth : screenMinWidth) }

    /// The full name to show on keyboard focus, only when the chip cut it with an ellipsis.
    public static func focusTip(for name: String, shownWidth: Double, fullWidth: Double) -> String? {
        fullWidth > shownWidth + 0.5 && shownWidth > 0 ? name : nil
    }
}

/// Rows for a wrapping layout: items keep their own width and go to the next row when the row is full.
/// An item is cut only if it is wider than the whole row on its own.
public enum FlowRows {
    public static func arrange(_ widths: [Double], in width: Double, spacing: Double) -> [[Int]] {
        var rows: [[Int]] = [], row: [Int] = [], used = 0.0
        for (i, w) in widths.enumerated() {
            let w = min(w, width)
            if !row.isEmpty, used + spacing + w > width { rows.append(row); row = []; used = 0 }
            used += (row.isEmpty ? 0 : spacing) + w
            row.append(i)
        }
        if !row.isEmpty { rows.append(row) }
        return rows
    }
}
