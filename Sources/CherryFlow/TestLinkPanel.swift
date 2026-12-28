import AppKit
import CherryCore
import SwiftUI

// CF-632: the optional test link on the dev stage. What to show comes from `testLinkScreen` in CherryCore; the calls are in
// AppModel+TestLink.swift. Notes over a target are information, in the normal soft colour; only a failure is amber.

struct TestLinkPanel: View {
    let deliverable: Deliverable
    @Environment(AppModel.self) private var model
    @State private var sheet: TestLinkSheet?
    @State private var confirmDelete = false

    var body: some View {
        let now = Date()
        if let screen = model.testLinkScreen(for: deliverable, now: now) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Test link", tableName: "TestLink", bundle: .cherry).font(.system(size: 13, weight: .semibold))
                status(screen, now: now)
                details(screen)
                buttons(screen)
                previous(screen)
                hint(screen)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 12))
            .padding(.top, 8)
            .task(id: deliverable.id) {
                // While the panel is open: statuses of links that build, are being deleted or expired, and costs at most hourly.
                // The first tick reads the current link too, so one that expired or was deleted while closed shows so.
                var opening = true
                while !Task.isCancelled {
                    model.tickTestLink(deliverable.id, opening: opening)
                    opening = false
                    try? await Task.sleep(for: .seconds(testLinkPollSeconds))
                }
            }
            .sheet(item: $sheet) { kind in
                DeployTestLinkSheet(saved: model.savedTestLinkEmails(deliverable.project), redeploy: kind == .redeploy) { mode, emails, expiry in
                    if kind == .redeploy {
                        model.redeployTestLink(deliverable.id, emails: emails)
                    } else {
                        model.deployTestLink(deliverable.id, mode: mode, emails: emails, expiry: expiry)
                    }
                }
            }
            .confirmationDialog(Text("Delete the test link?", tableName: "TestLink", bundle: .cherry), isPresented: $confirmDelete) {
                Button(role: .destructive) { model.deleteTestLink(deliverable.id) } label: { Text("Delete", tableName: "TestLink", bundle: .cherry) }
            } message: {
                Text("The sandbox and its link are removed.", tableName: "TestLink", bundle: .cherry)
            }
        }
    }

    @ViewBuilder private func status(_ s: TestLinkScreen, now: Date) -> some View {
        switch s.status {
        case .none:
            EmptyView()
        case .building(let elapsed):
            let start = now.addingTimeInterval(-elapsed)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let since = context.date.timeIntervalSince(start)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Building…", tableName: "TestLink", bundle: .cherry)
                    Text(verbatim: Duration.seconds(max(0, since)).formatted(.time(pattern: .minuteSecond))).monospacedDigit().foregroundStyle(Color.soft)
                }
                .font(.system(size: 13))
            }
        case .ready:
            if s.stale {
                Text("The pinned commits changed since this deploy. Redeploy to test them.", tableName: "TestLink", bundle: .cherry)
                    .font(.system(size: 12)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        case .failed(let reason):
            failure(reason.map { Text("The test link failed: \($0)", tableName: "TestLink", bundle: .cherry) }
                ?? Text("The test link failed.", tableName: "TestLink", bundle: .cherry))
        case .deleting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Deleting…", tableName: "TestLink", bundle: .cherry)
            }
            .font(.system(size: 13))
        case .deleted:
            Text("Deleted", tableName: "TestLink", bundle: .cherry).font(.system(size: 13)).foregroundStyle(Color.soft)
        case .deleteFailed(let reason):
            failure(reason.map { Text("The test link could not be deleted: \($0)", tableName: "TestLink", bundle: .cherry) }
                ?? Text("The test link could not be deleted.", tableName: "TestLink", bundle: .cherry))
        }
    }

    private func failure(_ text: Text) -> some View {
        Label { text.fixedSize(horizontal: false, vertical: true).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .font(.system(size: 12)).foregroundStyle(Color.amber)
    }

    @ViewBuilder private func details(_ s: TestLinkScreen) -> some View {
        if s.status == .ready, let url = s.url {
            Text(verbatim: url).font(.system(size: 13)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            if let expires = s.expiresAt {
                Text("Expires \(expires.formatted(date: .abbreviated, time: .shortened))", tableName: "TestLink", bundle: .cherry)
                    .font(.system(size: 12)).foregroundStyle(Color.soft)
            }
        }
        if s.status != .none {
            HStack(spacing: 12) {
                if let ready = s.timeToReady {
                    Text("Ready in \(Int(ready / 60)) min", tableName: "TestLink", bundle: .cherry)
                }
                cost(s.cost)
            }
            .font(.system(size: 12)).foregroundStyle(Color.soft)
            ForEach(Array(s.notes.enumerated()), id: \.offset) { _, note in
                noteText(note).font(.system(size: 12)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func cost(_ cost: TestLinkCost?) -> some View {
        switch cost {
        case .none: EmptyView()
        case .pending: Text("Cost: pending", tableName: "TestLink", bundle: .cherry)
        case .estimated(let usd): Text("Cost: US$ \(String(format: "%.2f", usd)) (estimated)", tableName: "TestLink", bundle: .cherry)
        case .final(let usd): Text("Cost: US$ \(String(format: "%.2f", usd))", tableName: "TestLink", bundle: .cherry)
        }
    }

    private func noteText(_ note: TestLinkTargets.Note) -> Text {
        switch note {
        case let .slowToReady(minutes, target):
            Text("Took \(minutes) min to be ready (target \(target) min).", tableName: "TestLink", bundle: .cherry)
        case let .overCost(usd, target):
            Text("Cost US$ \(String(format: "%.2f", usd)) (target US$ \(String(format: "%.2f", target))).", tableName: "TestLink", bundle: .cherry)
        }
    }

    @ViewBuilder private func buttons(_ s: TestLinkScreen) -> some View {
        if !s.actions.isEmpty {
            HStack(spacing: 8) {
                ForEach(s.actions, id: \.self) { action in button(action, s) }
            }
            .controlSize(.small)
            .disabled(!model.canEditDeliverables)
        }
    }

    @ViewBuilder private func button(_ action: TestLinkAction, _ s: TestLinkScreen) -> some View {
        switch action {
        case .deploy:
            Button { sheet = .deploy } label: { Text("Deploy test link", tableName: "TestLink", bundle: .cherry) }
        case .copy:
            Button { if let url = s.url { model.copy(url) } } label: { Text("Copy", tableName: "TestLink", bundle: .cherry) }
        case .open:
            Button { if let url = s.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) } } label: { Text("Open", tableName: "TestLink", bundle: .cherry) }
        case .extend:
            Menu {
                ForEach(TestLinkExpiry.allCases, id: \.self) { by in
                    Button { model.extendTestLink(deliverable.id, by: by) } label: { expiryText(by) }
                }
            } label: { Text("Extend", tableName: "TestLink", bundle: .cherry) }
            .fixedSize()
        case .delete:
            Button { confirmDelete = true } label: { Text("Delete", tableName: "TestLink", bundle: .cherry) }
        case .redeploy:
            Button { redeploy(s) } label: { Text("Redeploy", tableName: "TestLink", bundle: .cherry) }
        case .retry:
            Button { retry(s) } label: { Text("Try again", tableName: "TestLink", bundle: .cherry) }
        }
    }

    /// Try again: a failed delete deletes again, a failed link redeploys, and a deploy that never made a link opens the sheet.
    private func retry(_ s: TestLinkScreen) {
        switch model.devStage(deliverable)?.testLink?.state {
        case .deleteFailed: model.deleteTestLink(deliverable.id)
        case .failed: redeploy(s)
        default: sheet = .deploy
        }
    }

    /// A link with an e-mail list asks for the list again first, so only addresses he sees get the new link.
    private func redeploy(_ s: TestLinkScreen) {
        if s.redeployAsksEmails { sheet = .redeploy } else { model.redeployTestLink(deliverable.id) }
    }

    /// Earlier links still being torn down: deleting, or the reason the delete failed and Try again.
    @ViewBuilder private func previous(_ s: TestLinkScreen) -> some View {
        ForEach(s.previous, id: \.id) { p in
            if p.deleting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Deleting the previous test link…", tableName: "TestLink", bundle: .cherry)
                }
                .font(.system(size: 12)).foregroundStyle(Color.soft)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    failure(p.failure.map { Text("The previous test link could not be deleted: \($0)", tableName: "TestLink", bundle: .cherry) }
                        ?? Text("The previous test link could not be deleted.", tableName: "TestLink", bundle: .cherry))
                    Button { model.deleteTestLink(deliverable.id, linkID: p.id) } label: { Text("Try again", tableName: "TestLink", bundle: .cherry) }
                        .controlSize(.small)
                        .disabled(!model.canEditDeliverables || !model.hasTestLinkEnvironment)
                }
            }
        }
    }

    @ViewBuilder private func hint(_ s: TestLinkScreen) -> some View {
        switch s.hint {
        case .runEnvSetup?:
            Text("Run cherry-flow env setup to deploy test links.", tableName: "TestLink", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
        case .noPins?:
            Text("A test link deploys the pinned commits. None are pinned on the dev card yet.", tableName: "TestLink", bundle: .cherry)
                .font(.system(size: 12)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
        case nil:
            EmptyView()
        }
    }
}

func expiryText(_ expiry: TestLinkExpiry) -> Text {
    switch expiry {
    case .h1: Text("1 h", tableName: "TestLink", bundle: .cherry)
    case .h24: Text("24 h", tableName: "TestLink", bundle: .cherry)
    case .h48: Text("48 h", tableName: "TestLink", bundle: .cherry)
    case .d7: Text("7 d", tableName: "TestLink", bundle: .cherry)
    }
}

enum TestLinkSheet: String, Identifiable {
    case deploy, redeploy
    var id: String { rawValue }
}

/// Who may open the link and for how long. The e-mail list starts with the one saved for this project. For a redeploy of
/// an e-mail-list link only the list shows: he confirms who gets the new link.
private struct DeployTestLinkSheet: View {
    let saved: [String]
    let redeploy: Bool
    let deploy: (TestLinkMode, [String], TestLinkExpiry) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mode: TestLinkMode = .link
    @State private var emails = ""
    @State private var expiry: TestLinkExpiry = .default

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            (redeploy ? Text("Redeploy test link", tableName: "TestLink", bundle: .cherry) : Text("Deploy test link", tableName: "TestLink", bundle: .cherry))
                .font(.system(size: 15, weight: .semibold))
            if redeploy {
                Text("Check the e-mail list: these addresses get the new link.", tableName: "TestLink", bundle: .cherry)
                    .font(.system(size: 12)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            } else {
                Picker(selection: $mode) {
                    Text("Link", tableName: "TestLink", bundle: .cherry).tag(TestLinkMode.link)
                    Text("E-mail list", tableName: "TestLink", bundle: .cherry).tag(TestLinkMode.emails)
                } label: { Text("Access", tableName: "TestLink", bundle: .cherry) }
                .pickerStyle(.segmented)
            }
            if mode == .emails {
                Text("E-mails, one per line. Only they can sign in; the list stays on this Mac.", tableName: "TestLink", bundle: .cherry)
                    .font(.system(size: 12)).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $emails).font(.system(size: 13)).frame(minHeight: 90)
            }
            if !redeploy {
                Picker(selection: $expiry) {
                    ForEach(TestLinkExpiry.allCases, id: \.self) { expiryText($0).tag($0) }
                } label: { Text("Expires after", tableName: "TestLink", bundle: .cherry) }
                .pickerStyle(.segmented)
            }
            HStack {
                Spacer()
                Button { dismiss() } label: { Text("Cancel", tableName: "TestLink", bundle: .cherry) }.keyboardShortcut(.cancelAction)
                Button {
                    deploy(mode, normalizedTestLinkEmails(emails), expiry)
                    dismiss()
                } label: { redeploy ? Text("Redeploy", tableName: "TestLink", bundle: .cherry) : Text("Deploy", tableName: "TestLink", bundle: .cherry) }
                .keyboardShortcut(.defaultAction)
                .disabled(mode == .emails && normalizedTestLinkEmails(emails).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            emails = saved.joined(separator: "\n")
            if !saved.isEmpty || redeploy { mode = .emails }
        }
    }
}
