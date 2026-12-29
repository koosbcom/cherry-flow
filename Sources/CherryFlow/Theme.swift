import CherryCore
import SwiftUI

extension Color {
    static let cherry = Color(Palette.cherry)
    static let cherryLight = Color(Palette.cherryLight)

    init(_ rgb: RGB) { self.init(red: rgb.r, green: rgb.g, blue: rgb.b) }
    static let live = Color(red: 1.00, green: 0.38, blue: 0.45)
    static let amber = Color(red: 1.00, green: 0.72, blue: 0.30)
    static let soft = Color(red: 0.85, green: 0.82, blue: 0.83)

    /// Told apart by lightness as well as hue, and always shown with the topic's name.
    static let topics: [Color] = [
        Color(red: 0.42, green: 0.70, blue: 1.00), Color(red: 0.72, green: 0.89, blue: 0.35), Color(red: 0.73, green: 0.61, blue: 1.00), Color(red: 0.25, green: 0.84, blue: 0.75),
        Color(red: 0.91, green: 0.79, blue: 0.63), Color(red: 1.00, green: 0.61, blue: 0.82), Color(red: 0.85, green: 0.85, blue: 0.89),
    ]
}

/// The app's few springs. Reduce Motion turns each into a short crossfade, never into nothing.
enum Motion {
    static let snap  = Animation.spring(duration: 0.28, bounce: 0)      // hover, press, dim, pills, symbols
    static let move  = Animation.spring(duration: 0.42, bounce: 0.18)   // cards, questions, rows
    static let morph = Animation.spring(duration: 0.55, bounce: 0.12)   // glass morphs, open and close
    static let land  = Animation.spring(duration: 0.5, bounce: 0.28)   // a chip landing, cards into To Do
    static let drift = Animation.smooth(duration: 1.1)                  // the backdrop
    /// `x`, or a 0.2 s crossfade when he asked for reduced motion.
    static func a(_ x: Animation, _ still: Bool) -> Animation { still ? .easeInOut(duration: 0.2) : x }
}

extension Animation {
    static let cherrySpring = Motion.move
}

extension AnyTransition {
    /// CF-595: the chat and the card panel share one way in and out on the trailing edge.
    static func sidePanel(still: Bool) -> AnyTransition {
        switch sidePanelMotion(reduceMotion: still) {
        case .slideFromTrailing: .move(edge: .trailing).combined(with: .opacity)
        case .fade: .opacity
        }
    }
}

/// Where the two spheres sit: per screen, or under the New feature flow.
enum BackdropPlace: Hashable {
    case screen(Screen)
    /// The interview (and the start): the big sphere behind the deliverable on the right, the small one low left behind the question.
    /// The review: both low and spread, under the waves.
    case feature(review: Bool)
}

/// Two dim red spheres on black, so the glass has something to bend. They drift when the screen changes.
/// No spheres with Reduce Transparency (solid panels have nothing to bend); no drift with Reduce Motion.
struct Backdrop: View {
    let place: BackdropPlace
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.accessibilityReduceTransparency) private var solid

    private var places: (CGSize, CGSize) {
        switch place {
        case .screen(.overview): (.zero, .zero)
        case .screen(.decisions): (CGSize(width: -210, height: 70), CGSize(width: -60, height: -40))
        case .screen(.board): (CGSize(width: -40, height: -190), CGSize(width: 330, height: -50))
        case .screen(.deliverables): (CGSize(width: -300, height: -60), CGSize(width: 200, height: -120))
        case .screen(.backlog): (CGSize(width: -420, height: 190), CGSize(width: 120, height: 60))
        case .screen(.discarded): (CGSize(width: 60, height: 220), CGSize(width: 40, height: 90))
        case .screen(.operator): (CGSize(width: -160, height: 300), CGSize(width: 260, height: 150))
        case .feature(review: false): (CGSize(width: -70, height: -10), CGSize(width: 150, height: -120))
        case .feature(review: true): (CGSize(width: -420, height: 470), CGSize(width: 260, height: 30))
        }
    }

    /// Dimmer under the flow, where there is more text on the glass.
    private var strength: Double { if case .feature = place { 0.45 } else { 0.55 } }

    var body: some View {
        ZStack {
            Color.black
            if !solid {
                sphere(640).offset(places.0).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).offset(x: 90, y: 120)
                sphere(440).offset(places.1).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).offset(x: 90, y: 190)
            }
        }
        .animation(still ? nil : Motion.drift, value: place)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func sphere(_ size: CGFloat) -> some View {
        let stops = [Color(red: 0.85, green: 0.11, blue: 0.21), Color(red: 0.55, green: 0.04, blue: 0.12), Color(red: 0.20, green: 0.01, blue: 0.04), Color(red: 0.08, green: 0.0, blue: 0.02)]
        return Circle()
            .fill(RadialGradient(colors: stops, center: UnitPoint(x: 0.36, y: 0.30), startRadius: 0, endRadius: size * 0.72))
            .frame(width: size, height: size)
            .opacity(strength)
    }
}

/// Every glass surface goes through here. Reduce Transparency gets a solid near-black panel instead, Increase Contrast a stronger
/// hairline. `id` and `ns` let two surfaces morph into each other inside one GlassEffectContainer.
private struct Surface<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let id: String?
    let ns: Namespace.ID?
    let morph: Bool
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let border = Color.white.opacity(contrast == .increased ? 0.5 : 0.12)
        Group {
            if solid {
                content.background {
                    ZStack {
                        shape.fill(Color.panel)
                        if let tint { shape.fill(tint) }
                    }
                }
            } else if let id, let ns {
                if morph {
                    content.glassEffect(.regular.tint(tint), in: shape).glassEffectID(id, in: ns).glassEffectTransition(.matchedGeometry)
                } else {
                    content.glassEffect(.regular.tint(tint), in: shape).glassEffectID(id, in: ns)
                }
            } else {
                content.glassEffect(.regular.tint(tint), in: shape)
            }
        }
        .overlay { shape.strokeBorder(border, lineWidth: 1).allowsHitTesting(false) }
    }
}

extension View {
    /// One sheet of glass. Content on it stays a light fill, never more glass. Text on it uses .primary and .secondary.
    func surface(_ radius: CGFloat, tint: Color? = nil, id: String? = nil, in ns: Namespace.ID? = nil, morph: Bool = false) -> some View {
        modifier(Surface(shape: RoundedRectangle(cornerRadius: radius), tint: tint, id: id, ns: ns, morph: morph))
    }

    /// The same, as a capsule: bars and pills.
    func surfaceCapsule(tint: Color? = nil, id: String? = nil, in ns: Namespace.ID? = nil) -> some View {
        modifier(Surface(shape: Capsule(), tint: tint, id: id, ns: ns, morph: false))
    }

    /// The screens' sheets of glass (the board's columns, Overview's panes).
    func pane(_ radius: CGFloat = 20, tint: Color? = nil) -> some View { surface(radius, tint: tint) }
}

extension Color {
    /// Solid surfaces of the content layer: a near-black panel, and a card raised on it. Body text on them uses .primary and .secondary.
    static let panel = Color(white: 0.075)
    static let panelRaised = Color(white: 0.13)
}

extension View {
    /// Content, not chrome: a solid near-black panel with a hairline, never glass (HIG: no Liquid Glass in the content layer).
    func contentPanel(_ radius: CGFloat = 22) -> some View {
        background(Color.panel, in: .rect(cornerRadius: radius))
            .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(Color.white.opacity(0.12), lineWidth: 1) }
    }
}

/// Custom button styles get no focus ring from the system, so keyboard users need this one.
private struct FocusRing: ViewModifier {
    let radius: CGFloat
    @Environment(\.isFocused) private var focused
    func body(content: Content) -> some View { content.overlay { if focused { RoundedRectangle(cornerRadius: radius).strokeBorder(Color.white, lineWidth: 2) } } }
}

extension View {
    func focusRing(_ radius: CGFloat) -> some View { modifier(FocusRing(radius: radius)) }
}

/// The one red action on a screen. Stays red when the window is in the background.
/// Disabled, it fades to 0.45 so it never reads as the action to take.
struct CherryButton: ButtonStyle {
    var radius: CGFloat = 20
    func makeBody(configuration: ButtonStyleConfiguration) -> some View { Inner(configuration: configuration, radius: radius) }
    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        let radius: CGFloat
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .foregroundStyle(.white) // only white text on a cherry fill
                .focusRing(radius)
                .contentShape(.rect(cornerRadius: radius))
                .glassEffect(.regular.tint(Color.cherry).interactive(), in: .rect(cornerRadius: radius))
                .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.85 : 1)
        }
    }
}

/// A feature's chip. A long name keeps its single line and ellipsis; the full name is in a tooltip on hover and in a
/// popover on keyboard focus (CF-313). A chip that stands alone (`focusTip`: the card panel's header, Decisions,
/// Deliverables) takes focus itself when its name is cut; a chip inside a button (a board card, a list row) shows the
/// popover while that button has focus, so Tab stops stay one per card.
struct TopicTag: View {
    let project: String, topic: String
    var focusTip = false
    @Environment(AppModel.self) private var model
    @State private var shown: CGFloat = 0
    @State private var full: CGFloat = 0
    @State private var showFull = false
    @FocusState private var focused: Bool
    @Environment(\.isFocused) private var buttonFocused

    var body: some View {
        let cut = CardPanelLayout.focusTip(for: topic, shownWidth: Double(shown), fullWidth: Double(full)) != nil
        Text(topic)
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shown = $0 }
            .background { Text(topic).font(.system(size: 12, weight: .semibold)).fixedSize().hidden().onGeometryChange(for: CGFloat.self) { $0.size.width } action: { full = $0 } }
            .foregroundStyle(Color.black.opacity(0.88))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.topics[model.topicColor(project, topic) % Color.topics.count], in: .rect(cornerRadius: 6))
            .help(Text(verbatim: topic))
            .focusable(focusTip && cut)
            .focused($focused)
            .onChange(of: focused) { _, now in showFull = now && cut }
            .onChange(of: buttonFocused) { _, now in if !focusTip { showFull = now && cut } }
            .popover(isPresented: $showFull, arrowEdge: .bottom) {
                Text(verbatim: topic).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 320, alignment: .leading).padding(12)
                    .keepsOpenAcrossApps()
            }
    }
}

/// Marks a task an agent is working on right now.
struct LiveDot: View {
    var animated = true
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        Circle().fill(Color.live).frame(width: 7, height: 7)
            .background {
                if animated && !still {
                    Circle().stroke(Color.live, lineWidth: 1.5)
                        .phaseAnimator([false, true]) { ring, grown in ring.scaleEffect(grown ? 2.6 : 1).opacity(grown ? 0 : 0.8) } animation: { grown in grown ? .easeOut(duration: 1.5) : .linear(duration: 0.01) }
                }
            }
            .accessibilityLabel(Text("Running", tableName: "Shell", bundle: .cherry))
    }
}

/// The red action on a sheet of glass, where a glass button would be glass on glass: a solid cherry fill with white text.
/// Disabled, it fades to 0.45.
struct SolidCherry: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration) }
    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorSchemeContrast) private var contrast
        var body: some View {
            configuration.label
                .foregroundStyle(.white)
                .background(Color.cherry, in: .capsule)
                .overlay { if contrast == .increased { Capsule().strokeBorder(Color.white.opacity(0.6), lineWidth: 1) } }
                .contentShape(.capsule)
                .focusRing(17)
                .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.85 : 1)
        }
    }
}

/// A helper at work: a small spinner, the screen's one looping animation. It stands still (an hourglass) when the window is not
/// key and with Reduce Motion.
struct Working: View {
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        Group {
            if active && !still {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "hourglass").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityLabel(Text("Working", tableName: "Shell", bundle: .cherry))
    }
}

/// A row or card that reacts to the pointer without being glass.
struct SoftButton: ButtonStyle {
    var radius: CGFloat = 12
    var base: Double = 0
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration, radius: radius, base: base) }
    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        let radius: CGFloat, base: Double
        @State private var over = false
        @Environment(\.accessibilityReduceMotion) private var still
        var body: some View {
            configuration.label
                .contentShape(.rect(cornerRadius: radius))
                .focusRing(radius)
                .background(Color.white.opacity(over ? base + SoftButtonPaint.hoverWash : base), in: .rect(cornerRadius: radius))
                .scaleEffect(configuration.isPressed && !still ? 0.97 : 1)
                .animation(Motion.a(Motion.snap, still), value: configuration.isPressed)
                .animation(Motion.a(Motion.snap, still), value: over)
                .onHover { over = $0 }
        }
    }
}

func age(_ since: Date?, _ now: Date) -> String {
    guard let since else { return "" }
    let m = max(0, Int(now.timeIntervalSince(since) / 60))
    if m < 60 { return String(localized: "\(m)m", table: "Shell", bundle: .cherry) }
    return m < 48 * 60 ? String(localized: "\(m / 60)h", table: "Shell", bundle: .cherry) : String(localized: "\(m / 1440)d", table: "Shell", bundle: .cherry)
}

func duration(_ t: TimeInterval) -> String {
    let m = Int((t / 60).rounded())
    let minutes = String(format: "%02d", m % 60)
    return m < 60 ? String(localized: "\(m)m", table: "Shell", bundle: .cherry) : String(localized: "\(m / 60)h \(minutes)m", table: "Shell", bundle: .cherry)
}

/// A round icon button on a glass bar: no glass of its own, a light fill on hover, a focus ring, and a hit target of at least 30 pt.
struct IconButton: ButtonStyle {
    var size: CGFloat = 30
    func makeBody(configuration: Configuration) -> some View { Inner(configuration: configuration, size: size) }
    private struct Inner: View {
        let configuration: ButtonStyleConfiguration
        let size: CGFloat
        @State private var over = false
        @Environment(\.accessibilityReduceMotion) private var still
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .frame(minWidth: size, minHeight: size)
                .contentShape(.capsule)
                .background(Color.white.opacity(configuration.isPressed ? 0.18 : over ? 0.10 : 0), in: .capsule)
                .focusRing(size / 2)
                .opacity(enabled ? 1 : 0.45)
                .animation(Motion.a(Motion.snap, still), value: over)
                .onHover { over = $0 }
        }
    }
}

/// Chips that wrap onto the next line, each as wide as its content.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                let w = min(size.width, bounds.width)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: w, height: size.height))
                x += w + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    /// The rows come from `FlowRows` in CherryCore, where the wrapping is tested (CF-313).
    private func arrange(width: CGFloat, _ subviews: Subviews) -> [Row] {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
        return FlowRows.arrange(sizes.map { Double($0.width) }, in: Double(width), spacing: Double(spacing)).map { items in
            Row(items: items,
                width: items.map { min(sizes[$0].width, width) }.reduce(0, +) + spacing * CGFloat(max(0, items.count - 1)),
                height: items.map { sizes[$0].height }.max() ?? 0)
        }
    }
}

/// As tall as its content, up to the height it is offered: a scroll view inside it grows with its content and scrolls only past that.
/// The question sheet uses it, so its height can animate between questions.
struct UpToHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let s = subviews.first else { return .zero }
        let ideal = s.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, proposal.height ?? ideal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A borderless button that still shows the keyboard focus ring (UI3 E).
struct PlainButton: ButtonStyle {
    var radius: CGFloat = 6
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(.rect(cornerRadius: radius))
            .focusRing(radius)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
