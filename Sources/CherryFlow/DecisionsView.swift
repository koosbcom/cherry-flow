import CherryCore
import SwiftUI

struct DecisionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var forward = true

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("Decisions").font(.system(size: 28, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Those that unblock the most work come first").font(.system(size: 13)).foregroundStyle(Color.soft)
            }
            if let current = model.currentDecision {
                HStack(alignment: .top, spacing: 22) {
                    queue(current)
                    ZStack(alignment: .top) {
                        DecisionCard(decision: current)
                            .id(current.card?.id)
                            .transition(slide)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            } else {
                AllDone().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.leading, 20).padding(.trailing, 30).padding(.vertical, 26)
        .animation(still ? nil : .cherrySpring, value: model.currentDecision?.card?.id)
    }

    private var slide: AnyTransition {
        if still { return AnyTransition.opacity }
        let enter = AnyTransition.offset(x: forward ? 56 : -56, y: 0).combined(with: .opacity)
        let leave = AnyTransition.offset(x: forward ? -72 : 72, y: 0).combined(with: .opacity)
        return AnyTransition.asymmetric(insertion: enter, removal: leave)
    }

    private func queue(_ current: Decision) -> some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(Array(model.decisions.enumerated()), id: \.element.card?.id) { i, d in
                    let on = d.card?.id == current.card?.id
                    Button {
                        forward = i > (model.decisions.firstIndex { $0.card?.id == current.card?.id } ?? 0)
                        model.pickedDecision = d.card?.id
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(d.card?.project ?? "").fontWeight(.semibold)
                                Spacer()
                                Text("waiting \(age(d.askedAt, model.now))").foregroundStyle(Color.soft)
                            }
                            .font(.system(size: 12))
                            Text(d.question).lineLimit(2)
                            Text(d.card?.title ?? "").font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(1)
                        }
                        .padding(.horizontal, 13).padding(.vertical, 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(SoftButton(radius: 14, base: on ? 0.15 : 0))
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        .frame(width: 290)
    }
}

private struct DecisionCard: View {
    let decision: Decision
    @Environment(AppModel.self) private var model
    @State private var answer = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let r = decision.recommended {
                    Button { model.choose(r, for: decision) } label: { OptionLabel(option: r, heading: "Recommended", big: true) }
                        .buttonStyle(.glassProminent).buttonBorderShape(.roundedRectangle(radius: 20))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(decision.recommended == nil ? "No recommendation was given" : "Or choose another way").font(.system(size: 14, weight: .semibold))
                    ForEach(Array(decision.alternatives.enumerated()), id: \.offset) { _, o in
                        Button { model.choose(o, for: decision) } label: { OptionLabel(option: o, heading: nil, big: false) }
                            .buttonStyle(SoftButton(radius: 16, base: 0.1))
                    }
                }
                if decision.kind != .merge { ownAnswer }
            }
            .padding(.horizontal, 34).padding(.vertical, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 24))
        .pane(24)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let c = decision.card {
                HStack(spacing: 10) {
                    Text(c.project).font(.system(size: 13, weight: .semibold))
                    if let topic = c.topic { TopicTag(project: c.project, topic: topic) }
                    Button(c.title) { model.openTask = c.id }.buttonStyle(.plain).underline().foregroundStyle(Color.soft).lineLimit(1)
                }
            }
            Text(decision.question).font(.system(size: 28, weight: .semibold)).tracking(-0.4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if !decision.reason.isEmpty {
                Text(decision.reason).font(.system(size: 15)).lineSpacing(3).foregroundStyle(Color.soft).textSelection(.enabled).frame(maxWidth: 680, alignment: .leading)
            }
            if decision.frees > 0 { Text(decision.frees == 1 ? "1 task waits for this" : "\(decision.frees) tasks wait for this").font(.system(size: 13, weight: .medium)) }
        }
    }

    private var ownAnswer: some View {
        HStack(spacing: 8) {
            TextField("Write your own answer", text: $answer)
                .textFieldStyle(.plain)
                .padding(.horizontal, 18).frame(height: 42)
                .background(Color.black.opacity(0.42), in: .capsule)
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.34)) }
                .onSubmit(send)
            Button("Copy and open card", action: send).buttonStyle(.glass).controlSize(.large).disabled(trimmed.isEmpty)
        }
    }

    private var trimmed: String { answer.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func send() { if !trimmed.isEmpty, let c = decision.card { model.copyAndOpen(trimmed, card: c) } }
}

private struct OptionLabel: View {
    let option: DecisionOption, heading: String?, big: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let heading { Text(heading).font(.system(size: 13, weight: .medium)) }
            Text(option.label).font(.system(size: big ? 20 : 15, weight: .semibold)).multilineTextAlignment(.leading)
            Text(option.detail).font(.system(size: big ? 14 : 13)).multilineTextAlignment(.leading)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, big ? 10 : 18).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The two circles meet and become one.
struct AllDone: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var met = false
    @State private var checked = false

    var body: some View {
        VStack(spacing: 16) {
            GlassEffectContainer(spacing: 30) {
                ZStack {
                    Color.clear.frame(width: 148, height: 148).glassEffect(.regular.tint(Color.cherry.opacity(0.28)), in: .circle).offset(x: met ? 0 : -96)
                    Color.clear.frame(width: 148, height: 148).glassEffect(.regular.tint(Color.cherry.opacity(0.28)), in: .circle).offset(x: met ? 0 : 96)
                }
                .frame(width: 340, height: 160)
            }
            .overlay {
                Path { p in p.move(to: CGPoint(x: 4, y: 20)); p.addLine(to: CGPoint(x: 18, y: 34)); p.addLine(to: CGPoint(x: 45, y: 4)) }
                    .trim(from: 0, to: checked ? 1 : 0)
                    .stroke(.white, style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                    .frame(width: 49, height: 38)
            }
            .accessibilityHidden(true)
            Text("Nothing needs you").font(.system(size: 38, weight: .semibold)).tracking(-1)
            Text("The agents have what they need.").font(.system(size: 16)).foregroundStyle(Color.soft)
            Button("Open the board") { model.screen = .board }.buttonStyle(.glass).controlSize(.large)
        }
        .onAppear {
            withAnimation(still ? nil : .spring(response: 0.8, dampingFraction: 0.75)) { met = true }
            withAnimation(still ? nil : .easeOut(duration: 0.45).delay(0.7)) { checked = true }
        }
    }
}
