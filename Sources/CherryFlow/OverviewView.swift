import CherryCore
import SwiftUI

struct OverviewView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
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

private struct Hero: View {
    @Environment(AppModel.self) private var model

    private var headline: String {
        let n = model.decisions.count
        if n == 0 { return "Nothing needs you right now" }
        let words = ["", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"]
        return n == 1 ? "One decision is waiting for you" : "\(n < words.count ? words[n] : "\(n)") decisions are waiting for you"
    }
    private var subline: String {
        let freed = model.decisions.map(\.frees).reduce(0, +)
        if model.decisions.isEmpty { return "The agents have what they need. New decisions will show up here." }
        return freed > 0 ? "Answering them frees \(freed) more \(freed == 1 ? "task" : "tasks")." : "The ones that unblock the most work come first."
    }

    var body: some View {
        HStack(spacing: 30) {
            VStack(alignment: .leading, spacing: 16) {
                Text(headline).font(.system(size: 46, weight: .semibold)).tracking(-1).lineSpacing(-2).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text(subline).font(.system(size: 16)).foregroundStyle(Color.soft)
                let decide = Button { model.screen = model.decisions.isEmpty ? .board : .decisions } label: {
                    Text(model.decisions.isEmpty ? "Open the board" : "Start deciding").font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 6)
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
                    Label("Plan a new feature…", systemImage: "sparkles").font(.system(size: 16, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                }
                .buttonBorderShape(.capsule).controlSize(.large)
                if prominent { plan.buttonStyle(.glassProminent).tint(Color.cherry) } else { plan.buttonStyle(.glass) }
                if let d = latestDraft(model.featureDrafts) {
                    Button { model.openFeatureFlow(d.id, fromHero: true) } label: {
                        Text("Continue \(d.deliverable.feature.isEmpty ? String(d.description.prefix(30)) : d.deliverable.feature)…").font(.system(size: 16, weight: .medium)).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 6)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
                    .help(featureTitle(d))
                }
            }
            Text("Describe it, answer a few questions, get every card and an estimate").font(.system(size: 13)).foregroundStyle(.secondary)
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
                circle(need, "need you", size: 244, number: 84) { model.screen = .decisions }
                    .offset(x: apart ? 0 : 82, y: 0)
                circle(run, "running", size: 174, number: 58) { model.screen = .board }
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
        .accessibilityLabel("\(n) \(label)")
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
            Text("Being worked on now").font(.system(size: 17, weight: .semibold)).padding(.horizontal, 12).padding(.bottom, 6)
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
            if tasks.isEmpty { Text("Nothing is running. Ready tasks start on their own.").foregroundStyle(Color.soft).padding(12) }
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
                Text("Median time to complete").font(.system(size: 17, weight: .semibold))
                Spacer()
                Text("Last 30 days").font(.system(size: 12)).foregroundStyle(Color.soft)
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
                    Text("Agents \(duration(c.agents))")
                    Spacer()
                    Text("Waiting for you \(duration(c.you))").foregroundStyle(Color.cherryLight)
                }
                .font(.system(size: 13))
                Text(c.tasks == 1 ? "From 1 finished task" : "From \(c.tasks) finished tasks").font(.system(size: 12)).foregroundStyle(Color.soft)
            } else {
                Text("No finished tasks in the last 30 days").foregroundStyle(Color.soft)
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
                    Text("Reviews per task").font(.system(size: 17, weight: .semibold))
                    Spacer()
                    Text("Last 14 days").font(.system(size: 12)).foregroundStyle(Color.soft)
                }
                ForEach(rows, id: \.repo) { r in
                    HStack {
                        Text(r.repo).lineLimit(1)
                        Spacer()
                        Text(r.reviews.formatted(.number.precision(.fractionLength(1)))).monospacedDigit().foregroundStyle(r.reviews >= 3 ? Color.amber : Color.white)
                    }
                    .font(.system(size: 13))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(r.repo): \(r.reviews.formatted(.number.precision(.fractionLength(1)))) reviews per task, from \(r.tasks) tasks")
                }
                Text("Above 3 usually means the reviewer keeps finding new things.").font(.system(size: 12)).foregroundStyle(Color.soft)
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
            Text(tasks.isEmpty ? "No tasks are stuck" : tasks.count == 1 ? "1 task is stuck" : "\(tasks.count) tasks are stuck")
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
            if tasks.count > 4 { Button("See all on the board") { model.screen = .board }.buttonStyle(PlainButton()).underline().foregroundStyle(Color.soft).padding(.horizontal, 10) }
        }
        .padding(.horizontal, 12).padding(.top, 20).padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pane()
    }
}
