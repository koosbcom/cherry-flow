import AppKit
import CherryCore
import SwiftUI

struct MenuPanel: View {
    @Environment(AppModel.self) private var model
    /// Hides the panel; `MenuBarItem` owns it.
    var close: () -> Void = {}

    var body: some View {
        let all = model.menuDecisions, stuck = model.snapshot.stuck().count
        let headline = !model.loaded ? String(localized: "The board has not been read", table: "Shell", bundle: .cherry) : all.isEmpty ? String(localized: "Nothing needs you", table: "Shell", bundle: .cherry) : String(localized: "\(all.count) decisions need you", table: "Shell", bundle: .cherry)
        VStack(alignment: .leading, spacing: 16) {
            Text(headline).font(.system(size: 22, weight: .semibold))
            if let d = all.first { next(d) }
            AnswersOnTheirWay()
            ForEach(model.problems, id: \.self) { Text($0).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            if model.loaded { VStack(spacing: 10) {
                row(String(localized: "Running", table: "Shell", bundle: .cherry), model.snapshot.running().count.formatted())
                row(String(localized: "Stuck", table: "Shell", bundle: .cherry), stuck.formatted()).foregroundStyle(stuck > 0 ? Color.amber : Color.white)
                row(String(localized: "Median time to complete", table: "Shell", bundle: .cherry), model.cycles[""].map { duration($0.median) } ?? String(localized: "None yet", table: "Common", bundle: .cherry))
            } }
            HStack {
                Button { show() } label: { Text("Open Cherry Flow", tableName: "Shell", bundle: .cherry).frame(maxWidth: .infinity).padding(.vertical, 3) }.buttonStyle(.glass)
                Button(String(localized: "Quit", table: "Shell", bundle: .cherry)) { NSApp.terminate(nil) }.buttonStyle(.glass)
            }
            .controlSize(.large)
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(width: 380)
        .dismissOnOutsideClick(
            id: "menu-panel",
            kind: .transientWindow,
            zOrder: PanelLayer.menuBar
        ) {
            close()
        }
    }

    private func next(_ d: Decision) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(d.card?.project ?? "").font(.system(size: 13, weight: .semibold))
                if let c = d.card, let topic = c.topic { TopicTag(project: c.project, topic: topic, focusTip: true) }
            }
            Text(d.question).font(.system(size: 16, weight: .semibold)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            if let r = d.recommended, d.offers(r) {
                Button { model.choose(r, for: d) } label: {
                    VStack(alignment: .leading, spacing: 1) { Text("Recommended", tableName: "Shell", bundle: .cherry).font(.system(size: 12)); Text(r.label).font(.system(size: 15, weight: .semibold)).lineLimit(2).multilineTextAlignment(.leading) }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 10)
                }
                .buttonStyle(CherryButton(radius: 15))
            }
            Button { model.pickedGroup = nil; model.pickedDecision = d.card?.id; model.project = nil; model.screen = .decisions; show() } label: { Text("See all options", tableName: "Shell", bundle: .cherry).padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 38, alignment: .leading) }
                .buttonStyle(SoftButton(radius: 15, base: 0.1))
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 20))
    }

    private func row(_ name: String, _ value: String) -> some View { HStack { Text(name); Spacer(); Text(value).fontWeight(.semibold).monospacedDigit() } }

    private func show() { close(); model.showWindow() }
}
