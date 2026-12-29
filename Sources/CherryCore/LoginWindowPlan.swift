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

/// The code panel's lines for `target`: GitHub's page for gh, the provider's sign-in page for an agent (Codex's device
/// sign-in in `--onboarding-test`).
public func deviceCodeLines(code: String, for target: LoginTarget) -> DeviceCodeLines {
    guard target != .github else { return deviceCodeLines(code: code) }
    return DeviceCodeLines(
        instruction: coreText("Type this code on the sign-in page", table: "LoginWindow"),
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

/// True when the web view may load `url` for `target`: an `https` page on exactly one of the origins D2 registered for the
/// target (same host and port, no subdomains), or this attempt's own callback, the loopback `redirect_uri` named in `page`
/// (the sign-in page `LoginCapture` opened). Targets with no callback (GitHub's device flow) never reach loopback.
public func loginWindowAllows(_ url: URL, for target: LoginTarget, page: URL) -> Bool {
    guard let source = toolSource(target.tool).login else { return false }
    if url.scheme?.lowercased() == "https" {
        return source.allowedHosts.contains { sameOrigin($0, url) }
    }
    guard let callback = loopbackCallback(in: page, for: source) else { return false }
    return sameOrigin(callback, url) && encodedPath(url) == encodedPath(callback)
}

/// The path as written, still percent-encoded and with its trailing slash, unlike `URL.path`.
private func encodedPath(_ url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
}

/// The loopback `redirect_uri` of `page`, when the target's sign-in has a callback and the port is one it may use.
func loopbackCallback(in page: URL, for source: LoginSource) -> URL? {
    let query = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
    guard let value = query.first(where: { $0.name == "redirect_uri" })?.value, let redirect = URL(string: value),
          redirect.scheme?.lowercased() == "http", let host = redirect.host?.lowercased(),
          ["127.0.0.1", "localhost", "::1"].contains(host), let port = redirect.port else { return nil }
    switch source.callback {
    case .none: return nil
    case .localhostAnyPort: return redirect
    case .localhost(let ports): return ports.contains(port) ? redirect : nil
    }
}

private func sameOrigin(_ a: URL, _ b: URL) -> Bool {
    func port(_ url: URL) -> Int? {
        url.port ?? ["https": 443, "http": 80][url.scheme?.lowercased() ?? ""]
    }
    return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
}

/// The onboarding state once a step that ran a sign-in ends. When the step ended in a problem and the sign-in window
/// reported its own (it could not open, say), the window's problem is shown: it tells the person more. Any other ending
/// stands, so Connected is only ever what the provider's own check confirmed.
public func onboardingState(after final: OnboardingState, windowProblem: OnboardingProblem?) -> OnboardingState {
    guard case .problem = final, let windowProblem else { return final }
    return .problem(windowProblem)
}
