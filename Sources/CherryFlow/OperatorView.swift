import CherryCore
import SwiftUI

/// CF-644: the Operator's runs of the last 90 days, the 14-day share on top, and 'Change this' on each run. The rules
/// are in CherryCore's OperatorScreen.swift; this view only draws them.
struct OperatorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let screen = model.operatorModel
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: screen.header).font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("Runs in the last 90 days", tableName: "Operator", bundle: .cherry).foregroundStyle(Color.soft)
                if let problem = model.operatorRunsProblem {
                    Text(verbatim: problem).font(.system(size: 12)).foregroundStyle(Color.amber)
                }
            }
            if screen.rows.isEmpty {
                Text("No Operator runs in the last 90 days.", tableName: "Operator", bundle: .cherry)
                    .foregroundStyle(Color.soft).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(screen.rows) { OperatorRunRow(row: $0) }
                    }
                }
            }
        }
        .padding(.leading, 20).padding(.trailing, 30).padding(.vertical, 26)
    }
}

private struct OperatorRunRow: View {
    @Environment(AppModel.self) private var model
    let row: OperatorScreenRow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: row.card).fontWeight(.semibold)
                Text(verbatim: row.project).font(.system(size: 12)).foregroundStyle(Color.soft)
                Spacer()
                Text(row.at, format: .dateTime.day().month().hour().minute()).font(.system(size: 12)).foregroundStyle(Color.soft)
                Text(verbatim: row.result).font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(row.outcome == .answered ? Color.cherry.opacity(0.35) : Color.soft.opacity(0.2), in: .capsule)
            }
            field(Text("Question", tableName: "Operator", bundle: .cherry), row.question)
            if let reason = row.reason { field(Text("Reason", tableName: "Operator", bundle: .cherry), reason) }
            if let title = row.replyTitle, let reply = row.reply { field(Text(verbatim: title), reply) }
            if !row.options.isEmpty { list(Text("Options", tableName: "Operator", bundle: .cherry), row.options) }
            if !row.evidence.isEmpty { list(Text("Evidence", tableName: "Operator", bundle: .cherry), row.evidence) }
            changeThis
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane(14)
    }

    private func field(_ label: Text, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            label.font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
            Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func list(_ label: Text, _ values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            label.font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                Text(verbatim: "• " + value).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var changeThis: some View {
        @Bindable var model = model
        let draft = Binding(get: { model.operatorDrafts[row.id] ?? "" }, set: { model.operatorDrafts[row.id] = $0 })
        let sending = model.operatorSending.contains(row.id)
        VStack(alignment: .leading, spacing: 4) {
            Text("Change this", tableName: "Operator", bundle: .cherry).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.soft)
            switch row.changeThis {
            case .available:
                let text = draft.wrappedValue
                let problem = text.isEmpty ? nil : operatorChangeProblem(text)
                HStack {
                    TextField(text: draft, axis: .vertical) { Text("Tell the builder what to change", tableName: "Operator", bundle: .cherry) }
                        .textFieldStyle(.roundedBorder).lineLimit(1...4).disabled(sending)
                    Button { model.changeThis(row) } label: {
                        if sending { Text("Sending…", tableName: "Operator", bundle: .cherry) } else { Text("Send to the builder", tableName: "Operator", bundle: .cherry) }
                    }
                    .buttonStyle(.glass).disabled(sending || operatorChangeProblem(text) != nil)
                }
                if let problem { Text(verbatim: problem).font(.system(size: 12)).foregroundStyle(Color.amber) }
            case .unavailable(let why):
                HStack {
                    TextField(text: .constant("")) { Text("Tell the builder what to change", tableName: "Operator", bundle: .cherry) }
                        .textFieldStyle(.roundedBorder).disabled(true)
                    Button {} label: { Text("Send to the builder", tableName: "Operator", bundle: .cherry) }.buttonStyle(.glass).disabled(true)
                }
                Text(verbatim: why).font(.system(size: 12)).foregroundStyle(Color.soft)
            }
        }
    }
}
