import AppKit
import AuthenticationServices
import CherryCore
import SwiftUI
import WebKit

/// Shows a provider's or GitHub's official sign-in page inside Cherry Flow, never in the browser or the Terminal.
/// The window closes by itself when `LoginCapture` says Connected; closing it cancels the sign-in.
/// One controller shows one sign-in: Try again makes a new `LoginCapture` and a new controller.
@MainActor
final class LoginWindowController: NSObject {
    private let target: LoginTarget
    private let kind: LoginWindowKind
    /// `--onboarding-test`: nothing from the sign-in page is kept, and Safari's own sign-ins are not shared.
    private let ephemeral: Bool
    private weak var anchor: NSWindow?
    /// Stops the sign-in command, which then ends the events with `.loginCancelled`.
    private var cancelLogin: (@Sendable () -> Void)?
    private var done: ((LoginOutcome) -> Void)?
    private var listener: Task<Void, Never>?
    private var session: ASWebAuthenticationSession?
    private var webWindow: NSWindow?
    private var codePanel: NSPanel?
    private var presented = false
    /// The sign-in page shown, whose `redirect_uri` is the only loopback page the web view may load.
    private var page: URL?

    init(target: LoginTarget, ephemeral: Bool = false) {
        self.target = target
        self.ephemeral = ephemeral
        kind = loginWindowKind(for: target)
    }

    /// Follows `events` until the sign-in ends, then calls `done` once. A second call shows nothing, leaves the first
    /// sign-in alone and reports `.loginFailed` to its own `done` at once.
    func present(
        events: AsyncStream<LoginEvent>, anchor: NSWindow, cancel: @escaping @Sendable () -> Void, done: @escaping (LoginOutcome) -> Void
    ) {
        guard !presented else { return done(.problem(.loginFailed)) }
        presented = true
        self.anchor = anchor
        cancelLogin = cancel
        self.done = done
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.apply(loginWindowStep(for: event))
            }
            self?.finish(loginStreamEndedOutcome)
        }
    }

    private func apply(_ step: LoginWindowStep) {
        switch step {
        case .show(let url):
            showPage(url)
        case .showCode(let lines, let url):
            showCode(deviceCodeLines(code: lines.code, for: target))
            showPage(url)
        case .close(let outcome):
            finish(outcome)
        }
    }

    private func finish(_ outcome: LoginOutcome) {
        guard let done else { return }
        self.done = nil
        // Clear each reference before closing it, so the close is not read as the person cancelling.
        let running = session
        session = nil
        running?.cancel()
        let web = webWindow
        webWindow = nil
        web?.close()
        let panel = codePanel
        codePanel = nil
        panel?.close()
        listener?.cancel()
        listener = nil
        done(outcome)
    }

    /// The person closed the window or the sheet: the command stops and the stream ends with `.loginCancelled`.
    private func cancelByPerson() {
        guard done != nil else { return }
        cancelLogin?()
    }

    // MARK: - The page

    private func showPage(_ url: URL) {
        guard page == nil, done != nil else { return }
        page = url
        switch kind {
        case .authSession: startSession(url)
        case .webView: openWebWindow(url)
        }
    }

    private func startSession(_ url: URL) {
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("cherryflow-login")) { [weak self] _, error in
            Task { @MainActor in self?.sessionEnded(error) }
        }
        session.prefersEphemeralWebBrowserSession = ephemeral
        session.presentationContextProvider = self
        self.session = session
        if !session.start() {
            self.session = nil
            cancelLogin?()
            finish(.problem(.loginFailed))
        }
    }

    private func sessionEnded(_ error: Error?) {
        // Nil after `finish`, which cancels the session itself.
        guard session != nil else { return }
        session = nil
        if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
            cancelByPerson()
        } else if error != nil {
            cancelLogin?()
            finish(.problem(.loginFailed))
        }
        // A callback with no error never comes: the CLI receives the provider's answer, and `.connected` closes the window.
    }

    private func openWebWindow(_ url: URL) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = ephemeral ? .nonPersistent() : .default()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = String(localized: "Sign in", table: "LoginWindow", bundle: .cherry)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.delegate = self
        position(window)
        webWindow = window
        window.makeKeyAndOrderFront(nil)
        view.load(URLRequest(url: url))
    }

    // MARK: - GitHub's code

    private func showCode(_ lines: DeviceCodeLines) {
        guard codePanel == nil, done != nil else { return }
        // No close button: `LoginCapture` sends the code once, so the panel stays until the sign-in ends.
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        panel.title = target == .github
            ? String(localized: "GitHub code", table: "LoginWindow", bundle: .cherry)
            : String(localized: "Sign-in code", table: "LoginWindow", bundle: .cherry)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.contentViewController = NSHostingController(rootView: DeviceCodeView(lines: lines))
        position(panel)
        codePanel = panel
        panel.orderFront(nil)
    }

    private func position(_ window: NSWindow) {
        guard let anchor else { return window.center() }
        let frame = anchor.frame
        window.setFrameTopLeftPoint(NSPoint(x: frame.maxX + 12, y: frame.maxY))
    }
}

extension LoginWindowController: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { anchor ?? NSApp.keyWindow ?? ASPresentationAnchor() }
    }
}

extension LoginWindowController: NSWindowDelegate {
    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard let window = notification.object as? NSWindow, window === webWindow else { return }
            webWindow = nil
            cancelByPerson()
        }
    }
}

extension LoginWindowController: WKNavigationDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            // Every action, in any frame or for a new window, redirects included, runs the same check. A blocked page
            // only stops that navigation: no existing problem says "this link leaves the sign-in", and the page stays usable.
            decisionHandler(allows(navigationAction.request.url) ? .allow : .cancel)
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        MainActor.assumeIsolated {
            // The URL that actually answered, after every redirect.
            decisionHandler(allows(navigationResponse.response.url) ? .allow : .cancel)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            // A redirect to a page outside the list stops at once, before anything from it loads.
            if !allows(webView.url) { webView.stopLoading() }
        }
    }

    private func allows(_ url: URL?) -> Bool {
        guard let url, let page else { return false }
        return loginWindowAllows(url, for: target, page: page)
    }
}

extension LoginWindowController: WKUIDelegate {
    /// Never a second window: an allowed popup opens in this web view, any other is dropped.
    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        MainActor.assumeIsolated {
            if allows(navigationAction.request.url) { webView.load(navigationAction.request) }
            return nil
        }
    }
}

/// GitHub's one-time code, large, with a button that copies it.
private struct DeviceCodeView: View {
    let lines: DeviceCodeLines
    @State private var copied = false

    var body: some View {
        VStack(spacing: 14) {
            Text(verbatim: lines.instruction)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(verbatim: lines.code)
                .font(.system(size: 34, weight: .semibold, design: .monospaced))
                .textSelection(.enabled)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lines.code, forType: .string)
                copied = true
            } label: {
                if copied {
                    Text("Copied", tableName: "LoginWindow", bundle: .cherry)
                } else {
                    Text("Copy", tableName: "LoginWindow", bundle: .cherry)
                }
            }
            .keyboardShortcut("c", modifiers: .command)
        }
        .padding(24)
        .frame(minWidth: 300)
    }
}
