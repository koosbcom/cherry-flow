import CherryCore
import SwiftUI

/// CF-307: one project's credentials. Names only; a value is typed into a secure field, goes to the Keychain through
/// `cherry-flow credentials` and is never shown again. The rules are in CherryCore's CredentialsScreen.
struct CredentialsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The name whose value is being replaced, if any.
    @State private var replacing: String?
    /// The name waiting for the delete confirmation.
    @State private var deleting: String?
    @FocusState private var focus: Field?

    private enum Field { case name, value, replace }

    private var screen: CredentialsScreen? { model.credentials16.screen }
    private var busy: Bool { model.credentials16.busy }
    private var project: String { screen?.project ?? "" }
    private var rows: [String] { screen?.rows ?? [] }

    private var draftName: Binding<String> {
        Binding(get: { model.credentials16.screen?.draftName ?? "" }, set: { model.credentials16.screen?.draftName = $0 })
    }
    private var draftValue: Binding<String> {
        Binding(get: { model.credentials16.screen?.draftValue ?? "" }, set: { model.credentials16.screen?.draftValue = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Credentials for \(project)", tableName: "Credentials", bundle: .cherry)
                .font(.system(size: 20, weight: .semibold)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Text("Values go to the Keychain and are never shown again. Cards get only the names they ask for, while they are in Building.", tableName: "Credentials", bundle: .cherry)
                .font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)

            list

            if replacing == nil { addForm }

            if let problem = screen?.problem {
                Label(problem, systemImage: screen?.keychainFailed == true ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }

            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(String(localized: "Close", table: "Common", bundle: .cherry)) { close() }.keyboardShortcut(.cancelAction)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 480)
        .confirmationDialog(
            Text("Delete \(deleting ?? "")?", tableName: "Credentials", bundle: .cherry),
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button(String(localized: "Delete", table: "Credentials", bundle: .cherry), role: .destructive) {
                if let name = deleting { Task { await model.deleteCredential(name) } }
                deleting = nil
            }
            Button(String(localized: "Cancel", table: "Common", bundle: .cherry), role: .cancel) { deleting = nil }
        } message: {
            Text("Cards that ask for this name stop getting it.", tableName: "Credentials", bundle: .cherry)
        }
        .onAppear { focus = .name }
        // A name that left the list (deleted elsewhere, found gone on Replace) ends its replacement; the problem stays shown.
        .onChange(of: rows) { _, now in if let name = replacing, !now.contains(name) { replacing = nil } }
    }

    @ViewBuilder private var list: some View {
        if rows.isEmpty {
            if screen?.keychainFailed != true, !busy {
                Text("No credentials saved for this project yet. Add a name, such as API_TOKEN, and its value below. A card asks for it on its Needs access line.", tableName: "Credentials", bundle: .cherry)
                    .font(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            // Scrolls inside the sheet, so a long list keeps the form and Close in reach.
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows, id: \.self) { name in row(name) }
                }
                .padding(.trailing, 8)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: rows.count <= 6)
        }
    }

    @ViewBuilder private func row(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: name).font(.system(size: 14, design: .monospaced)).textSelection(.enabled)
                Spacer()
                if replacing != name {
                    Button(String(localized: "Replace value…", table: "Credentials", bundle: .cherry)) {
                        model.credentials16.screen?.draftValue = ""
                        replacing = name
                        focus = .replace
                    }
                    .disabled(busy || replacing != nil)
                    Button(String(localized: "Delete…", table: "Credentials", bundle: .cherry), role: .destructive) { deleting = name }
                        .disabled(busy || replacing != nil)
                }
            }
            if replacing == name {
                HStack {
                    SecureField(String(localized: "New value", table: "Credentials", bundle: .cherry), text: draftValue)
                        .textFieldStyle(.roundedBorder).focused($focus, equals: .replace).disabled(busy)
                        .onSubmit { replace(name) }
                    Button(String(localized: "Cancel", table: "Common", bundle: .cherry)) {
                        model.credentials16.screen?.draftValue = ""
                        replacing = nil
                    }
                    .disabled(busy)
                    Button(String(localized: "Save", table: "Common", bundle: .cherry)) { replace(name) }
                        .keyboardShortcut(.defaultAction).disabled(busy || draftValue.wrappedValue.isEmpty)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add a credential", tableName: "Credentials", bundle: .cherry).font(.headline)
            TextField(String(localized: "Name, such as API_TOKEN", table: "Credentials", bundle: .cherry), text: draftName)
                .textFieldStyle(.roundedBorder).font(.system(size: 14, design: .monospaced)).focused($focus, equals: .name)
                .autocorrectionDisabled().disabled(busy).onSubmit { focus = .value }
            SecureField(String(localized: "Value", table: "Credentials", bundle: .cherry), text: draftValue)
                .textFieldStyle(.roundedBorder).focused($focus, equals: .value).disabled(busy)
                .onSubmit { if canAdd { add() } }
            HStack {
                Spacer()
                Button(String(localized: "Save", table: "Common", bundle: .cherry)) { add() }
                    .keyboardShortcut(.defaultAction).disabled(!canAdd)
            }
        }
    }

    private var canAdd: Bool { !busy && !draftName.wrappedValue.isEmpty && !draftValue.wrappedValue.isEmpty }

    private func add() {
        Task { await model.saveNewCredential(); focus = .name }
    }

    private func replace(_ name: String) {
        guard !busy, !draftValue.wrappedValue.isEmpty else { return }
        Task {
            await model.replaceCredential(name)
            if model.credentials16.screen?.keychainFailed != true, model.credentials16.screen?.problem == nil { replacing = nil }
        }
    }

    private func close() {
        model.closeCredentials()
        dismiss()
    }
}
