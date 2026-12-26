import CherryCore
import SwiftUI

struct OverviewView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if model.firstRunOffersIdea {
                        FirstRunIdeaCard() // CF-602, S2
                    } else if model.firstRun18.offerContinue && !model.firstRunOpen {
                        FirstRunContinueLine() // CF-600, S3
                    }
                    if model.updateLineShows, let offer = model.updateOffer { UpdateLine(offer: offer) }
                    if let warning = model.kitInstallWarning {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Could not install the dispatcher task clone kit", tableName: "Shell", bundle: .cherry).font(.headline)
                                Text(verbatim: warning).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.yellow)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                    ForEach(model.readyDeliverables) { ReadyToTry(deliverable: $0) }
                    Hero().frame(maxHeight: .infinity)
                    HStack(alignment: .top, spacing: 14) {
                        WorkingPane().frame(maxWidth: .infinity)
                        VStack(spacing: 14) {
                            MedianPane()
                            StuckPane()
                            ReviewsPane()
                        }
                        .frame(width: max(320, space.size.width * 0.34))
                    }
                }
                .padding(.leading, 24).padding(.trailing, 30).padding(.vertical, 28)
                .frame(minHeight: space.size.height)
            }
            .scrollIndicators(.automatic)
        }
    }
}

/// CF-371: a newer release is out. Opens its GitHub page; closing hides it until a newer tag comes out.
private struct UpdateLine: View {
    let offer: UpdateOffer
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.cherryLight).accessibilityHidden(true)
            Text("Cherry Flow \(offer.tag) is available", tableName: "Update", bundle: .cherry).font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 8)
            Button { model.open(offer.url) } label: { Text("See the release", tableName: "Update", bundle: .cherry) }.buttonStyle(.glass)
            Button { model.dismissUpdateLine() } label: { Image(systemName: "xmark").fontWeight(.semibold) }
                .buttonStyle(.glass)
                .help(Text("Hide until a newer release comes out", tableName: "Update", bundle: .cherry))
                .accessibilityLabel(Text("Close this notice", tableName: "Update", bundle: .cherry))
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .surfaceCapsule()
    }
}

private struct Hero: View {
    @Environment(AppModel.self) private var model

    private var headline: String {
        let n = model.decisions.count
        if n == 0 { return String(localized: "Nothing needs you right now", table: "Shell", bundle: .cherry) }
        if n == 1 { return String(localized: "One decision is waiting for you", table: "Shell", bundle: .cherry) }
        // Number words for decisions, so pt-BR gives the feminine forms (Duas…).
        let words = ["", "", String(localized: "Two", table: "Shell", bundle: .cherry), String(localized: "Three", table: "Shell", bundle: .cherry), String(localized: "Four", table: "Shell", bundle: .cherry), String(localized: "Five", table: "Shell", bundle: .cherry), String(localized: "Six", table: "Shell", bundle: .cherry), String(localized: "Seven", table: "Shell", bundle: .cherry), String(localized: "Eight", table: "Shell", bundle: .cherry), String(localized: "Nine", table: "Shell", bundle: .cherry)]
        let count = n < words.count ? words[n] : n.formatted()
        return String(localized: "\(count) decisions are waiting for you", table: "Shell", bundle: .cherry)
    }
    private var subline: String {
        let freed = model.decisions.map(\.frees).reduce(0, +)
        if model.decisions.isEmpty { return String(localized: "The agents have what they need. New decisions will show up here.", table: "Shell", bundle: .cherry) }
        return freed > 0 ? String(localized: "Answering them frees \(freed) more tasks.", table: "Shell", bundle: .cherry) : String(localized: "The ones that unblock the most work come first.", table: "Shell", bundle: .cherry)
    }

    var body: some View {
        HStack(spacing: 30) {
            VStack(alignment: .leading, spacing: 16) {
                Text(headline).font(.system(size: 46, weight: .semibold)).tracking(-1).lineSpacing(-2).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text(subline).font(.system(size: 16)).foregroundStyle(Color.soft)
                let decide = Button { model.screen = model.decisions.isEmpty ? .board : .decisions } label: {
                    Text(model.decisions.isEmpty ? String(localized: "Open the board", table: "Shell", bundle: .cherry) : String(localized: "Start deciding", table: "Shell", bundle: .cherry)).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                }
                .buttonBorderShape(.capsule).controlSize(.large)
                // One red button per screen (UI3 C8): deciding while decisions wait, planning a feature only when nothing needs him.
                if model.decisions.isEmpty && model.canPlanFeatures {
                    decide.buttonStyle(.glass)
                } else {
                    decide.buttonStyle(.glassProminent).tint(Color.cherry)
                }
                if model.canPlanFeatures { PlanFeatureCall(prominent: model.decisions.isEmpty).padding(.top, 14) }
            }
            .frame(maxWidth: 520, alignment: .leading)
            Spacer(minLength: 0)
            Circles().padding(.trailing, 16)
        }
        .frame(minHeight: 270)
    }
}

/// The large in-content way into New feature (UI2 §1), with the latest draft beside it.
private struct PlanFeatureCall: View {
    let prominent: Bool
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                let plan = Button { model.openFeatureFlow(fromHero: true) } label: {
                    Label(String(localized: "Plan a new feature…", table: "Shell", bundle: .cherry), systemImage: "sparkles").font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                }
                .buttonBorderShape(.capsule).controlSize(.large)
                if prominent { plan.buttonStyle(.glassProminent).tint(Color.cherry) } else { plan.buttonStyle(.glass) }
                if let d = latestDraft(model.featureDrafts) {
                    Button { model.openFeatureFlow(d.id, fromHero: true) } label: {
                        Text(String(localized: "Continue \(d.deliverable.feature.isEmpty ? String(d.description.prefix(30)) : d.deliverable.feature)…", table: "Shell", bundle: .cherry)).font(.system(size: 16, weight: .medium)).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 6)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
                    .help(featureTitle(d))
                }
            }
            Text("Describe it, answer a few questions, get every card and an estimate", tableName: "Shell", bundle: .cherry).font(.system(size: 13)).foregroundStyle(.secondary)
        }
    }
}

/// The two glass circles. Inside one container they pull apart like a drop when the app opens.
private struct Circles: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var apart = Circles.played
    private static var played = false

    var body: some View {
        let need = model.decisions.count, run = model.snapshot.running(project: model.project).count
        GlassEffectContainer(spacing: 30) {
            ZStack(alignment: .topLeading) {
                circle(need, String(localized: "need you", table: "Shell", bundle: .cherry), size: 244, number: 84) { model.screen = .decisions }
                    .offset(x: apart ? 0 : 82, y: 0)
                circle(run, String(localized: "running", table: "Shell", bundle: .cherry), size: 174, number: 58) { model.screen = .board }
                    .overlay { if run > 0 { Sweep() } }
                    .offset(x: apart ? 240 : 100, y: 70)
            }
            .frame(width: 416, height: 250, alignment: .topLeading)
        }
        .onAppear {
            guard !apart else { return }
            Circles.played = true
            withAnimation(still ? nil : .spring(response: 0.9, dampingFraction: 0.7).delay(0.15)) { apart = true }
        }
    }

    private func circle(_ n: Int, _ label: String, size: CGFloat, number: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text("\(n)").font(.system(size: number, weight: .semibold)).tracking(-2).contentTransition(.numericText(value: Double(n)))
                Text(label).font(.system(size: 16, weight: .medium))
            }
            .frame(width: size, height: size)
            .contentShape(.circle)
        }
        .buttonStyle(PlainButton(radius: size / 2))
        .glassEffect(.regular.tint(Color.cherry.opacity(0.28)).interactive(), in: .circle)
        .animation(still ? nil : .cherrySpring, value: n)
        .accessibilityLabel(Text(verbatim: "\(n.formatted()) \(label)"))
    }
}

/// A light that runs around the "running" circle while agents work.
private struct Sweep: View {
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var turned = false
    var body: some View {
        if !still {
            Circle()
                .strokeBorder(AngularGradient(stops: [.init(color: .clear, location: 0.62), .init(color: .white.opacity(0.9), location: 0.94), .init(color: .clear, location: 1)], center: .center), lineWidth: 2.5)
                .rotationEffect(.degrees(turned ? 360 : 0))
                .animation(.linear(duration: 5).repeatForever(autoreverses: false), value: turned)
                .onAppear { turned = true }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct WorkingPane: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let tasks = model.snapshot.running(project: model.project)
        VStack(alignment: .leading, spacing: 2) {
            Text("Being worked on now", tableName: "Shell", bundle: .cherry).font(.system(size: 17, weight: .semibold)).padding(.horizontal, 12).padding(.bottom, 6)
            ForEach(tasks) { t in
                Button { model.openTask = t.id } label: {
                    HStack(spacing: 12) {
                        LiveDot()
                        Text(t.project).font(.system(size: 13, weight: .semibold)).lineLimit(1).frame(width: 84, alignment: .leading)
                        if let topic = t.topic { TopicTag(project: t.project, topic: topic) }
                        Text(t.title).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(t.status).font(.system(size: 13)).foregroundStyle(Color.soft).lineLimit(1)
                        Text(age(t.since, model.now)).font(.system(size: 13)).monospacedDigit().foregroundStyle(Color.soft).frame(width: 36, alignment: .trailing)
                    }
                    .padding(.horizontal, 12).frame(minHeight: 46)
                }
                .buttonStyle(SoftButton())
            }
            if tasks.isEmpty { Text("Nothing is running. Ready tasks start on their own.", tableName: "Shell", bundle: .cherry).foregroundStyle(Color.soft).padding(12) }
        }
        .padding(.horizontal, 10).padding(.top, 20).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane()
    }
}

private struct MedianPane: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Median time to complete", tableName: "Shell", bundle: .cherry).font(.system(size: 17, weight: .semibold))
                Spacer()
                Text("Last 30 days", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            if let c = model.cycle {
                Text(duration(c.median)).font(.system(size: 38, weight: .semibold)).tracking(-1).contentTransition(.numericText())
                GeometryReader { g in
                    HStack(spacing: 3) {
                        Capsule().fill(.white).frame(width: max(6, g.size.width * (c.median > 0 ? c.agents / c.median : 0)))
                        Capsule().fill(Color.live)
                    }
                }
                .frame(height: 12)
                .accessibilityHidden(true)
                HStack {
                    Text("Agents \(duration(c.agents))", tableName: "Shell", bundle: .cherry)
                    Spacer()
                    Text("Waiting for you \(duration(c.you))", tableName: "Shell", bundle: .cherry).foregroundStyle(Color.cherryLight)
                }
                .font(.system(size: 13))
                Text("From \(c.tasks) finished tasks", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
            } else {
                Text("No finished tasks in the last 30 days", tableName: "Shell", bundle: .cherry).foregroundStyle(Color.soft)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane()
        .animation(still ? nil : .cherrySpring, value: model.project)
    }
}

/// Step 7: how many reviews a finished task needed, by repo. A high number is a reviewer that keeps finding new things.
private struct ReviewsPane: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let rows = Array(model.reviewLoad.prefix(5))
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Reviews per task", tableName: "Shell", bundle: .cherry).font(.system(size: 17, weight: .semibold))
                    Spacer()
                    Text("Last 14 days", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
                }
                ForEach(rows, id: \.repo) { r in
                    HStack {
                        Text(r.repo).lineLimit(1)
                        Spacer()
                        Text(r.reviews.formatted(.number.precision(.fractionLength(1)))).monospacedDigit().foregroundStyle(r.reviews >= 3 ? Color.amber : Color.white)
                    }
                    .font(.system(size: 13))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text("\(r.repo): \(r.reviews.formatted(.number.precision(.fractionLength(1)))) reviews per task, from \(r.tasks) tasks", tableName: "Shell", bundle: .cherry))
                }
                Text("Above 3 usually means the reviewer keeps finding new things.", tableName: "Shell", bundle: .cherry).font(.system(size: 12)).foregroundStyle(Color.soft)
            }
            .padding(.horizontal, 22).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pane()
        }
    }
}

private struct StuckPane: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let tasks = model.snapshot.stuck(project: model.project)
        VStack(alignment: .leading, spacing: 2) {
            Text(tasks.isEmpty ? String(localized: "No tasks are stuck", table: "Shell", bundle: .cherry) : String(localized: "\(tasks.count) tasks are stuck", table: "Shell", bundle: .cherry))
                .font(.system(size: 17, weight: .semibold)).foregroundStyle(tasks.isEmpty ? Color.white : Color.amber).padding(.horizontal, 10).padding(.bottom, 4)
            ForEach(tasks.prefix(4)) { t in
                Button { model.openTask = t.id } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title).lineLimit(1)
                        Text(t.stuck ?? "").font(.system(size: 13)).foregroundStyle(Color.soft)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SoftButton())
            }
            if tasks.count > 4 { Button(String(localized: "See all on the board", table: "Shell", bundle: .cherry)) { model.screen = .board }.buttonStyle(PlainButton()).underline().foregroundStyle(Color.soft).padding(.horizontal, 10) }
        }
        .padding(.horizontal, 12).padding(.top, 20).padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane()
    }
}
