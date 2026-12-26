import Foundation

/// Which in-app window shows a sign-in page: what `toolSource(_:).login.window` registered for the target's tool.
public typealias LoginWindowKind = LoginWindow

/// How a sign-in window ended, handed to whoever opened it.
public enum LoginOutcome: Equatable, Sendable {
    case connected
    case problem(OnboardingProblem)
}

/// What the sign-in window does with one event from `LoginCapture`.
public enum LoginWindowStep: Equatable, Sendable {
    /// Show the official sign-in page.
    case show(URL)
    /// Show GitHub's code in a small panel and its page next to it.
    case showCode(DeviceCodeLines, URL)
    /// Close every window and report the outcome.
    case close(LoginOutcome)
}

/// The text of GitHub's code panel.
public struct DeviceCodeLines: Equatable, Sendable {
    public let instruction: String
    public let code: String
}

/// The window kind for a target. Targets with no registered sign-in fall back to `.authSession`, the window Google accepts.
public func loginWindowKind(for target: LoginTarget) -> LoginWindowKind {
    toolSource(target.tool).login?.window ?? .authSession
}

/// The lines of GitHub's code panel: what to do, then the code itself.
public func deviceCodeLines(code: String) -> DeviceCodeLines {
    DeviceCodeLines(
        instruction: coreText("Type this code on the GitHub page", table: "LoginWindow"),
        code: code.trimmingCharacters(in: .whitespacesAndNewlines)
    )
}

/// Connected closes the window; a problem closes it too and hands the problem back.
public func loginWindowStep(for event: LoginEvent) -> LoginWindowStep {
    switch event {
    case .open(let url): .show(url)
    case .deviceCode(let code, let url): .showCode(deviceCodeLines(code: code), url)
    case .connected: .close(.connected)
    case .problem(let problem): .close(.problem(problem))
    }
}

/// The outcome when the event stream ends with no `.connected` and no `.problem`.
public let loginStreamEndedOutcome = LoginOutcome.problem(.loginFailed)

/// True when the web view may load `url` for `target`: an `https` page on one of the target's sign-in origins (or a
/// subdomain of one), or the CLI's own callback on this Mac's loopback address.
public func loginWindowAllows(_ url: URL, for target: LoginTarget) -> Bool {
    guard let host = url.host?.lowercased() else { return false }
    if url.scheme == "http", ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) { return true }
    guard url.scheme == "https" else { return false }
    let allowed = toolSource(target.tool).login?.allowedHosts ?? []
    return allowed.contains { origin in
        guard let base = origin.host?.lowercased() else { return false }
        return host == base || host.hasSuffix("." + base)
    }
}
