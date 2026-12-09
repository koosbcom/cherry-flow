import CherryCore
import SwiftUI

extension Color {
    static let cherry = Color(red: 0.80, green: 0.06, blue: 0.16)
    static let cherryLight = Color(red: 1.00, green: 0.73, blue: 0.76)
    static let live = Color(red: 1.00, green: 0.38, blue: 0.45)
    static let amber = Color(red: 1.00, green: 0.72, blue: 0.30)
    static let soft = Color(red: 0.85, green: 0.82, blue: 0.83)

    /// Told apart by lightness as well as hue, and always shown with the topic's name.
    static let topics: [Color] = [
        Color(red: 0.42, green: 0.70, blue: 1.00), Color(red: 0.72, green: 0.89, blue: 0.35), Color(red: 0.73, green: 0.61, blue: 1.00), Color(red: 0.25, green: 0.84, blue: 0.75),
        Color(red: 0.91, green: 0.79, blue: 0.63), Color(red: 1.00, green: 0.61, blue: 0.82), Color(red: 0.85, green: 0.85, blue: 0.89),
    ]
}

extension Animation {
    static let cherrySpring = Animation.spring(response: 0.42, dampingFraction: 0.78)
}

/// Two dim red spheres on black, so the glass has something to bend. They drift when the screen changes.
struct Backdrop: View {
    let screen: Screen
    @Environment(\.accessibilityReduceMotion) private var still

    private var places: (CGSize, CGSize) {
        switch screen {
        case .overview: (.zero, .zero)
        case .decisions: (CGSize(width: -210, height: 70), CGSize(width: -60, height: -40))
        case .board: (CGSize(width: -40, height: -190), CGSize(width: 330, height: -50))
        case .deliverables: (CGSize(width: -300, height: -60), CGSize(width: 200, height: -120))
        case .backlog: (CGSize(width: -420, height: 190), CGSize(width: 120, height: 60))
        case .discarded: (CGSize(width: 60, height: 220), CGSize(width: 40, height: 90))
        }
    }

    var body: some View {
        ZStack {
            Color.black
            sphere(640).offset(places.0).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).offset(x: 90, y: 120)
            sphere(440).offset(places.1).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).offset(x: 90, y: 190)
        }
        .animation(still ? nil : .easeOut(duration: 1.1), value: screen)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func sphere(_ size: CGFloat) -> some View {
        let stops = [Color(red: 0.85, green: 0.11, blue: 0.21), Color(red: 0.55, green: 0.04, blue: 0.12), Color(red: 0.20, green: 0.01, blue: 0.04), Color(red: 0.08, green: 0.0, blue: 0.02)]
        return Circle()
            .fill(RadialGradient(colors: stops, center: UnitPoint(x: 0.36, y: 0.30), startRadius: 0, endRadius: size * 0.72))
            .frame(width: size, height: size)
            .opacity(0.55)
    }
}

extension View {
    /// One sheet of glass. Content on it stays a plain fill, never more glass.
    func pane(_ radius: CGFloat = 20, tint: Color? = nil) -> some View {
        glassEffect(.regular.tint(tint), in: .rect(cornerRadius: radius))
    }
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
struct CherryButton: ButtonStyle {
    var radius: CGFloat = 20
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label
            .focusRing(radius)
            .contentShape(.rect(cornerRadius: radius))
            .glassEffect(.regular.tint(Color.cherry).interactive(), in: .rect(cornerRadius: radius))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

struct TopicTag: View {
    let project: String, topic: String
    @Environment(AppModel.self) private var model
    var body: some View {
        Text(topic)
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
            .foregroundStyle(Color.black.opacity(0.88))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.topics[model.topicColor(project, topic) % Color.topics.count], in: .rect(cornerRadius: 6))
    }
}

/// Marks a task an agent is working on right now.
struct LiveDot: View {
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        Circle().fill(Color.live).frame(width: 7, height: 7)
            .background {
                if !still {
                    Circle().stroke(Color.live, lineWidth: 1.5)
                        .phaseAnimator([false, true]) { ring, grown in ring.scaleEffect(grown ? 2.6 : 1).opacity(grown ? 0 : 0.8) } animation: { grown in grown ? .easeOut(duration: 1.5) : .linear(duration: 0.01) }
                }
            }
            .accessibilityLabel("Running")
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
                .background(Color.white.opacity(over ? base + 0.08 : base), in: .rect(cornerRadius: radius))
                .scaleEffect(configuration.isPressed && !still ? 0.97 : 1)
                .animation(still ? nil : .cherrySpring, value: configuration.isPressed)
                .onHover { over = $0 }
        }
    }
}

func age(_ since: Date?, _ now: Date) -> String {
    guard let since else { return "" }
    let m = max(0, Int(now.timeIntervalSince(since) / 60))
    if m < 60 { return "\(m)m" }
    return m < 48 * 60 ? "\(m / 60)h" : "\(m / 1440)d"
}

func duration(_ t: TimeInterval) -> String {
    let m = Int((t / 60).rounded())
    return m < 60 ? "\(m)m" : "\(m / 60)h \(String(format: "%02d", m % 60))m"
}
