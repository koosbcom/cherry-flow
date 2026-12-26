import CherryCore
import SwiftUI

/// A button the popover of a `FullTextTile` shows under the full text.
struct TileAction {
    let title: String
    let run: () -> Void
}

/// A block that shows a short label on one line and opens the full text in a popover on a click, or on Space when focused.
/// When the full text says no more than the label, it is not a button and opens nothing. Text comes from `tileText`.
struct FullTextTile: View {
    let label: String
    let full: String
    var max: Int = userFlowLabelMax
    var accent: Color?
    var symbol: String?
    /// Read out before the full text, for what only the color and symbol show (a scenario's test state).
    var spoken: String?
    /// A button under the full text in the popover; the popover closes before it runs.
    var action: TileAction?
    /// Opens the popover even when the full text says no more than the label (a scenario card always opens).
    var alwaysOpens = false

    @State private var showsFull = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let text = tileText(label: label, full: full, max: max)
        if text.opensFull || alwaysOpens {
            Button { showsFull = true } label: { face(text) }
                .buttonStyle(.plain)
                .help(text.full)
                .accessibilityLabel(Text(verbatim: text.shown))
                .accessibilityValue(Text(verbatim: [spoken, text.full].compactMap { $0 }.joined(separator: ", ")))
                .accessibilityHint(Text("Opens the full text", tableName: "UserFlow", bundle: .cherry))
                .onHover { hovering = $0 }
                .animation(Motion.a(Motion.snap, still), value: hovering)
                .popover(isPresented: $showsFull, arrowEdge: .bottom) {
                    FullTextPopover(full: text.full, action: action.map { action in
                        TileAction(title: action.title) { showsFull = false; action.run() }
                    })
                }
        } else {
            face(text)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: [text.full, spoken].compactMap { $0 }.joined(separator: ", ")))
        }
    }

    private func face(_ text: TileText) -> some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(accent ?? .secondary)
                    .accessibilityHidden(true)
            }
            Text(verbatim: text.shown).lineLimit(1)
            if text.opensFull || alwaysOpens {
                Spacer(minLength: 0)
                Image(systemName: "ellipsis.circle").foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(Color.panelRaised.opacity(hovering ? 1 : 0.8), in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder((accent ?? .white).opacity(accent == nil ? 0.12 : 0.6), lineWidth: 1)
        }
        .contentShape(.rect(cornerRadius: 10))
    }
}
