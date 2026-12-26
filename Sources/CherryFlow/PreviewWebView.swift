import CherryCore
import SwiftUI
import WebKit

// CF-602: one preview screen in a WKWebView, loaded from its version folder with read access to that folder only.
// What it may open is decided by previewNavigationAllowed in CherryCore and nothing else. Before anything loads, the
// offline content rules (previewOfflineRules) are in place, so no image, script, fetch or socket reaches the network.

struct PreviewWebView: NSViewRepresentable {
    /// The version folder; the only place the view may read.
    let folder: URL
    /// The screen to open first, inside `folder`.
    let file: URL
    /// Page zoom, for the small pictures of ready screens.
    var zoom: CGFloat = 1

    func makeCoordinator() -> Coordinator { Coordinator(folder: folder) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent() // nothing the screens store outlives the view
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.pageZoom = zoom
        let coordinator = context.coordinator
        coordinator.show(folder: folder, file: file)
        Task { @MainActor in
            // Without the rules nothing is loaded at all.
            guard let rules = await PreviewOfflineRules.compiled() else { return }
            view.configuration.userContentController.add(rules)
            coordinator.offline = true
            coordinator.open(view)
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if view.pageZoom != zoom { view.pageZoom = zoom }
        let coordinator = context.coordinator
        if coordinator.folder != folder || coordinator.file != file {
            coordinator.show(folder: folder, file: file)
            coordinator.open(view)
        }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        private(set) var folder: URL
        private(set) var file: URL?
        /// The offline rules are on the view; loading waits for them.
        var offline = false

        init(folder: URL) { self.folder = folder }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let allowed = navigationAction.request.url.map { previewNavigationAllowed($0, versionFolder: folder) } ?? false
            decisionHandler(allowed ? .allow : .cancel)
        }

        func show(folder: URL, file: URL) {
            self.folder = folder
            self.file = file
        }

        func open(_ view: WKWebView) {
            guard offline, let file else { return }
            view.loadFileURL(file, allowingReadAccessTo: folder)
        }
    }
}

/// The offline rules, compiled once per launch and shared by every preview view.
@MainActor private enum PreviewOfflineRules {
    private static var list: WKContentRuleList?
    private static var compiling: Task<WKContentRuleList?, Never>?

    static func compiled() async -> WKContentRuleList? {
        if let list { return list }
        let task = compiling ?? Task { @MainActor in
            try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "cherry-flow-preview-offline", encodedContentRuleList: previewOfflineRules)
        }
        compiling = task
        let result = await task.value
        list = result
        compiling = nil
        return result
    }
}
