import AppKit
import AuthenticationServices
import CherryCore
import SwiftUI
import WebKit

/// Shows a provider's or GitHub's official sign-in page inside Cherry Flow, never in the browser or the Terminal.
/// The window closes by itself when `LoginCapture` says Connected; closing it cancels the sign-in.
@MainActor
final class LoginWindowController: NSObject {
    private let target: LoginTarget
    private let kind: LoginWindowKind
    private weak var anchor: NSWindow?
    private var capture: LoginCapture?
    private var done: ((LoginOutcome) -> Void)?
    private var listener: Task<Void, Never>?
    private var session: ASWebAuthenticationSession?
    private var webWindow: NSWindow?
    private var codePanel: NSPanel?
    private var pageShown = false

    init(target: LoginTarget) {
        self.target = target
        kind = loginWindowKind(for: target)
    }

    /// Follows `events` until the sign-in ends, then calls `done` once.
    func present(events: AsyncStream<LoginEvent>, anchor: NSWindow, capture: LoginCapture, done: @escaping (LoginOutcome) -> Void) {
        self.anchor = anchor
        self.capture = capture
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
            showCode(lines)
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
        capture?.cancel()
    }

    // MARK: - The page

    private func showPage(_ url: URL) {
        guard !pageShown, done != nil else { return }
        pageShown = true
        switch kind {
        case .authSession: startSession(url)
        case .webView: openWebWindow(url)
        }
    }

    private func startSession(_ url: URL) {
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("cherryflow-login")) { [weak self] _, error in
            Task { @MainActor in self?.sessionEnded(error) }
        }
        session.prefersEphemeralWebBrowserSession = false
        session.presentationContextProvider = self
        self.session = session
        if !session.start() {
            self.session = nil
            capture?.cancel()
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
            capture?.cancel()
            finish(.problem(.loginFailed))
        }
        // A callback with no error never comes: the CLI receives the provider's answer, and `.connected` closes the window.
    }

    private func openWebWindow(_ url: URL) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: configuration)
        view.navigationDelegate = self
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
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = String(localized: "GitHub code", table: "LoginWindow", bundle: .cherry)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.contentViewController = NSHostingController(rootView: DeviceCodeView(lines: lines))
        panel.delegate = self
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
            guard let window = notification.object as? NSWindow else { return }
            if window === webWindow {
                webWindow = nil
                cancelByPerson()
            } else if window === codePanel {
                // The code panel only helps; closing it leaves the page open.
                codePanel = nil
            }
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
            // Frames inside the page (captchas and the like) load freely; the page itself stays on the allowed hosts.
            guard navigationAction.targetFrame?.isMainFrame ?? true else { return decisionHandler(.allow) }
            guard let url = navigationAction.request.url, loginWindowAllows(url, for: target) else { return decisionHandler(.cancel) }
            decisionHandler(.allow)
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
